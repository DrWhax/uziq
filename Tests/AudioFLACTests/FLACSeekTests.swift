import AudioCodecAPI
import AudioFLAC
import Foundation
import XCTest

final class FLACSeekTests: XCTestCase {
    /// Random seeks, each followed by a read, must match decoding from the start.
    private func checkSeeks(_ bytes: [UInt8], seed: UInt64, count: Int = 300, label: String) throws {
        let reference = try decodeAll(FLACFormatDecoder.open(ArrayByteSource(bytes)))
        let total = reference.first?.count ?? 0
        XCTAssertGreaterThan(total, 0)
        let decoder = try FLACFormatDecoder.open(ArrayByteSource(bytes))
        var rng = SeededRandom(seed: seed)
        var targets: [Int] = [0, total - 1, total, total + 5_000, 1, total / 2]
        for _ in 0..<count { targets.append(Int.random(in: 0...(total + 100), using: &rng)) }
        for (i, target) in targets.enumerated() {
            try decoder.seek(toFrame: Int64(target))
            let length = [1, 17, 4_096, 10_000][i % 4]
            var got = [[Float]](repeating: [], count: reference.count)
            // Several reads, since one may return fewer frames than asked.
            while got[0].count < length {
                let part = try decoder.read(maxFrames: length - got[0].count)
                guard let first = part.first, !first.isEmpty else { break }
                for c in 0..<part.count { got[c].append(contentsOf: part[c]) }
            }
            let start = min(target, total)
            let end = min(total, start + length)
            let expected = reference.map { Array($0[start..<end]) }
            if let mismatch = firstMismatch(got, expected) {
                XCTFail("\(label): seek to \(target) then read \(length): mismatch at \(mismatch)")
                return
            }
        }
        // Seeks without reads in between, then a read.
        try decoder.seek(toFrame: Int64(total / 3))
        try decoder.seek(toFrame: Int64(total / 4))
        try decoder.seek(toFrame: 7)
        let part = try decoder.read(maxFrames: 100)
        XCTAssertNil(firstMismatch(part, reference.map { Array($0[7..<min(total, 107)]) }), label)
    }

    private func encoded(seekTable: Bool, variable: Bool, total: Bool = true, seed: UInt64) -> [UInt8] {
        let pcm = synthesize(.mixed, frames: 400_000, channels: 2, bits: 16, sampleRate: 44_100, seed: seed)
        var encoder = TestFLACEncoder(.init(
            blockSizes: variable ? [4_096, 1_152, 333, 2_048, 16] : [4_096],
            variableBlockSize: variable,
            seekPointInterval: seekTable ? 44_100 : nil,
            writeTotalSamples: total,
            seed: seed))
        return encoder.encode(pcm).bytes
    }

    func testSeekWithSeekTable() throws {
        try checkSeeks(encoded(seekTable: true, variable: false, seed: 1), seed: 1, label: "fixed, seek table")
        try checkSeeks(encoded(seekTable: true, variable: true, seed: 2), seed: 2, label: "variable, seek table")
    }

    func testSeekWithoutSeekTable() throws {
        try checkSeeks(encoded(seekTable: false, variable: false, seed: 3), seed: 3, label: "fixed, bisection")
        try checkSeeks(encoded(seekTable: false, variable: true, seed: 4), seed: 4, label: "variable, bisection")
    }

    func testSeekWithUnknownLength() throws {
        try checkSeeks(encoded(seekTable: false, variable: false, total: false, seed: 5), seed: 5, label: "no total")
    }

    func testSeekWithWrongSeekTable() throws {
        // Seek points that point at the wrong place must not break seeking.
        var bytes = encoded(seekTable: true, variable: false, seed: 6)
        guard let table = findMetadataBlock(bytes, type: 3) else { return XCTFail("no seek table") }
        var rng = SeededRandom(seed: 6)
        for i in stride(from: table.body, to: table.body + table.length - 18, by: 18) {
            // Corrupt the offsets of some points.
            if Bool.random(using: &rng) { bytes[i + 13] ^= UInt8.random(in: 1...255, using: &rng) }
        }
        try checkSeeks(bytes, seed: 6, count: 100, label: "corrupt seek table")
    }

    func testSeekInAfconvertFile() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pcm = synthesize(.chirp, frames: 96_000 * 10, channels: 2, bits: 24, sampleRate: 96_000, seed: 7)
        let wav = directory.appendingPathComponent("s.wav")
        let flac = directory.appendingPathComponent("s.flac")
        try writeWAV(pcm, bits: 24, sampleRate: 96_000, to: wav)
        XCTAssertEqual(try runTool("/usr/bin/afconvert", ["-f", "flac", "-d", "flac", wav.path, flac.path]), 0)
        try checkSeeks([UInt8](Data(contentsOf: flac)), seed: 7, label: "afconvert")
    }

    func testSeekPerformance() throws {
        // A long stream without a seek table: bisection must keep seeks cheap.
        let pcm = synthesize(.noise, frames: 44_100 * 60, channels: 2, bits: 16, sampleRate: 44_100, seed: 8)
        var encoder = TestFLACEncoder(.init(seed: 8, allowLPC: false))
        let source = CountingByteSource(encoder.encode(pcm).bytes)
        let decoder = try FLACFormatDecoder.open(source)
        var rng = SeededRandom(seed: 8)
        let readsBefore = source.reads
        for _ in 0..<50 {
            try decoder.seek(toFrame: Int64.random(in: 0..<Int64(pcm[0].count), using: &rng))
            _ = try decoder.read(maxFrames: 10)
        }
        // About log2(file size / 64 KiB) probes per seek, each at most one window read or so.
        XCTAssertLessThan((source.reads - readsBefore) / 50, 40)
    }
}

/// The body offset and length of the first metadata block of `type`.
func findMetadataBlock(_ b: [UInt8], type: UInt8) -> (body: Int, length: Int)? {
    var p = 4
    while p + 4 <= b.count {
        let length = Int(b[p + 1]) << 16 | Int(b[p + 2]) << 8 | Int(b[p + 3])
        if b[p] & 0x7F == type { return (p + 4, length) }
        if b[p] & 0x80 != 0 { return nil }
        p += 4 + length
    }
    return nil
}
