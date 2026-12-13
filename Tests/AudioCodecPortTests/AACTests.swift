// AudioAAC: AACFormatDecoder against AudioToolbox on afconvert-encoded M4A/M4B/MP4/ADTS
// (gapless length and alignment, sample values), seeking, refusals; and the decoder tests
// ported from SignalCodecs (DifferentialTests/AACTests.swift against ffmpeg, when that
// checkout's resources are present; AudioAACTests/TransformTests.swift).

import AudioCodecAPI
import CodecCore
import ContainerMP4
import Foundation
import XCTest
@testable import AudioAAC

final class AACFormatDecoderTests: XCTestCase {
    /// (name, sample rate, channels, afconvert file type, extension, extra arguments)
    static let encodings: [(String, Int, Int, String, String, [String])] = [
        ("m4a 44.1k stereo 128k", 44_100, 2, "m4af", "m4a", ["-b", "128000"]),
        ("m4a 48k stereo 256k", 48_000, 2, "m4af", "m4a", ["-b", "256000"]),
        ("m4a 22.05k mono 48k", 22_050, 1, "m4af", "m4a", ["-b", "48000"]),
        ("m4a 24k stereo 32k", 24_000, 2, "m4af", "m4a", ["-b", "32000"]),
        ("m4b 44.1k stereo 64k", 44_100, 2, "m4bf", "m4b", ["-b", "64000"]),
        ("mp4 32k stereo 96k", 32_000, 2, "mp4f", "mp4", ["-b", "96000"]),
        ("adts 44.1k stereo 128k", 44_100, 2, "adts", "aac", ["-b", "128000"]),
        ("adts 16k mono 24k", 16_000, 1, "adts", "aac", ["-b", "24000"]),
    ]

    /// Encodes a known signal; returns the file and the signal.
    func encode(_ e: (String, Int, Int, String, String, [String]), in dir: TempDir, frames: Int? = nil) throws -> (URL, [[Float]]) {
        let (name, rate, channels, type, ext, extra) = e
        let signal = Signal.make(frames: frames ?? rate * 3 + 321, channels: channels, sampleRate: rate, seed: UInt32(rate + channels))
        let src = dir.file("src-\(rate)-\(channels).wav")
        try write(floatWAV(signal, sampleRate: rate), to: src)
        let url = try Tools.convert(src, in: dir.url, name: name.replacingOccurrences(of: " ", with: "_") + "." + ext, format: type, data: "aac@\(rate)", extra: extra)
        return (url, signal)
    }

    func testMatchesAudioToolboxAndTheSource() throws {
        let dir = try TempDir()
        for e in Self.encodings {
            let (url, signal) = try encode(e, in: dir)
            let name = e.0
            let file = try bytes(url)
            XCTAssertTrue(AACFormatDecoder.matches(prefix: Array(file.prefix(64))), name)
            let start = Date()
            let d = try AACFormatDecoder.open(try FileByteSource(url))
            let ours = try decodeAll(d)
            let elapsed = Date().timeIntervalSince(start)
            XCTAssertEqual(d.info.codec, "AAC")
            XCTAssertEqual(d.info.sampleRate, e.1, name)
            XCTAssertEqual(d.info.channels, e.2, name)
            XCTAssertEqual(d.info.totalFrames, Int64(ours.frames), name)
            let oracle = try XCTUnwrap(AudioToolboxOracle.decode(url), name)
            let lag = bestLag(ours.samples, oracle.samples, range: -2200...2200)
            let c = compare(ours.samples, oracle.samples, lag: lag)
            let sourceLag = bestLag(ours.samples, signal, range: -2200...2200)
            let vsSource = compare(ours.samples, signal, lag: sourceLag)
            print("\(name): \(ours.frames) frames (source \(signal[0].count), AudioToolbox \(oracle.frames)), \((d.info.bitrate ?? 0) / 1000) kbit/s, \(fixed(Double(ours.frames) / Double(e.1) / elapsed, 0))× real time; vs AudioToolbox \(c); vs source \(vsSource)")
            XCTAssertEqual(lag, 0, "\(name): misaligned with AudioToolbox")
            XCTAssertEqual(ours.frames, oracle.frames, name)
            XCTAssertGreaterThan(c.snr, try noiseBands(url) > 0 ? 30 : 50, name)
            if e.3 != "adts" {
                // iTunSMPB: exactly the source, aligned.
                XCTAssertEqual(ours.frames, signal[0].count, name)
                XCTAssertEqual(sourceLag, 0, name)
            }
        }
    }

    /// seek then read returns what a decode from the start has there: exactly, unless the
    /// stream uses noise substitution (whose generator runs through the stream).
    func testSeekIsSampleAccurate() throws {
        let dir = try TempDir()
        var files: [(String, URL)] = []
        for e in [Self.encodings[0], Self.encodings[2], Self.encodings[3], Self.encodings[6]] { files.append((e.0, try encode(e, in: dir).0)) }
        // ffmpeg's encoder uses noise substitution (SignalCodecs' resources, when present).
        if let root = SignalResources.root {
            for name in ["mono_22050_48k.m4a", "stereo_44100_128k.aac"] { files.append((name, root.appendingPathComponent("AAC/" + name))) }
        }
        for (name, url) in files {
            let full = try decodeAll(try AACFormatDecoder.open(try FileByteSource(url)))
            let d = try AACFormatDecoder.open(try FileByteSource(url))
            let pns = try noiseBands(url)
            var rng = SeededRandom(state: 31)
            var positions = [0, 1, 1023, 1024, 1025, 2047, 2048, full.frames - 1, full.frames]
            for _ in 0..<30 { positions.append(rng.below(full.frames)) }
            var worst: Float = 0, worstEnergy = 0.0
            for at in positions {
                try d.seek(toFrame: Int64(at))
                let got = try readFrames(d, 3000)
                let lo = min(at, full.frames), hi = min(full.frames, at + 3000)
                var e1 = 1e-12, e2 = 1e-12
                for c in 0..<full.channels {
                    XCTAssertEqual(got[c].count, hi - lo, "\(name): seek to \(at)")
                    for (a, b) in zip(got[c], full.samples[c][lo..<hi]) {
                        worst = max(worst, abs(a - b))
                        e1 += Double(a * a); e2 += Double(b * b)
                    }
                }
                if hi - lo >= 1024 { worstEnergy = max(worstEnergy, abs(10 * log10(e1 / e2))) }
            }
            print("\(name): \(pns) noise-substituted bands; worst seek difference max \(worst), energy \(fixed(worstEnergy, 2)) dB")
            if pns == 0 {
                XCTAssertEqual(worst, 0, name)
            } else {
                // Other noise in the noise bands, of the same energy.
                XCTAssertLessThan(worstEnergy, 0.5, name)
            }
        }
    }

    func noiseBands(_ url: URL) throws -> Int {
        let b = try bytes(url)
        var config: AACConfig
        var units: [ByteSlice]
        if b.count >= 8, Array(b[4..<8]) == Array("ftyp".utf8) {
            let track = try XCTUnwrap(try MP4Demuxer.parse(b).audioTracks.first)
            guard case .aac(_, _, let cfg) = track.sampleEntries[0] else { return 0 }
            config = try AACConfig.parse(cfg.audioSpecificConfig)
            units = track.samples.map { ByteSlice(Array(b[$0.offset ..< $0.offset + $0.size])) }
        } else {
            let frames = try ADTS.frames(b)
            config = frames[0].config
            units = frames.map(\.payload)
        }
        var dec = AACDecoder(config: config)
        for u in units { _ = try? dec.decode(u) }
        return dec.statistics.noiseBands
    }

    func testHEAACIsRefusedUnlessTheCoreIsWanted() throws {
        let dir = try TempDir()
        for (type, ext) in [("m4af", "m4a"), ("adts", "aac")] {
            let src = dir.file("src.wav")
            try write(floatWAV(Signal.make(frames: 44_100 * 2, channels: 2, sampleRate: 44_100), sampleRate: 44_100), to: src)
            let url = try Tools.convert(src, in: dir.url, name: "he.\(ext)", format: type, data: "aach", extra: ["-b", "48000"])
            XCTAssertThrowsError(try AACFormatDecoder.open(try FileByteSource(url))) { XCTAssertTrue(isUnsupported($0), "\(type): \($0)") }
            let core = try AACFormatDecoder.open(try FileByteSource(url), allowHECore: true)
            XCTAssertEqual(core.info.sampleRate, 22_050)
            let out = try decodeAll(core)
            let peak = out.samples.flatMap { $0 }.map(abs).max() ?? 0
            XCTAssert(peak > 0.1 && peak <= 1.5, "\(type): peak \(peak)")
            print("HE-AAC \(type): refused by default; core \(core.info.sampleRate) Hz, \(out.frames) frames, peak \(peak)")
        }
    }

    func testOtherCodecsAreUnsupported() throws {
        let dir = try TempDir()
        let src = dir.file("src.wav")
        try write(floatWAV(Signal.make(frames: 20_000, channels: 2, sampleRate: 44_100), sampleRate: 44_100), to: src)
        for (type, data) in [("m4af", "alac"), ("m4af", "flac"), ("mp4f", "LEI16"), ("caff", "aac ")] {
            guard let url = try? Tools.convert(src, in: dir.url, name: "other-\(data.trimmingCharacters(in: .whitespaces)).m4a", format: type, data: data) else { continue }
            XCTAssertThrowsError(try AACFormatDecoder.open(try FileByteSource(url))) { XCTAssertTrue(isUnsupported($0), "\(type)/\(data): \($0)") }
        }
        // A fragmented MP4 is left to Apple's decoder.
        let moof = MP4StructureTests.box("ftyp", Array("isom".utf8) + be32(0)) + MP4StructureTests.box("moov", []) + MP4StructureTests.box("moof", [])
        XCTAssertThrowsError(try AACFormatDecoder.open(ArrayByteSource(moof))) { XCTAssertTrue(isUnsupported($0)) }
        XCTAssertThrowsError(try AACFormatDecoder.open(ArrayByteSource([])))
        XCTAssertThrowsError(try AACFormatDecoder.open(ArrayByteSource(Array("not audio at all".utf8))))
    }

    func testADTSBehindID3() throws {
        let dir = try TempDir()
        let (url, _) = try encode(Self.encodings[7], in: dir, frames: 16_000)
        let plain = try bytes(url)
        let id3: [UInt8] = [0x49, 0x44, 0x33, 4, 0, 0, 0, 0, 0, 10] + [UInt8](repeating: 0xFF, count: 10)
        let reference = try decodeAll(try AACFormatDecoder.open(ArrayByteSource(plain)))
        XCTAssertEqual(try decodeAll(try AACFormatDecoder.open(ArrayByteSource(id3 + plain))).samples, reference.samples)
    }

    func testMP4ReadsOnlyTheLeadingBoxes() throws {
        let dir = try TempDir()
        let (url, _) = try encode(Self.encodings[0], in: dir, frames: 44_100 * 60)
        let source = CountingByteSource(try FileByteSource(url))
        let d = try AACFormatDecoder.open(source)
        let opened = source.bytesRead
        _ = try d.read(maxFrames: 1024)
        print("m4a of \(source.length) bytes: \(opened) bytes read to open")
        XCTAssertLessThan(opened, source.length / 4)
    }

    /// ffmpeg-made M4A (edit lists, from SignalCodecs' resources) against AudioToolbox.
    func testEditListsMatchAudioToolbox() throws {
        let root = try SignalResources.require()
        for name in try SignalResources.files("AAC", { $0.hasSuffix(".m4a") && !$0.hasPrefix("he_") }) {
            let url = root.appendingPathComponent("AAC/" + name)
            let file = try MP4Demuxer.parse(try bytes(url))
            let d = try AACFormatDecoder.open(try FileByteSource(url))
            let ours = try decodeAll(d)
            let oracle = try XCTUnwrap(AudioToolboxOracle.decode(url))
            let lag = bestLag(ours.samples, oracle.samples, range: -2200...2200)
            let c = compare(ours.samples, oracle.samples, lag: lag)
            let edits = file.audioTracks.first?.editList.map { "(\($0.segmentDuration), \($0.mediaTime))" } ?? []
            print("\(name): edit list \(edits), iTunSMPB \(file.gapless.map { "\($0.priming)/\($0.padding)/\($0.totalSamples)" } ?? "none"); ours \(ours.frames) frames, AudioToolbox \(oracle.frames); \(c)")
            XCTAssertEqual(lag, 0, name)
            XCTAssertEqual(ours.frames, oracle.frames, name)
            // Noise substitution draws different noise in every decoder.
            XCTAssertGreaterThan(c.snr, try noiseBands(url) > 0 ? 30 : 50, name)
        }
    }
}

/// Ported from SignalCodecs DifferentialTests/AACTests.swift.
final class AACReferenceTests: XCTestCase {
    /// Decodes a fixture to interleaved float samples.
    static func decode(_ name: String) throws -> (samples: [Float], channels: Int, stats: AACDecoder.Statistics) {
        let bytes = try SignalResources.bytes("AAC/" + name)
        if name.hasSuffix(".aac") {
            let frames = try ADTS.frames(bytes)
            var dec = AACDecoder(config: frames[0].config)
            var out: [Float] = []
            for f in frames {
                XCTAssertEqual(f.rawDataBlocks, 1)
                let pcm = try dec.decode(f.payload)
                for i in 0..<1024 { for c in pcm.indices { out.append(pcm[c][i]) } }
            }
            return (out, frames[0].config.channels, dec.statistics)
        }
        let file = try MP4Demuxer.parse(bytes)
        let track = file.audioTracks[0]
        guard case .aac(_, _, let cfg) = track.sampleEntries[0] else { throw ParseFailure(offset: 0, rule: "test", reason: .invalid("not AAC")) }
        let config = try AACConfig.parse(cfg.audioSpecificConfig)
        var dec = AACDecoder(config: config)
        var out: [Float] = []
        for s in track.samples {
            let pcm = try dec.decode(ByteSlice(Array(bytes[s.offset ..< s.offset + s.size])))
            for i in 0..<1024 { for c in pcm.indices { out.append(pcm[c][i]) } }
        }
        return (out, config.channels, dec.statistics)
    }

    static func compared() throws -> [String] {
        try SignalResources.files("AAC") { ($0.hasSuffix(".aac") || $0.hasSuffix(".m4a")) && !$0.hasPrefix("he_") }
    }

    func testMatchesFFmpeg() throws {
        for name in try Self.compared() {
            let (ours, channels, stats) = try Self.decode(name)
            let ref = try SignalResources.reference("AAC/" + name)
            if name.hasSuffix(".aac") {
                XCTAssertEqual(ours.count, ref.count, "\(name): \(ours.count) samples, ffmpeg \(ref.count)")
            } else {
                // ffmpeg trims the last MP4 sample to its stts duration; we return whole frames.
                XCTAssert(ours.count >= ref.count && ours.count - ref.count < 1024 * channels, "\(name): \(ours.count) samples, ffmpeg \(ref.count)")
            }
            var worst: Float = 0, worstAt = 0, signal: Double = 0, noise: Double = 0
            for i in 0..<min(ours.count, ref.count) {
                let d = abs(ours[i] - ref[i])
                if d > worst { worst = d; worstAt = i }
                signal += Double(ref[i] * ref[i])
                noise += Double(d * d)
            }
            let snr = noise == 0 ? 999 : 10 * log10(signal / noise)
            print("AAC/\(name): max |Δ| \(worst) at \(worstAt), SNR \(fixed(snr, 1)) dB, \(stats.noiseBands) noise bands")
            XCTAssertLessThan(worst, 1e-4, "\(name): max |Δ| \(worst) at sample \(worstAt)")
        }
    }

    /// The fixtures between them cover every coding tool the decoder implements.
    func testFixturesCoverTheCodingTools() throws {
        var total = AACDecoder.Statistics()
        for name in try Self.compared() {
            let s = try Self.decode(name).stats
            total.shortWindowFrames += s.shortWindowFrames; total.transitionFrames += s.transitionFrames
            total.midSideBands += s.midSideBands; total.intensityBands += s.intensityBands; total.noiseBands += s.noiseBands
            total.tnsFilters += s.tnsFilters; total.pulses += s.pulses; total.escapes += s.escapes; total.kbdWindows += s.kbdWindows
        }
        XCTAssert(total.shortWindowFrames > 0 && total.transitionFrames > 0)
        XCTAssert(total.midSideBands > 0 && total.intensityBands > 0 && total.noiseBands > 0)
        XCTAssert(total.tnsFilters > 0 && total.pulses > 0)
        XCTAssert(total.escapes > 0 && total.kbdWindows > 0)
    }

    /// HE-AAC (explicit SBR): the AAC-LC core decodes at half the output rate.
    func testHEAACDecodesTheCore() throws {
        let bytes = try SignalResources.bytes("AAC/he_stereo_44100_apple_48k.m4a")
        let track = try MP4Demuxer.parse(bytes).audioTracks[0]
        guard case .aac(_, _, let cfg) = track.sampleEntries[0] else { return XCTFail("not AAC") }
        let config = try AACConfig.parse(cfg.audioSpecificConfig)
        XCTAssert(config.sbrSignalled && config.sampleRate == 22050 && config.channels == 2, "\(config)")
        var dec = AACDecoder(config: config)
        var peak: Float = 0
        for s in track.samples {
            for ch in try dec.decode(ByteSlice(Array(bytes[s.offset ..< s.offset + s.size]))) { peak = max(peak, ch.map(abs).max() ?? 0) }
        }
        XCTAssert(peak > 0.1 && peak <= 1.5)
        XCTAssertGreaterThan(dec.statistics.sbrElements, 0)
    }

    func testADTSAcceptsID3CRCAndATruncatedTail() throws {
        let plain = try SignalResources.bytes("AAC/stereo_44100_exact.aac")
        let frames = try ADTS.frames(plain)
        let id3: [UInt8] = [0x49, 0x44, 0x33, 4, 0, 0, 0, 0, 0, 10] + Array(repeating: 0, count: 10)
        XCTAssertEqual(try ADTS.frames(id3 + plain).count, frames.count)
        XCTAssertEqual(try ADTS.frames(Array(plain.dropLast(5))).count, frames.count - 1)
        XCTAssertEqual(try ADTS.frames(plain + [0x12, 0x34, 0x56, 0x78, 0x9A, 0xBC, 0xDE, 0xF0]).count, frames.count)
        var crc: [UInt8] = []
        var c = 0
        while c + 7 <= plain.count {
            let len = Int(plain[c + 3] & 3) << 11 | Int(plain[c + 4]) << 3 | Int(plain[c + 5]) >> 5
            var h = Array(plain[c ..< c + 7])
            h[1] &= 0xFE
            let n = len + 2
            h[3] = h[3] & 0xFC | UInt8(n >> 11); h[4] = UInt8((n >> 3) & 0xFF); h[5] = h[5] & 0x1F | UInt8((n & 7) << 5)
            crc += h + [0xAB, 0xCD] + plain[c + 7 ..< c + len]
            c += len
        }
        let withCRC = try ADTS.frames(crc)
        XCTAssertEqual(withCRC.count, frames.count)
        XCTAssert(zip(withCRC, frames).allSatisfy { $0.payload == $1.payload })
        XCTAssertThrowsError(try ADTS.frames([0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07]))
        var main = plain
        main[2] = main[2] & 0x3F
        XCTAssertThrowsError(try ADTS.frames(main))
    }

    func testAudioSpecificConfigs() throws {
        XCTAssertEqual(try AACConfig.parse(ByteSlice([0x12, 0x10])), AACConfig(objectType: 2, samplingIndex: 4, channelConfiguration: 2))
        XCTAssertEqual(try AACConfig.parse(ByteSlice([0x17, 0x80, 0x56, 0x22, 0x08])).sampleRate, 44100)    // index 15 + 44100
        XCTAssertThrowsError(try AACConfig.parse(ByteSlice([0x0A, 0x10])))            // AAC main
        XCTAssertThrowsError(try AACConfig.parse(ByteSlice([0x12, 0x14])))            // 960-sample frames
        XCTAssertThrowsError(try AACConfig.parse(ByteSlice([0x12, 0x00])))            // channel config 0 (PCE)
        XCTAssertThrowsError(try AACConfig.parse(ByteSlice([0x12])))                  // truncated
    }

    func testWrongChannelCountIsAnError() throws {
        let frames = try ADTS.frames(try SignalResources.bytes("AAC/mono_8000_16k.aac"))
        var stereo = AACDecoder(config: AACConfig(objectType: 2, samplingIndex: frames[0].config.samplingIndex, channelConfiguration: 2))
        XCTAssertThrowsError(try stereo.decode(frames[0].payload))
    }

    /// Every truncation and a deterministic set of bit flips either decode or fail with a
    /// ParseFailure; outputs stay finite and frame-sized.
    func testHostileInputs() throws {
        for name in ["stereo_44100_128k.aac", "stereo_44100_32k.aac", "mono_8000_16k.aac", "mono_44100_pulses.aac"] {
            let frames = try ADTS.frames(try SignalResources.bytes("AAC/" + name))
            let config = frames[0].config
            func check(_ dec: inout AACDecoder, _ bytes: [UInt8]) {
                if let pcm = try? dec.decode(ByteSlice(bytes)) {
                    XCTAssert(pcm.count == config.channels && pcm.allSatisfy { $0.count == 1024 && $0.allSatisfy(\.isFinite) })
                }
            }
            var dec = AACDecoder(config: config)
            for f in frames.prefix(12) {
                let b = f.payload.copyBytes()
                for n in 0 ..< b.count { check(&dec, Array(b.prefix(n))) }
            }
            var seed: UInt32 = 12345
            for i in 0 ..< 3000 {
                var b = frames[i % frames.count].payload.copyBytes()
                for _ in 0 ..< 1 + i % 4 {
                    seed = seed &* 1_664_525 &+ 1_013_904_223
                    let bit = Int(seed >> 8) % (b.count * 8)
                    b[bit / 8] ^= UInt8(0x80) >> UInt8(bit % 8)
                }
                check(&dec, b)
            }
        }
    }
}

/// Ported from SignalCodecs AudioAACTests/TransformTests.swift.
final class AACTransformTests: XCTestCase {
    func pseudoRandom(_ n: Int, seed: UInt32) -> [Float] {
        var s = seed
        return (0..<n).map { _ in
            s = s &* 1_664_525 &+ 1_013_904_223
            return Float(Int32(bitPattern: s)) / Float(Int32.max)
        }
    }

    func testDCT4MatchesDirectFormula() {
        for m in [8, 16, 128, 1024] {
            let x = pseudoRandom(m, seed: UInt32(m))
            let fast = DCT4(size: m).transform(x)
            var worst: Double = 0
            for n in 0..<m {
                var acc = 0.0
                for k in 0..<m { acc += Double(x[k]) * LibM.cos(Double.pi / Double(m) * (Double(n) + 0.5) * (Double(k) + 0.5)) }
                worst = max(worst, abs(acc - Double(fast[n])))
            }
            XCTAssertLessThan(worst, 1e-3 * Double(m).squareRoot(), "size \(m): max error \(worst)")
        }
    }

    func testIMDCTMatchesDirectFormula() {
        for m in [128, 1024] {
            let x = pseudoRandom(m, seed: 7)
            let fast = IMDCT(coefficients: m).transform(x)
            let n2 = 2 * m
            let n0 = (Double(n2) / 2 + 1) / 2
            var worst: Double = 0
            for n in 0..<n2 {
                var acc = 0.0
                for k in 0..<m { acc += Double(x[k]) * LibM.cos(2 * Double.pi / Double(n2) * (Double(n) + n0) * (Double(k) + 0.5)) }
                acc *= 2 / Double(n2)
                worst = max(worst, abs(acc - Double(fast[n])))
            }
            XCTAssertLessThan(worst, 1e-5, "size \(m): max error \(worst)")
        }
    }

    func testWindowsArePowerComplementary() {
        for w in [AACWindows.sineLong, AACWindows.kbdLong, AACWindows.sineShort, AACWindows.kbdShort] {
            let h = w.count / 2
            for n in 0..<h { XCTAssertLessThan(abs(w[n] * w[n] + w[n + h] * w[n + h] - 1), 1e-5) }
        }
    }
}
