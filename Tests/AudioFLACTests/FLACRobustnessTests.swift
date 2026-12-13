import AudioCodecAPI
import AudioFLAC
import Foundation
import XCTest

/// Malformed input must produce errors, silence or a shorter stream: never a
/// trap, a hang or unbounded memory.
final class FLACRobustnessTests: XCTestCase {
    private func sample(bits: Int = 16, channels: Int = 2, frames: Int = 30_000, variable: Bool = false,
                        seekTable: Bool = true, seed: UInt64 = 1) -> (bytes: [UInt8], encoded: TestFLACEncoder.Encoded) {
        let pcm = synthesize(.mixed, frames: frames, channels: channels, bits: bits, sampleRate: 44_100, seed: seed)
        var encoder = TestFLACEncoder(.init(bits: bits, blockSizes: variable ? [1_024, 4_096, 100] : [2_048],
                                            variableBlockSize: variable, seekPointInterval: seekTable ? 5_000 : nil,
                                            extraMetadata: true, seed: seed))
        let encoded = encoder.encode(pcm)
        return (encoded.bytes, encoded)
    }

    /// Opens and decodes everything (plus a few seeks); returns the frame count, or nil if open failed.
    @discardableResult
    private func exercise(_ bytes: [UInt8], seeks: Bool = true) -> Int? {
        let source = CountingByteSource(bytes)
        guard let decoder = try? FLACFormatDecoder.open(source) else { return nil }
        let channels = decoder.info.channels
        XCTAssertTrue((1...8).contains(channels))
        var frames = 0
        var reads = 0
        while let part = try? decoder.read(maxFrames: 3_000), let first = part.first, !first.isEmpty {
            XCTAssertEqual(part.count, channels)
            for channel in part {
                XCTAssertEqual(channel.count, first.count)
                for v in channel where !(v >= -1 && v <= 1) { XCTFail("sample out of range: \(v)"); break }
            }
            frames += first.count
            reads += 1
            if reads > 100_000 { XCTFail("decoder does not end"); break }
        }
        if seeks {
            for target: Int64 in [0, Int64(frames / 2), Int64(frames) + 10, 1 << 40, -5] {
                try? decoder.seek(toFrame: target)
                _ = try? decoder.read(maxFrames: 100)
            }
        }
        XCTAssertLessThanOrEqual(source.largestRead, 4 * 1_024 * 1_024 + 64 * 1_024)
        return frames
    }

    func testTruncatedFiles() throws {
        let (bytes, encoded) = sample(seed: 2)
        let reference = try decodeAll(FLACFormatDecoder.open(ArrayByteSource(bytes)))
        var cuts = Array(0..<min(200, bytes.count))
        cuts += stride(from: 200, to: bytes.count, by: 97)
        cuts += encoded.frameOffsets.flatMap { [$0 - 1, $0, $0 + 1, $0 + 5, $0 + 20] }
        for cut in cuts where cut >= 0 && cut < bytes.count {
            let prefix = Array(bytes[0..<cut])
            let source = ArrayByteSource(prefix)
            guard let decoder = try? FLACFormatDecoder.open(source) else { continue }
            let decoded = try decodeAll(decoder, chunk: 5_000)
            // Every frame that ends before the cut decodes exactly as in the whole file.
            var complete = 0
            for (offset, start) in zip(encoded.frameOffsets, encoded.frameStarts) where offset <= cut { complete = start }
            XCTAssertGreaterThanOrEqual(decoded[0].count, complete, "cut \(cut)")
            let n = min(decoded[0].count, complete)
            XCTAssertNil(firstMismatch(decoded.map { Array($0[0..<n]) }, reference.map { Array($0[0..<n]) }), "cut \(cut)")
        }
    }

    func testSingleBitFlipsAreConcealed() throws {
        let (bytes, encoded) = sample(seed: 3)
        let reference = try decodeAll(FLACFormatDecoder.open(ArrayByteSource(bytes)))
        let audioStart = encoded.frameOffsets[0]
        var rng = SeededRandom(seed: 3)
        for _ in 0..<400 {
            var damaged = bytes
            let bit = Int.random(in: (audioStart * 8)..<(bytes.count * 8), using: &rng)
            damaged[bit / 8] ^= 1 << UInt8(bit % 8)
            let decoded = try decodeAll(FLACFormatDecoder.open(ArrayByteSource(damaged)), chunk: 4_096)
            // The stream keeps its length; only the damaged frame (or two) differ.
            // (Damage that makes the last frame run past the end of the file
            // looks like truncation, which ends the stream.)
            if bit / 8 >= encoded.frameOffsets.last!, decoded[0].count == encoded.frameStarts.last! {
                continue
            }
            XCTAssertEqual(decoded[0].count, reference[0].count, "bit \(bit)")
            var first = Int.max, last = -1
            for c in 0..<reference.count {
                for i in 0..<min(decoded[c].count, reference[c].count) where decoded[c][i] != reference[c][i] {
                    first = min(first, i); last = max(last, i)
                }
            }
            if last >= 0 { XCTAssertLessThanOrEqual(last - first, 2 * 2_048, "bit \(bit)") }
        }
    }

    func testDamagedVariableBlockSizeStream() throws {
        let (bytes, encoded) = sample(variable: true, seed: 4)
        let reference = try decodeAll(FLACFormatDecoder.open(ArrayByteSource(bytes)))
        var rng = SeededRandom(seed: 4)
        for _ in 0..<200 {
            var damaged = bytes
            let at = Int.random(in: encoded.frameOffsets[0]..<bytes.count, using: &rng)
            for i in at..<min(bytes.count, at + Int.random(in: 1...40, using: &rng)) { damaged[i] = UInt8.random(in: 0...255, using: &rng) }
            let decoded = try decodeAll(FLACFormatDecoder.open(ArrayByteSource(damaged)))
            XCTAssertEqual(decoded[0].count, reference[0].count, "damage at \(at)")
        }
    }

    func testRandomGarbage() {
        var rng = SeededRandom(seed: 5)
        for i in 0..<500 {
            let length = Int.random(in: 0...20_000, using: &rng)
            var bytes = (0..<length).map { _ in UInt8.random(in: 0...255, using: &rng) }
            if i % 2 == 0 && bytes.count >= 4 { bytes.replaceSubrange(0..<4, with: Array("fLaC".utf8)) }
            exercise(bytes)
        }
    }

    func testValidHeaderFollowedByGarbage() {
        let (bytes, encoded) = sample(seed: 6)
        var rng = SeededRandom(seed: 6)
        for _ in 0..<200 {
            var garbage = Array(bytes[0..<encoded.frameOffsets[0]])
            for _ in 0..<Int.random(in: 0...60_000, using: &rng) {
                // Garbage with many sync codes, so resynchronisation gets exercised.
                garbage.append(Int.random(in: 0..<50, using: &rng) == 0 ? 0xFF : UInt8.random(in: 0...255, using: &rng))
                if garbage.last == 0xFF && Bool.random(using: &rng) { garbage.append(0xF8) }
            }
            exercise(garbage)
        }
    }

    func testHugeDeclaredSizes() throws {
        let (bytes, encoded) = sample(seed: 7)
        // Metadata block length past the end of the file.
        var b = bytes
        b[5] = 0xFF; b[6] = 0xFF; b[7] = 0xFF
        XCTAssertThrowsError(try FLACFormatDecoder.open(ArrayByteSource(b)))
        // Huge maximum frame size, total samples and block sizes in STREAMINFO.
        b = bytes
        for i in 8...17 { b[i] = 0xFF }
        b[21] |= 0x0F; for i in 22...25 { b[i] = 0xFF }
        exercise(b)
        // ID3v2 tag that claims to be larger than the file.
        XCTAssertThrowsError(try FLACFormatDecoder.open(ArrayByteSource(Array("ID3".utf8) + [4, 0, 0, 0x7F, 0x7F, 0x7F, 0x7F] + bytes)))
        // Frame headers declaring 65536-sample blocks (invalid) and maximal uncommon sizes.
        b = bytes
        for offset in encoded.frameOffsets {
            b[offset + 2] = (b[offset + 2] & 0x0F) | 0x70  // block size: 16-bit field follows
        }
        exercise(b)
        // A seek table claiming millions of points.
        if let table = findMetadataBlock(bytes, type: 3) {
            b = bytes
            b[table.body - 3] = 0xFF
            exercise(b)
        }
        // Zero sample rate, too few bits per sample.
        b = bytes
        b[18] = 0; b[19] = 0; b[20] &= 0x0F
        XCTAssertThrowsError(try FLACFormatDecoder.open(ArrayByteSource(b)))
        b = bytes
        b[20] &= 0xFE; b[21] &= 0x0F  // bits per sample 1
        XCTAssertThrowsError(try FLACFormatDecoder.open(ArrayByteSource(b)))
    }

    func testLargestLegalFrames() throws {
        // 8 channels × 65535 samples of 32-bit noise, all VERBATIM: a ~2 MB frame.
        let pcm = synthesize(.noise, frames: 65_535 * 2 + 5, channels: 8, bits: 32, sampleRate: 48_000, seed: 8)
        var encoder = TestFLACEncoder(.init(sampleRate: 48_000, bits: 32, blockSizes: [65_535],
                                            allowFixed: false, allowLPC: false, allowEscape: false, allowWasted: false))
        let bytes = encoder.encode(pcm).bytes
        let decoded = try decodeAll(FLACFormatDecoder.open(CountingByteSource(bytes)))
        XCTAssertNil(firstMismatch(decoded, expectedFloats(pcm, bits: 32)))
    }

    func testMutationFuzz() {
        let seeds: [[UInt8]] = [
            sample(seed: 10).bytes,
            sample(bits: 24, channels: 1, frames: 10_000, variable: true, seed: 11).bytes,
            sample(bits: 8, channels: 6, frames: 5_000, seekTable: false, seed: 12).bytes,
            sample(bits: 32, channels: 2, frames: 8_000, seed: 13).bytes,
        ]
        let iterations = Int(ProcessInfo.processInfo.environment["UZIQ_FLAC_FUZZ_ITERATIONS"] ?? "") ?? 5_000
        var rng = SeededRandom(seed: 0xF1AC)
        let interesting: [UInt8] = [0x00, 0xFF, 0x7F, 0x80, 0xF8, 0xF9, 0x01, 0xFE]
        let started = Date()
        for iteration in 0..<iterations {
            var b = seeds[iteration % seeds.count]
            for _ in 0..<Int.random(in: 1...8, using: &rng) {
                guard !b.isEmpty else { break }
                let at = Int.random(in: 0..<b.count, using: &rng)
                switch Int.random(in: 0..<7, using: &rng) {
                case 0: b[at] ^= 1 << UInt8.random(in: 0...7, using: &rng)
                case 1: b[at] = interesting.randomElement(using: &rng)!
                case 2: b[at] = UInt8.random(in: 0...255, using: &rng)
                case 3: b.removeSubrange(at..<min(b.count, at + Int.random(in: 1...64, using: &rng)))
                case 4: b.insert(contentsOf: (0..<Int.random(in: 1...64, using: &rng)).map { _ in UInt8.random(in: 0...255, using: &rng) }, at: at)
                case 5: b.removeSubrange(at..<b.count)
                default:
                    // Mutations concentrated in the preamble and first frame headers.
                    let early = Int.random(in: 0..<min(b.count, 200), using: &rng)
                    b[early] = UInt8.random(in: 0...255, using: &rng)
                }
            }
            let t0 = Date()
            exercise(b, seeks: iteration % 4 == 0)
            let elapsed = Date().timeIntervalSince(t0)
            XCTAssertLessThan(elapsed, 5, "iteration \(iteration) took \(elapsed) s")
        }
        print("FLAC mutation fuzz: \(iterations) iterations in \(Date().timeIntervalSince(started)) s")
    }
}
