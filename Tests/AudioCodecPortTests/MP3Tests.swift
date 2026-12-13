// AudioMP3: MP3FormatDecoder against AudioToolbox (gapless length and alignment, sample
// values), sample-accurate seeking, tags; and the decoder tests ported from SignalCodecs
// (DifferentialTests/MP3Tests.swift: ffmpeg references and the ISO conformance streams, when
// that checkout's resources are present).

import AudioCodecAPI
import CodecCore
import Foundation
import XCTest
@testable import AudioMP3

final class MP3FormatDecoderTests: XCTestCase {
    func open(_ bytes: [UInt8]) throws -> any AudioDecoder { try MP3FormatDecoder.open(ArrayByteSource(bytes)) }

    func testInfoAndGaplessLength() throws {
        for (name, bytes) in MP3Fixtures.all {
            XCTAssertTrue(MP3FormatDecoder.matches(prefix: Array(bytes.prefix(64))), name)
            let d = try open(bytes)
            let stream = try MP3Stream.parse(bytes)
            let info = d.info
            XCTAssertEqual(info.codec, "MP3")
            XCTAssertEqual(info.sampleRate, stream.sampleRate)
            XCTAssertEqual(info.channels, stream.channels)
            // Every fixture is a whole number of seconds: the LAME delay and padding are removed exactly.
            let delay = try XCTUnwrap(stream.info?.encoderDelay), padding = try XCTUnwrap(stream.info?.encoderPadding)
            XCTAssertEqual(info.totalFrames, Int64(stream.frames.count * stream.samplesPerFrame - delay - padding), name)
            XCTAssertEqual((info.totalFrames ?? 0) % Int64(stream.sampleRate), 0, name)
            let all = try decodeAll(d, chunk: 1000)
            XCTAssertEqual(Int64(all.frames), info.totalFrames, name)
            let kbps = Double(info.bitrate ?? 0) / 1000
            print("\(name): \(info.sampleRate) Hz × \(info.channels), \(all.frames) frames, \(fixed(kbps, 1)) kbit/s, delay \(stream.info?.encoderDelay ?? -1), padding \(stream.info?.encoderPadding ?? -1)")
        }
    }

    func testMatchesAudioToolbox() throws {
        let dir = try TempDir()
        for (name, bytes) in MP3Fixtures.all {
            let url = dir.file(name + ".mp3")
            try write(bytes, to: url)
            let ours = try decodeAll(try MP3FormatDecoder.open(try FileByteSource(url)))
            let oracle = try XCTUnwrap(AudioToolboxOracle.decode(url), name)
            let lag = bestLag(ours.samples, oracle.samples, range: -1200...1200)
            let c = compare(ours.samples, oracle.samples, lag: lag)
            print("\(name) vs AudioToolbox: ours \(ours.frames) frames, AudioToolbox \(oracle.frames); \(c)")
            let stream = try MP3Stream.parse(bytes)
            if stream.frames[0].header.lsf {
                // AudioToolbox ignores the LAME tag in MPEG-2/2.5: it skips only the decoder's
                // 529 samples and presents every frame.
                let delay = try XCTUnwrap(stream.info?.encoderDelay)
                XCTAssertEqual(lag, delay, "\(name): misaligned with AudioToolbox")
                XCTAssertEqual(oracle.frames, stream.frames.count * stream.samplesPerFrame, name)
            } else {
                XCTAssertEqual(lag, 0, "\(name): misaligned with AudioToolbox")
                XCTAssertEqual(ours.frames, oracle.frames, name)
            }
            XCTAssertGreaterThan(c.snr, 60, name)
            XCTAssertLessThan(c.maxAbs, 2e-3, name)
        }
    }

    /// seek(toFrame:) then read returns exactly what a decode from the start has there.
    func testSeekIsSampleAccurateAndExact() throws {
        for (name, bytes) in MP3Fixtures.all {
            let full = try decodeAll(try open(bytes))
            let d = try open(bytes)
            var rng = SeededRandom(state: 2024)
            var positions = [0, 1, full.frames - 1, full.frames, 575, 576, 577, 1151, 1152, 1153]
            for _ in 0..<40 { positions.append(rng.below(full.frames)) }
            for at in positions {
                try d.seek(toFrame: Int64(at))
                let got = try readFrames(d, 2500)
                let hi = min(full.frames, at + 2500)
                for c in 0..<full.channels {
                    XCTAssertEqual(got[c], Array(full.samples[c][min(at, full.frames)..<hi]), "\(name): seek to \(at), channel \(c)")
                }
            }
            // Backwards and forwards through one decoder, and reading across the end.
            try d.seek(toFrame: Int64(full.frames - 100))
            XCTAssertEqual(try readFrames(d, 1000)[0].count, 100)
            XCTAssertTrue(try d.read(maxFrames: 10).allSatisfy(\.isEmpty))
            try d.seek(toFrame: -5)
            XCTAssertEqual(try readFrames(d, 64)[0], Array(full.samples[0][0..<64]))
        }
    }

    func testTagsAroundTheStream() throws {
        let plain = MP3Fixtures.stereo44100CBR128
        let reference = try decodeAll(try open(plain))
        let id3v2: [UInt8] = [0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 0, 20] + Array(repeating: 0xFF, count: 20)
        let id3v1: [UInt8] = Array("TAG".utf8) + Array(repeating: 0xFF, count: 125)
        let ape: [UInt8] = Array("APETAGEX".utf8) + [0xD0, 0x07, 0, 0, 32, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x00] + Array(repeating: 0, count: 8)
        let lyrics = Array("LYRICSBEGIN".utf8) + [UInt8](repeating: 0xFF, count: 40)
        let size = String(lyrics.count)
        let lyrics2 = lyrics + Array((String(repeating: "0", count: 6 - size.count) + size).utf8) + Array("LYRICS200".utf8)
        let lyrics1 = lyrics + Array("LYRICSEND".utf8)
        let appendedID3: [UInt8] = [0x49, 0x44, 0x33, 4, 0, 0x10, 0, 0, 0, 8] + [UInt8](repeating: 0xFF, count: 8) + [0x33, 0x44, 0x49, 4, 0, 0x10, 0, 0, 0, 8]
        for (name, file) in [
            ("ID3v2 + ID3v1", id3v2 + plain + id3v1),
            ("APE + ID3v1", id3v2 + plain + ape + id3v1),
            ("Lyrics3v2 + ID3v1", plain + lyrics2 + id3v1),
            ("Lyrics3v1", plain + lyrics1),
            ("appended ID3v2", plain + appendedID3),
            ("APE + Lyrics3v2 + ID3v1", plain + ape + lyrics2 + id3v1),
        ] {
            XCTAssertTrue(MP3FormatDecoder.matches(prefix: Array(file.prefix(64))), name)
            let d = try open(file)
            XCTAssertEqual(d.info.totalFrames, Int64(reference.frames), name)
            XCTAssertEqual(try decodeAll(d).samples, reference.samples, name)
        }
    }

    func testRefusals() throws {
        // Not MP3; ADTS behind an ID3 tag belongs to AACFormatDecoder.
        XCTAssertFalse(MP3FormatDecoder.matches(prefix: Array("RIFF....WAVEfmt ".utf8)))
        XCTAssertFalse(MP3FormatDecoder.matches(prefix: [0xFF, 0xF1, 0x50, 0x80]))           // ADTS
        XCTAssertFalse(MP3FormatDecoder.matches(prefix: [0xFF, 0xFD, 0x90, 0x00]))           // Layer II
        func unsupported(_ bytes: [UInt8]) -> Bool {
            do { _ = try open(bytes); return false } catch { return isUnsupported(error) }
        }
        XCTAssertTrue(unsupported(Array("RIFF....WAVEfmt ".utf8) + [UInt8](repeating: 0, count: 500)))
        XCTAssertTrue(unsupported([]))
        let adts: [UInt8] = (0..<50).flatMap { _ in [0xFF, 0xF1, 0x50, 0x80, 0x02, 0x1F, 0xFC] + [UInt8](repeating: 0x21, count: 9) }
        let id3: [UInt8] = [0x49, 0x44, 0x33, 4, 0, 0, 0, 0, 0, 10] + [UInt8](repeating: 0, count: 10)
        XCTAssertTrue(MP3FormatDecoder.matches(prefix: Array((id3 + adts).prefix(64))))
        XCTAssertTrue(unsupported(id3 + adts))
        // Free format and Layer II streams are left to Apple's decoder.
        if let free = try? SignalResources.bytes("MP3Conformance/he_free.bit") { XCTAssertTrue(unsupported(free)) }
        var layer2 = MP3Fixtures.stereo44100CBR128
        for f in try MP3Stream.parse(layer2).frames { layer2[f.offset + 1] = layer2[f.offset + 1] & 0xF9 | 0x04 }
        layer2[1] = layer2[1] & 0xF9 | 0x04   // the Info frame
        XCTAssertTrue(unsupported(layer2))
    }

    /// lame-encoded known signals (when lame is installed): the trimmed output lines up with
    /// the source sample for sample, at the source's exact length.
    func testLameGaplessAgainstTheSource() throws {
        guard let lame = Tools.lame else { throw XCTSkip("lame is not installed") }
        let dir = try TempDir()
        for (rate, channels, args) in [(44_100, 2, ["-b", "192"]), (48_000, 2, ["-V", "2"]), (22_050, 1, ["-b", "48"]), (32_000, 2, ["-V", "6"])] {
            let frames = rate * 3 + 123
            let signal = Signal.make(frames: frames, channels: channels, sampleRate: rate, seed: UInt32(rate))
            // 16-bit source (lame reads integer WAV).
            let pcm = (0..<frames).flatMap { i in (0..<channels).flatMap { c in le16(UInt16(bitPattern: Int16((signal[c][i] * 32767).rounded()))) } }
            let src = dir.file("src-\(rate).wav"), out = dir.file("lame-\(rate).mp3")
            try write(riff(fmt: le16(1) + le16(UInt16(channels)) + le32(UInt32(rate)) + le32(UInt32(rate * channels * 2)) + le16(UInt16(channels * 2)) + le16(16),
                           data: pcm), to: src)
            XCTAssertEqual(try Tools.run(lame, ["--quiet"] + args + [src.path, out.path]), 0)
            let d = try MP3FormatDecoder.open(try FileByteSource(out))
            let ours = try decodeAll(d)
            let tagged = try MP3Stream.parse(try bytes(out)).info?.encoderDelay != nil
            let lag = bestLag(ours.samples, signal, range: -1500...1500)
            let c = compare(ours.samples, signal, lag: lag)
            if tagged {
                XCTAssertEqual(ours.frames, frames, "lame \(args) at \(rate)")
                XCTAssertEqual(lag, 0, "lame \(args) at \(rate): misaligned")
            } else {
                // No LAME tag (LAME leaves it out when the frame is too small to hold it): only
                // the decoder delay is removed, the encoder's delay stays.
                XCTAssertEqual(lag, -576, "lame \(args) at \(rate): misaligned")
            }
            XCTAssertGreaterThan(c.snr, 14)
            let oracle = try XCTUnwrap(AudioToolboxOracle.decode(out))
            let appleLag = bestLag(ours.samples, oracle.samples, range: -1200...1200)
            let vsApple = compare(ours.samples, oracle.samples, lag: appleLag)
            print("lame \(args.joined(separator: " ")) \(rate) Hz × \(channels)\(tagged ? "" : " (no LAME tag)"): \(ours.frames) frames (source \(frames), AudioToolbox \(oracle.frames)); vs source \(c); vs AudioToolbox \(vsApple)")
            XCTAssertEqual(appleLag, 0)
            XCTAssertEqual(oracle.frames, ours.frames)
            XCTAssertGreaterThan(vsApple.snr, 60)
        }
    }
}

/// Ported from SignalCodecs DifferentialTests/MP3Tests.swift (MP3ReferenceTests, MP3StreamTests).
final class MP3ReferenceTests: XCTestCase {
    /// `monoGain`: what a mono frame is scaled by in a stereo layout (ffmpeg's −3 dB upmix).
    static func decode(_ bytes: [UInt8], channels: Int? = nil, monoGain: Float = 1) throws -> (samples: [Float], stream: MP3Stream, stats: MP3Decoder.Statistics) {
        let stream = try MP3Stream.parse(bytes)
        var dec = MP3Decoder(for: stream)
        var out: [Float] = []
        let layout = channels ?? stream.channels
        for f in stream.frames {
            let gain: Float = f.header.channels == 1 && layout == 2 ? monoGain : 1
            let pcm = try dec.decode(f, channels: layout)
            for i in 0 ..< pcm[0].count { for c in pcm.indices { out.append(pcm[c][i] * gain) } }
        }
        return (out, stream, dec.statistics)
    }

    @discardableResult
    func compare(_ path: String, tolerance: Float = 1e-4, channels: Int? = nil, monoGain: Float = 1) throws -> MP3Decoder.Statistics {
        let (ours, stream, stats) = try Self.decode(try SignalResources.bytes(path), channels: channels, monoGain: monoGain)
        let ref = try SignalResources.reference(path)
        XCTAssertEqual(ours.count, ref.count, "\(path): \(ours.count) samples, ffmpeg \(ref.count)")
        var worst: Float = 0, worstAt = 0, signal: Double = 0, noise: Double = 0
        for i in 0 ..< min(ours.count, ref.count) {
            let d = abs(ours[i] - ref[i])
            if d > worst { worst = d; worstAt = i }
            signal += Double(ref[i] * ref[i])
            noise += Double(d * d)
        }
        let snr = noise == 0 ? 999 : 10 * log10(signal / noise)
        print("\(path): \(stream.frames.count) frames, max |Δ| \(worst) at \(worstAt), SNR \(fixed(snr, 1)) dB")
        XCTAssertLessThan(worst, tolerance, "\(path): max |Δ| \(worst) at sample \(worstAt)")
        return stats
    }

    static func fixtures() throws -> [String] { try SignalResources.files("MP3") { $0.hasSuffix(".mp3") }.map { "MP3/" + $0 } }
    static func conformance() throws -> [String] {
        try SignalResources.files("MP3Conformance") { $0.hasSuffix(".bit") && $0 != "he_free.bit" }.map { "MP3Conformance/" + $0 }
    }

    func testMatchesFFmpeg() throws {
        for path in try Self.fixtures() { try compare(path) }
    }

    func testConformanceMatchesFFmpeg() throws {
        for path in try Self.conformance() {
            if path.hasSuffix("he_mode.bit") {
                try compare(path, channels: 2, monoGain: 0.70710678)
            } else {
                try compare(path)
            }
        }
    }

    /// The fixtures between them use every coding tool.
    func testFixturesCoverTheCodingTools() throws {
        var t = MP3Decoder.Statistics()
        for p in try Self.fixtures() + Self.conformance() {
            let s = try Self.decode(try SignalResources.bytes(p), channels: 2).stats
            t.shortBlocks += s.shortBlocks; t.mixedBlocks += s.mixedBlocks; t.startStopBlocks += s.startStopBlocks
            t.midSideGranules += s.midSideGranules; t.intensityGranules += s.intensityGranules
            t.scfsiGranules += s.scfsiGranules; t.count1TableB += s.count1TableB; t.crcFrames += s.crcFrames
            t.tablesUsed |= s.tablesUsed
        }
        XCTAssert(t.shortBlocks > 0 && t.mixedBlocks > 0 && t.startStopBlocks > 0)
        XCTAssert(t.midSideGranules > 0 && t.intensityGranules > 0 && t.scfsiGranules > 0 && t.count1TableB > 0 && t.crcFrames > 0)
        // Every table_select except 4 and 14 (not used by the standard).
        XCTAssertEqual(t.tablesUsed | (1 << 4) | (1 << 14), UInt32.max, "tables used: \(String(t.tablesUsed, radix: 2))")
    }

    func testEncoderInfoAndDuration() throws {
        let s = try MP3Stream.parse(MP3Fixtures.stereo44100CBR128)
        XCTAssert(s.info?.encoderDelay == 576 && s.info?.isCBR == true)
        XCTAssertEqual(s.info?.frameCount, s.frames.count)
        // 2 s of audio: 78 frames × 1152 − 576 − padding = 88200 samples.
        XCTAssertLessThan(abs(s.durationSeconds - 2.0), 0.001, "\(s.durationSeconds)")
    }

    func testTagsAndJunkAroundFrames() throws {
        let sample = MP3Fixtures.stereo44100CBR128
        let plain = try MP3Stream.parse(sample)
        let id3v2: [UInt8] = [0x49, 0x44, 0x33, 3, 0, 0, 0, 0, 0, 20] + Array(repeating: 0xFF, count: 20)  // 0xFF inside the tag
        let id3v1: [UInt8] = Array("TAG".utf8) + Array(repeating: 0x20, count: 125)
        let ape: [UInt8] = Array("APETAGEX".utf8) + [0xD0, 0x07, 0, 0, 32, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x00] + Array(repeating: 0, count: 8)
        let tagged = try MP3Stream.parse(id3v2 + sample + ape + id3v1)
        XCTAssert(tagged.frames.count == plain.frames.count && tagged.info == plain.info)
        // Junk (including false syncs) between frames is skipped; the frames around it decode.
        let f = plain.frames
        let cut = f[10].offset
        let junk: [UInt8] = [0xFF, 0xFB, 0x00, 0x12, 0xFF, 0xE0, 0x33, 0x00, 0x01]
        let spliced = Array(sample[..<cut]) + junk + Array(sample[cut...])
        XCTAssertEqual(try MP3Stream.parse(spliced).frames.count, plain.frames.count)
        XCTAssertThrowsError(try MP3Stream.parse(Array("RIFF....WAVEfmt ".utf8) + Array(repeating: 0, count: 100)))
    }

    /// Every truncation of the first frames and a deterministic set of bit flips decode to
    /// finite, frame-sized output or fail with a ParseFailure.
    func testHostileInputs() throws {
        var inputs: [(String, [UInt8])] = [("stereo_32000_vbr_q2", MP3Fixtures.stereo32000VBR), ("mono_8000_cbr8", MP3Fixtures.mono8000CBR8)]
        if SignalResources.root != nil {
            for p in ["MP3/stereo_44100_vbr_q7.mp3", "MP3Conformance/he_mode.bit", "MP3Conformance/si_block.bit"] { inputs.append((p, try SignalResources.bytes(p))) }
        }
        for (_, bytes) in inputs {
            let stream = try MP3Stream.parse(bytes)
            func check(_ dec: inout MP3Decoder, _ frame: MP3Frame) {
                if let pcm = try? dec.decode(frame) {
                    XCTAssert(pcm.count == frame.header.channels && pcm.allSatisfy { $0.count == frame.header.samplesPerFrame && $0.allSatisfy(\.isFinite) })
                }
            }
            var dec = MP3Decoder(for: stream)
            for f in stream.frames.prefix(8) {
                let b = f.bytes.copyBytes()
                for n in 4 ..< b.count {
                    guard let h = MP3Header.parse(b[0], b[1], b[2], b[3]) else { continue }
                    check(&dec, MP3Frame(header: h, bytes: ByteSlice(Array(b.prefix(n))), offset: 0))
                }
            }
            var seed: UInt32 = 777
            for i in 0 ..< 3000 {
                let f = stream.frames[i % stream.frames.count]
                var b = f.bytes.copyBytes()
                for _ in 0 ..< 1 + i % 4 {
                    seed = seed &* 1_664_525 &+ 1_013_904_223
                    let bit = 32 + Int(seed >> 8) % ((b.count - 4) * 8)   // keep the header
                    b[bit / 8] ^= UInt8(0x80) >> UInt8(bit % 8)
                }
                check(&dec, MP3Frame(header: f.header, bytes: ByteSlice(b), offset: 0))
            }
            // And whole-stream parsing of a damaged file never traps.
            var damaged = bytes
            for i in stride(from: 100, to: damaged.count, by: 97) { damaged[i] ^= 0x5A }
            if let s = try? MP3Stream.parse(damaged) {
                var d = MP3Decoder(for: s)
                for f in s.frames where f.header.lsf == d.lsf { _ = try? d.decode(f) }
            }
        }
    }
}
