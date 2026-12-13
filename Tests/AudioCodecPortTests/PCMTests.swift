// AudioPCM against AudioToolbox: every WAV/AIFF sample format bit for bit, seeking, the
// chunk-structure tolerances, and streaming in bounded reads.

import AudioCodecAPI
import Foundation
import XCTest
@testable import AudioPCM

final class PCMTests: XCTestCase {
    static let rate = 44_100

    /// afconvert targets: (file type, data format, extension).
    static let afconvertFormats: [(String, String, String)] = [
        ("WAVE", "UI8", "wav"), ("WAVE", "LEI16", "wav"), ("WAVE", "LEI24", "wav"), ("WAVE", "LEI32", "wav"),
        ("WAVE", "LEF32", "wav"), ("WAVE", "LEF64", "wav"),
        ("RF64", "LEI16", "wav"), ("RF64", "LEF32", "wav"), ("BW64", "LEI24", "wav"),
        ("AIFF", "I8", "aif"), ("AIFF", "BEI16", "aif"), ("AIFF", "BEI24", "aif"), ("AIFF", "BEI32", "aif"),
        ("AIFC", "BEI16", "aifc"), ("AIFC", "BEF32", "aifc"), ("AIFC", "BEF64", "aifc"), ("AIFC", "UI8", "aifc"),
    ]

    func decoderType(_ data: [UInt8]) -> (any AudioFormatDecoder.Type)? {
        let prefix = Array(data.prefix(64))
        if WAVFormatDecoder.matches(prefix: prefix) { return WAVFormatDecoder.self }
        if AIFFFormatDecoder.matches(prefix: prefix) { return AIFFFormatDecoder.self }
        return nil
    }

    func assertBitExact(_ ours: Decoded, _ oracle: Decoded, _ name: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(ours.channels, oracle.channels, name, file: file, line: line)
        XCTAssertEqual(ours.sampleRate, oracle.sampleRate, name, file: file, line: line)
        XCTAssertEqual(ours.frames, oracle.frames, "\(name): frames", file: file, line: line)
        var mismatches = 0, first: (Int, Int, Float, Float)?
        for c in 0..<min(ours.channels, oracle.channels) {
            for i in 0..<min(ours.frames, oracle.frames) where ours.samples[c][i].bitPattern != oracle.samples[c][i].bitPattern {
                mismatches += 1
                if first == nil { first = (c, i, ours.samples[c][i], oracle.samples[c][i]) }
            }
        }
        XCTAssertEqual(mismatches, 0, "\(name): first mismatch \(String(describing: first))", file: file, line: line)
    }

    func testEveryFormatIsBitExactWithAudioToolbox() throws {
        let dir = try TempDir()
        let source = dir.file("source.wav")
        try write(floatWAV(Signal.extremes(frames: 30_011, channels: 2), sampleRate: Self.rate), to: source)
        for (type, data, ext) in Self.afconvertFormats {
            let name = "\(type) \(data)"
            let url = try Tools.convert(source, in: dir.url, name: "\(type)-\(data).\(ext)", format: type, data: data)
            let fileBytes = try bytes(url)
            let format = try XCTUnwrap(decoderType(fileBytes), "\(name): not recognised")
            let decoder = try format.open(try FileByteSource(url))
            let oracle = try XCTUnwrap(AudioToolboxOracle.decode(url), name)
            let ours = try decodeAll(decoder, chunk: 3001)
            XCTAssertEqual(decoder.info.codec, "PCM")
            XCTAssertEqual(decoder.info.totalFrames, Int64(oracle.frames), name)
            assertBitExact(ours, oracle, name)
            print("\(name): \(ours.frames) frames, \(decoder.info.bitsPerSample ?? 0) bits, \(decoder.info.bitrate ?? 0) bit/s — bit-exact")
        }
    }

    func testSeekIsSampleAccurate() throws {
        let dir = try TempDir()
        let source = dir.file("source.wav")
        try write(floatWAV(Signal.make(frames: 50_000, channels: 2, sampleRate: Self.rate), sampleRate: Self.rate), to: source)
        for (type, data, ext) in [("WAVE", "LEI24", "wav"), ("AIFF", "BEI16", "aif"), ("WAVE", "LEF64", "wav")] {
            let url = try Tools.convert(source, in: dir.url, name: "seek-\(data).\(ext)", format: type, data: data)
            let format = try XCTUnwrap(decoderType(try bytes(url)))
            let full = try decodeAll(try format.open(try FileByteSource(url)))
            let d = try format.open(try FileByteSource(url))
            var rng = SeededRandom(state: 99)
            for _ in 0..<25 {
                let at = rng.below(full.frames + 10) - 5
                try d.seek(toFrame: Int64(at))
                let got = try readFrames(d, 777)
                let lo = max(0, min(at, full.frames)), hi = min(full.frames, lo + 777)
                for c in 0..<2 { XCTAssertEqual(got[c], Array(full.samples[c][lo..<hi]), "\(type) \(data) seek to \(at)") }
            }
            try d.seek(toFrame: Int64.max)
            XCTAssertTrue(try d.read(maxFrames: 100).allSatisfy(\.isEmpty))
        }
    }

    // MARK: crafted structures

    /// 16-bit stereo frames with known values.
    static let known: [Int16] = (0..<2000).map { Int16(truncatingIfNeeded: $0 &* 977 &- 30000) } + [Int16.min, Int16.max, 0, -1]
    static var knownData: [UInt8] { known.flatMap { le16(UInt16(bitPattern: $0)) } }
    static var knownFloats: [[Float]] {
        deinterleave(known.map { Float($0) / 32768 }, channels: 2)
    }
    static let fmt16: [UInt8] = le16(1) + le16(2) + le32(44_100) + le32(44_100 * 4) + le16(4) + le16(16)

    func decode(_ data: [UInt8]) throws -> (Decoded, AudioStreamInfo) {
        let format = try XCTUnwrap(decoderType(data))
        let d = try format.open(ArrayByteSource(data))
        return (try decodeAll(d), d.info)
    }

    func testWAVChunkTolerances() throws {
        let data = Self.knownData
        let expected = Self.knownFloats
        // Unknown chunks, an odd-sized one padded and one not padded.
        let odd = Array("LIST".utf8) + le32(5) + [1, 2, 3, 4, 5]
        let variants: [(String, [UInt8])] = [
            ("plain", riff(fmt: Self.fmt16, data: data)),
            ("odd chunk padded", riff(fmt: Self.fmt16, data: data, extraChunks: odd + [0] + Array("junk".utf8) + le32(3) + [9, 9, 9, 0])),
            ("odd chunk unpadded", riff(fmt: Self.fmt16, data: data, extraChunks: odd + Array("junk".utf8) + le32(4) + [9, 9, 9, 9])),
            ("trailing junk", riff(fmt: Self.fmt16, data: data) + Array("garbage after the data chunk".utf8)),
            ("fmt with cbSize", riff(fmt: Self.fmt16 + le16(0), data: data)),
        ]
        for (name, file) in variants {
            let (d, info) = try decode(file)
            XCTAssertEqual(d.samples, expected, name)
            XCTAssertEqual(info.totalFrames, Int64(Self.known.count / 2), name)
            XCTAssertEqual(info.bitsPerSample, 16)
        }
        // Streamed WAVs: data size 0 or 0xFFFFFFFF means the rest of the file (an odd byte at
        // the end is not a whole frame).
        for size: UInt32 in [0, 0xFFFF_FFFF] {
            var file = riff(fmt: Self.fmt16, data: data)
            let i = file.count - data.count - 4
            file.replaceSubrange(i ..< i + 4, with: le32(size))
            file.replaceSubrange(4 ..< 8, with: le32(size))
            let (d, _) = try decode(file + [0x55])
            XCTAssertEqual(d.samples, expected, "data size \(size)")
        }
        // A data chunk longer than the file is cut at the end of the file.
        var long = riff(fmt: Self.fmt16, data: data)
        long.replaceSubrange(long.count - data.count - 4 ..< long.count - data.count, with: le32(UInt32(data.count + 1000)))
        XCTAssertEqual(try decode(long).0.samples, expected)
        // Refusals.
        let ulaw = le16(7) + le16(1) + le32(8000) + le32(8000) + le16(1) + le16(8)
        XCTAssertThrowsError(try WAVFormatDecoder.open(ArrayByteSource(riff(fmt: ulaw, data: [1, 2, 3])))) {
            XCTAssertEqual(($0 as? AudioCodecError).map { if case .unsupported = $0 { true } else { false } }, true)
        }
        XCTAssertThrowsError(try WAVFormatDecoder.open(ArrayByteSource(Array("RIFF".utf8) + le32(4) + Array("WAVE".utf8))))
        XCTAssertThrowsError(try WAVFormatDecoder.open(ArrayByteSource(riff(fmt: Array(Self.fmt16.prefix(14)), data: data))))
        let nineChannels = le16(1) + le16(9) + le32(44_100) + le32(0) + le16(18) + le16(16)
        XCTAssertThrowsError(try WAVFormatDecoder.open(ArrayByteSource(riff(fmt: nineChannels, data: data))))
        let badRate = le16(1) + le16(2) + le32(1000) + le32(0) + le16(4) + le16(16)
        XCTAssertThrowsError(try WAVFormatDecoder.open(ArrayByteSource(riff(fmt: badRate, data: data))))
    }

    static let pcmGUID: [UInt8] = [0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xAA, 0x00, 0x38, 0x9B, 0x71]
    static let floatGUID: [UInt8] = [0x03] + Array(pcmGUID.dropFirst())

    func testExtensibleAndCraftedFilesMatchAudioToolbox() throws {
        let dir = try TempDir()
        var rng = SeededRandom(state: 5)
        let frames = 4001
        func extensible(channels: Int, container: Int, valid: Int, guid: [UInt8], mask: UInt32) -> [UInt8] {
            le16(0xFFFE) + le16(UInt16(channels)) + le32(48_000) + le32(UInt32(48_000 * channels * container / 8))
                + le16(UInt16(channels * container / 8)) + le16(UInt16(container)) + le16(22) + le16(UInt16(valid)) + le32(mask) + guid
        }
        // 24 valid bits in 32-bit containers (low byte zero), 3 channels.
        var data24in32: [UInt8] = []
        for _ in 0 ..< frames * 3 { data24in32 += [0] + (0..<3).map { _ in UInt8(truncatingIfNeeded: rng.next()) } }
        // Plain 16-bit in an extensible header, stereo, and float32.
        let data16 = (0 ..< frames * 2).flatMap { _ in le16(UInt16(truncatingIfNeeded: rng.next())) }
        // Floats beyond ±1 (up to ±2) pass through unclipped, as in AudioToolbox.
        let dataF = (0 ..< frames * 2).flatMap { i in le32((Float(i % 2001) / 500 - 2).bitPattern) }
        // An AIFC 'sowt' (little-endian 16-bit) file with an SSND offset and an odd chunk.
        func extended(_ rate: Int) -> [UInt8] {
            var e = 16383 + 63, m = UInt64(rate)
            while m & (1 << 63) == 0 { m <<= 1; e -= 1 }
            return be16(UInt16(e)) + (0..<8).map { UInt8(truncatingIfNeeded: m >> (56 - 8 * $0)) }
        }
        func aifc(_ compression: String, bits: Int, data: [UInt8], channels: Int = 2) -> [UInt8] {
            let n = data.count / (channels * ((bits + 7) / 8))
            let comm = be16(UInt16(channels)) + be32(UInt32(n)) + be16(UInt16(bits)) + extended(44_100) + Array(compression.utf8) + [0, 0]
            let ssnd = be32(4) + be32(0) + [0, 0, 0, 0] + data
            var body = Array("AIFC".utf8) + Array("FVER".utf8) + be32(4) + be32(0xA280_5140)
            body += Array("NAME".utf8) + be32(3) + Array("abc".utf8) + [0]
            body += Array("COMM".utf8) + be32(UInt32(comm.count)) + comm
            body += Array("SSND".utf8) + be32(UInt32(ssnd.count)) + ssnd
            return Array("FORM".utf8) + be32(UInt32(body.count)) + body
        }
        let cases: [(String, [UInt8])] = [
            ("extensible 24-in-32 ×3", riff(fmt: extensible(channels: 3, container: 32, valid: 24, guid: Self.pcmGUID, mask: 7), data: data24in32)),
            ("extensible 16 ×2", riff(fmt: extensible(channels: 2, container: 16, valid: 16, guid: Self.pcmGUID, mask: 3), data: data16)),
            ("extensible float ×2", riff(fmt: extensible(channels: 2, container: 32, valid: 32, guid: Self.floatGUID, mask: 3), data: dataF)),
            ("AIFC sowt", aifc("sowt", bits: 16, data: data16)),
            ("AIFC NONE 12-bit", aifc("NONE", bits: 12, data: data16.enumerated().map { $0.offset % 2 == 1 ? $0.element & 0xF0 : $0.element })),
        ]
        for (i, (name, file)) in cases.enumerated() {
            let url = dir.file("crafted-\(i).\(name.hasPrefix("AIFC") ? "aifc" : "wav")")
            try write(file, to: url)
            let (ours, info) = try decode(file)
            guard let oracle = AudioToolboxOracle.decode(url) else { XCTFail("\(name): AudioToolbox cannot read it"); continue }
            assertBitExact(ours, oracle, name)
            print("\(name): \(ours.frames) frames, \(info.bitsPerSample ?? 0) bits — bit-exact")
        }
    }

    func testAIFFExtendedRates() {
        // 44100, 48000, 8000, 384000 and 22050.5 (rounded) as 80-bit extended.
        func ext(_ e: Int, _ m: UInt64) -> [UInt8] { be16(UInt16(e)) + (0..<8).map { UInt8(truncatingIfNeeded: m >> (56 - 8 * $0)) } }
        XCTAssertEqual(AIFFFormatDecoder.extendedToInt(ext(0x400E, 0xAC44_0000_0000_0000)), 44_100)
        XCTAssertEqual(AIFFFormatDecoder.extendedToInt(ext(0x400E, 0xBB80_0000_0000_0000)), 48_000)
        XCTAssertEqual(AIFFFormatDecoder.extendedToInt(ext(0x400B, 0xFA00_0000_0000_0000)), 8_000)
        XCTAssertEqual(AIFFFormatDecoder.extendedToInt(ext(0x4011, 0xBB80_0000_0000_0000)), 384_000)
        XCTAssertEqual(AIFFFormatDecoder.extendedToInt(ext(0x400D, 0xAC44_0000_0000_0000)), 22_050)
        XCTAssertEqual(AIFFFormatDecoder.extendedToInt(ext(0x400D, 0xAC45_0000_0000_0000)), 22_051)   // 22050.5 → 22051
        XCTAssertNil(AIFFFormatDecoder.extendedToInt(ext(0xC00E, 0xAC44_0000_0000_0000)))              // negative
        XCTAssertNil(AIFFFormatDecoder.extendedToInt(ext(0x7FFF, UInt64.max)))                         // huge
        XCTAssertNil(AIFFFormatDecoder.extendedToInt(ext(0, 0)))
    }

    func testStreamsInBoundedReads() throws {
        // 40 MB of 24-bit stereo: never read in one piece.
        let frames = 40 << 20 / 6
        var data = [UInt8](repeating: 0, count: frames * 6)
        for i in stride(from: 0, to: data.count, by: 4093) { data[i] = UInt8(truncatingIfNeeded: i) }
        let fmt = le16(1) + le16(2) + le32(96_000) + le32(96_000 * 6) + le16(6) + le16(24)
        let source = CountingByteSource(ArrayByteSource(riff(fmt: fmt, data: data)))
        let d = try WAVFormatDecoder.open(source)
        XCTAssertEqual(d.info.totalFrames, Int64(frames))
        XCTAssertEqual(d.info.bitrate, 96_000 * 2 * 24)
        XCTAssertLessThan(source.bytesRead, 4096)          // opening reads only headers
        let start = Date()
        var total = 0
        while true {
            let b = try d.read(maxFrames: 1 << 20)
            guard let f = b.first, !f.isEmpty else { break }
            total += f.count
        }
        XCTAssertEqual(total, frames)
        XCTAssertLessThanOrEqual(source.largestRead, 1 << 20)
        print("40 MB 24-bit WAV: \(source.reads) reads, largest \(source.largestRead) bytes, \(fixed(Date().timeIntervalSince(start), 2)) s")
    }

    func testMatches() {
        XCTAssertTrue(WAVFormatDecoder.matches(prefix: Array("RIFF\0\0\0\0WAVEfmt ".utf8)))
        XCTAssertTrue(WAVFormatDecoder.matches(prefix: Array("RF64".utf8) + [0xFF, 0xFF, 0xFF, 0xFF] + Array("WAVEds64".utf8)))
        XCTAssertFalse(WAVFormatDecoder.matches(prefix: Array("RIFF\0\0\0\0AVI LIST".utf8)))
        XCTAssertTrue(AIFFFormatDecoder.matches(prefix: Array("FORM\0\0\0\0AIFFCOMM".utf8)))
        XCTAssertTrue(AIFFFormatDecoder.matches(prefix: Array("FORM\0\0\0\0AIFCFVER".utf8)))
        XCTAssertFalse(AIFFFormatDecoder.matches(prefix: Array("FORM\0\0\0\08SVX".utf8)))
        XCTAssertFalse(WAVFormatDecoder.matches(prefix: []))
    }
}
