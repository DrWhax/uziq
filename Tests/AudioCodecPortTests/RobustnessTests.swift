// Hostile input for every format decoder: truncations, garbage, cross-format input and a
// seeded mutation-fuzz loop. Nothing may trap; whatever opens must read finite samples in
// consistent channel layouts within its stated length.

import AudioAAC
import AudioCodecAPI
import AudioMP3
import AudioPCM
import Foundation
import XCTest

final class RobustnessTests: XCTestCase {
    static let decoders: [any AudioFormatDecoder.Type] = [
        MP3FormatDecoder.self, AACFormatDecoder.self, WAVFormatDecoder.self, AIFFFormatDecoder.self,
    ]

    /// Small valid files of every format (afconvert for AAC/AIFF; WAVs built here).
    static func corpus() throws -> [(String, any AudioFormatDecoder.Type, [UInt8])] {
        let dir = try TempDir()
        let src = dir.file("src.wav")
        let signal = Signal.make(frames: 12_000, channels: 2, sampleRate: 22_050)
        try write(floatWAV(signal, sampleRate: 22_050), to: src)
        var out: [(String, any AudioFormatDecoder.Type, [UInt8])] = MP3Fixtures.all.map { ($0.name, MP3FormatDecoder.self, $0.bytes) }
        for (name, type, data, format) in [
            ("m4a", "m4af", "aac", AACFormatDecoder.self as any AudioFormatDecoder.Type),
            ("aac", "adts", "aac", AACFormatDecoder.self),
            ("aif", "AIFF", "BEI24", AIFFFormatDecoder.self),
            ("aifc", "AIFC", "BEF32", AIFFFormatDecoder.self),
            ("wav", "WAVE", "LEI16", WAVFormatDecoder.self),
            ("rf64.wav", "RF64", "LEF32", WAVFormatDecoder.self),
        ] {
            let url = try Tools.convert(src, in: dir.url, name: "fuzz.\(name)", format: type, data: data, extra: data == "aac" ? ["-b", "64000"] : [])
            out.append((name, format, try bytes(url)))
        }
        return out
    }

    func testTruncationsNeverTrap() throws {
        for (name, format, data) in try Self.corpus() {
            var cut = 0
            while cut < data.count {
                exercise(format, Array(data.prefix(cut)), seed: UInt64(cut))
                cut += cut < 1200 ? 3 : 1 + data.count / 300
            }
            print("\(name): truncations done")
        }
    }

    func testGarbageAndCrossFormatInput() throws {
        var rng = SeededRandom(state: 0xC0DEC)
        var inputs: [[UInt8]] = [[], [0], [0xFF, 0xFB], Array("ID3".utf8), Array("RIFF".utf8), Array("FORM".utf8)]
        for n in [7, 64, 100, 1000, 10_000] { inputs.append((0..<n).map { _ in UInt8(truncatingIfNeeded: rng.next()) }) }
        // Plausible headers over garbage.
        for head in ["RIFF\u{0}\u{0}\u{0}\u{0}WAVE", "RF64\u{0}\u{0}\u{0}\u{0}WAVEds64", "FORM\u{0}\u{0}\u{0}\u{0}AIFC", "\u{0}\u{0}\u{0}\u{18}ftypM4A "] {
            for _ in 0..<50 { inputs.append(Array(head.utf8) + (0..<rng.below(400)).map { _ in UInt8(truncatingIfNeeded: rng.next()) }) }
        }
        for _ in 0..<50 { inputs.append([0xFF, 0xF1] + (0..<rng.below(400)).map { _ in UInt8(truncatingIfNeeded: rng.next()) }) }
        for _ in 0..<50 { inputs.append([0xFF, 0xFB, 0x90, 0x64] + (0..<rng.below(4000)).map { _ in UInt8(truncatingIfNeeded: rng.next()) }) }
        inputs += try Self.corpus().map(\.2)
        for (i, input) in inputs.enumerated() {
            for format in Self.decoders {
                _ = format.matches(prefix: Array(input.prefix(64)))
                exercise(format, input, seed: UInt64(i))
            }
        }
    }

    /// The seeded mutation-fuzz loop: `UZIQ_FUZZ_ITERATIONS` mutations per corpus file
    /// (default 300).
    func testMutationFuzz() throws {
        let iterations = Int(ProcessInfo.processInfo.environment["UZIQ_FUZZ_ITERATIONS"] ?? "") ?? 300
        let start = Date()
        var opened = 0, total = 0
        for (name, format, data) in try Self.corpus() {
            var rng = SeededRandom(state: 0x5EED ^ UInt64(data.count))
            var ok = 0
            for i in 0..<iterations {
                let m = mutate(data, &rng)
                if (try? format.open(ArrayByteSource(m))) != nil { ok += 1 }
                exercise(format, m, seed: UInt64(i))
                // And to every other decoder, now and then.
                if i % 10 == 0 { for other in Self.decoders { exercise(other, m, seed: UInt64(i)) } }
            }
            opened += ok
            total += iterations
            print("\(name): \(iterations) mutations, \(ok) still open")
        }
        print("mutation fuzz: \(total) inputs, \(opened) opened, \(fixed(Date().timeIntervalSince(start), 1)) s")
    }

    /// Seeking anywhere, including far outside the stream, on every format.
    func testSeekAnywhere() throws {
        for (name, format, data) in try Self.corpus() {
            let d = try format.open(ArrayByteSource(data))
            let total = try XCTUnwrap(d.info.totalFrames, name)
            for target in [Int64.min, -1, 0, total / 3, total - 1, total, total + 1, Int64.max] {
                try d.seek(toFrame: target)
                let block = try d.read(maxFrames: 100)
                let expected = Int(max(0, min(100, total - max(0, min(target, total)))))
                XCTAssertEqual(block.first?.count ?? 0, expected, "\(name): seek to \(target)")
            }
            XCTAssertTrue(try d.read(maxFrames: 0).allSatisfy(\.isEmpty))
            XCTAssertTrue(try d.read(maxFrames: -5).allSatisfy(\.isEmpty))
        }
    }
}
