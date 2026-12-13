import AudioCodecAPI
import AudioFLAC
import Foundation
import XCTest

final class FLACConformanceTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = try makeTemporaryDirectory()
    }

    override func tearDownWithError() throws {
        if ProcessInfo.processInfo.environment["UZIQ_FLAC_KEEP_FIXTURES"] != nil { print("fixtures kept in \(directory.path)"); return }
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: Format detection

    func testMatchesPrefix() {
        XCTAssertTrue(FLACFormatDecoder.matches(prefix: Array("fLaC".utf8) + [0, 0, 0, 34]))
        XCTAssertFalse(FLACFormatDecoder.matches(prefix: Array("fLa".utf8)))
        XCTAssertFalse(FLACFormatDecoder.matches(prefix: Array("RIFF....WAVE".utf8)))
        XCTAssertFalse(FLACFormatDecoder.matches(prefix: []))
        // A short ID3v2 tag followed by fLaC.
        let id3: [UInt8] = Array("ID3".utf8) + [4, 0, 0, 0, 0, 0, 5] + [0, 0, 0, 0, 0]
        XCTAssertTrue(FLACFormatDecoder.matches(prefix: id3 + Array("fLaC".utf8)))
        XCTAssertFalse(FLACFormatDecoder.matches(prefix: id3 + Array("RIFF".utf8)))
        // A long ID3v2 tag hides the marker from the prefix but not from the source.
        var encoder = TestFLACEncoder(.init(id3Prefix: true))
        let file = encoder.encode(synthesize(.sine, frames: 1_000, channels: 1, bits: 16, sampleRate: 44_100, seed: 1)).bytes
        XCTAssertFalse(FLACFormatDecoder.matches(prefix: Array(file.prefix(64))))
        XCTAssertTrue(FLACFormatDecoder.matches(source: ArrayByteSource(file)))
        XCTAssertFalse(FLACFormatDecoder.matches(source: ArrayByteSource(Array("ID3".utf8) + [4, 0, 0, 0x7F, 0x7F, 0x7F, 0x7F])))
    }

    func testStreamInfo() throws {
        var encoder = TestFLACEncoder(.init(sampleRate: 48_000, bits: 24, blockSizes: [1_152]))
        let pcm = synthesize(.sine, frames: 48_000 * 2, channels: 2, bits: 24, sampleRate: 48_000, seed: 2)
        let bytes = encoder.encode(pcm).bytes
        let decoder = try FLACFormatDecoder.open(ArrayByteSource(bytes))
        XCTAssertEqual(decoder.info.codec, "FLAC")
        XCTAssertEqual(decoder.info.sampleRate, 48_000)
        XCTAssertEqual(decoder.info.channels, 2)
        XCTAssertEqual(decoder.info.bitsPerSample, 24)
        XCTAssertEqual(decoder.info.totalFrames, 96_000)
        let bitrate = try XCTUnwrap(decoder.info.bitrate)
        XCTAssertGreaterThan(bitrate, 0)
        XCTAssertLessThan(bitrate, 48_000 * 2 * 25 + 10_000)

        var unknown = TestFLACEncoder(.init(writeTotalSamples: false))
        let noTotal = try FLACFormatDecoder.open(ArrayByteSource(unknown.encode(pcm.map { $0.map { $0 >> 8 } }).bytes))
        XCTAssertNil(noTotal.info.totalFrames)
        XCTAssertNil(noTotal.info.bitrate)
        XCTAssertEqual(try decodeAll(noTotal).first?.count, 96_000)
    }

    // MARK: Test encoder: every feature, against the PCM it came from

    func testAllFeaturesAgainstGroundTruth() throws {
        struct Case { var bits: Int; var channels: Int; var rate: Int; var variable: Bool; var blocks: [Int] }
        var cases: [Case] = []
        for bits in [4, 5, 8, 11, 12, 16, 17, 20, 23, 24, 28, 31, 32] {
            for channels in [1, 2, 3, 6, 8] where bits % 3 == channels % 3 || channels <= 2 {
                cases.append(Case(bits: bits, channels: channels, rate: 44_100, variable: false, blocks: [4_096]))
            }
        }
        for rate in [8_000, 11_025, 12_345, 22_050, 32_000, 44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 352_800, 384_000] {
            cases.append(Case(bits: 16, channels: 2, rate: rate, variable: false, blocks: [1_152]))
        }
        cases.append(Case(bits: 16, channels: 2, rate: 44_100, variable: true, blocks: [4_096, 1_000, 192, 17, 65_535, 300, 2]))
        cases.append(Case(bits: 24, channels: 2, rate: 96_000, variable: true, blocks: [576, 4_608, 33, 8_192]))
        cases.append(Case(bits: 16, channels: 1, rate: 44_100, variable: false, blocks: [16]))
        cases.append(Case(bits: 16, channels: 2, rate: 44_100, variable: false, blocks: [65_535]))
        cases.append(Case(bits: 32, channels: 2, rate: 192_000, variable: true, blocks: [4_096, 333]))

        for (index, c) in cases.enumerated() {
            for (si, signal) in Signal.allCases.enumerated() {
                let seed = UInt64(index * 100 + si)
                let frames = c.variable ? 90_000 : 20_000 + index * 37
                let pcm = synthesize(signal, frames: frames, channels: c.channels, bits: c.bits, sampleRate: c.rate, seed: seed)
                var encoder = TestFLACEncoder(.init(
                    sampleRate: c.rate, bits: c.bits, blockSizes: c.blocks, variableBlockSize: c.variable,
                    seekPointInterval: index % 2 == 0 ? 10_000 : nil, extraMetadata: index % 3 == 0,
                    id3Prefix: index % 5 == 0, seed: seed))
                let encoded = encoder.encode(pcm)
                let decoder = try FLACFormatDecoder.open(ArrayByteSource(encoded.bytes))
                XCTAssertEqual(decoder.info.totalFrames, Int64(frames))
                let decoded = try decodeAll(decoder, chunk: [1, 777, 4_096, 100_000][index % 4])
                if let mismatch = firstMismatch(decoded, expectedFloats(pcm, bits: c.bits)) {
                    XCTFail("case \(c) \(signal): mismatch at channel \(mismatch.channel) sample \(mismatch.index)")
                }
            }
        }
    }

    /// Streams from the test encoder that Apple's decoder also opens must decode identically.
    func testTestEncoderStreamsMatchAudioToolbox() throws {
        var compared = 0
        for (index, bits) in [8, 12, 16, 20, 24, 32].enumerated() {
            for variable in [false, true] {
                let pcm = synthesize(.mixed, frames: 50_000, channels: 2, bits: bits, sampleRate: 44_100, seed: UInt64(index))
                var encoder = TestFLACEncoder(.init(bits: bits, blockSizes: variable ? [4_096, 1_024, 2_000] : [4_096],
                                                    variableBlockSize: variable, seed: UInt64(index),
                                                    varyHeaderCodes: false))
                let url = directory.appendingPathComponent("enc-\(bits)-\(variable).flac")
                try Data(encoder.encode(pcm).bytes).write(to: url)
                guard let apple = try? AppleDecoder(url: url), let reference = try? apple.readAll() else { continue }
                let ours = try decodeFile(url).samples
                XCTAssertEqual(ours, expectedFloats(pcm, bits: bits), "bits \(bits) variable \(variable)")
                if reference.first?.isEmpty == false {
                    XCTAssertNil(firstMismatch(ours, reference), "AudioToolbox differs: bits \(bits) variable \(variable)")
                    compared += 1
                }
            }
        }
        print("AudioToolbox decoded \(compared) of 12 test-encoder streams")
        // AudioToolbox handles 12–24-bit streams (not 8 or 32), fixed and variable block sizes.
        XCTAssertGreaterThanOrEqual(compared, 4)
    }

    // MARK: System encoders against AudioToolbox

    private func compareWithAudioToolbox(_ flac: URL, expectedPCM: [[Int32]]?, bits: Int, label: String) throws {
        let ours = try decodeFile(flac)
        let apple: AppleDecoder
        do { apple = try AppleDecoder(url: flac) } catch {
            XCTFail("\(label): AudioToolbox cannot open \(flac.lastPathComponent): \(error)")
            throw error
        }
        let reference = try apple.readAll()
        XCTAssertEqual(ours.info.channels, apple.channels, label)
        XCTAssertEqual(Double(ours.info.sampleRate), apple.sampleRate, label)
        XCTAssertEqual(ours.info.totalFrames, apple.lengthFrames, label)
        XCTAssertEqual(ours.samples.first?.count, reference.first?.count, "\(label): frame count")
        if let mismatch = firstMismatch(ours.samples, reference) {
            XCTFail("\(label): differs from AudioToolbox at channel \(mismatch.channel) sample \(mismatch.index)")
        }
        if let expectedPCM, let mismatch = firstMismatch(ours.samples, expectedFloats(expectedPCM, bits: bits)) {
            XCTFail("\(label): differs from source PCM at channel \(mismatch.channel) sample \(mismatch.index)")
        }
    }

    func testAfconvertFixturesMatchAudioToolbox() throws {
        let configurations: [(bits: Int, channels: Int, rate: Int)] = [
            (16, 2, 44_100), (16, 1, 8_000), (16, 2, 22_050), (24, 2, 48_000), (24, 2, 96_000),
            (24, 1, 192_000), (16, 6, 48_000), (24, 8, 48_000), (16, 3, 32_000), (24, 2, 176_400), (16, 2, 11_025),
        ]
        for (index, config) in configurations.enumerated() {
            for signal in Signal.allCases {
                let frames = config.rate + index * 1_001
                let pcm = synthesize(signal, frames: frames, channels: config.channels, bits: config.bits,
                                     sampleRate: config.rate, seed: UInt64(index))
                let wav = directory.appendingPathComponent("a\(index)-\(signal).wav")
                let flac = directory.appendingPathComponent("a\(index)-\(signal).flac")
                try writeWAV(pcm, bits: config.bits, sampleRate: config.rate, to: wav)
                XCTAssertEqual(try runTool("/usr/bin/afconvert", ["-f", "flac", "-d", "flac", wav.path, flac.path]), 0)
                try compareWithAudioToolbox(flac, expectedPCM: pcm, bits: config.bits,
                                            label: "afconvert \(config) \(signal)")
            }
        }
    }

    func testFFmpegFixturesMatchAudioToolbox() throws {
        guard let ffmpeg = ffmpegPath else { throw XCTSkip("ffmpeg is not installed") }
        let variants: [[String]] = [
            ["-compression_level", "0"],
            ["-compression_level", "8"],
            ["-compression_level", "12", "-lpc_type", "cholesky", "-max_prediction_order", "32", "-exact_rice_parameters", "1"],
            ["-lpc_type", "levinson", "-min_prediction_order", "32", "-max_prediction_order", "32", "-lpc_coeff_precision", "15"],
            ["-lpc_type", "fixed", "-ch_mode", "left_side"],
            ["-ch_mode", "right_side", "-max_partition_order", "8", "-min_partition_order", "8"],
            ["-ch_mode", "mid_side", "-frame_size", "16384"],
            ["-ch_mode", "indep", "-frame_size", "192"],
            ["-lpc_type", "none"],
            ["-compression_level", "12", "-frame_size", "32768"],
        ]
        let formats: [(bits: Int, sampleFormat: String, rate: Int)] = [(16, "s16", 44_100), (24, "s32", 96_000)]
        for (fi, format) in formats.enumerated() {
            for signal in Signal.allCases {
                let pcm = synthesize(signal, frames: 70_000, channels: 2, bits: format.bits, sampleRate: format.rate, seed: UInt64(fi))
                let wav = directory.appendingPathComponent("f\(fi)-\(signal).wav")
                try writeWAV(pcm, bits: format.bits, sampleRate: format.rate, to: wav)
                for (vi, variant) in variants.enumerated() {
                    let flac = directory.appendingPathComponent("f\(fi)-\(signal)-\(vi).flac")
                    let arguments = ["-hide_banner", "-loglevel", "error", "-y", "-i", wav.path, "-c:a", "flac",
                                     "-sample_fmt", format.sampleFormat] + variant + [flac.path]
                    XCTAssertEqual(try runTool(ffmpeg, arguments), 0, "ffmpeg \(variant)")
                    try compareWithAudioToolbox(flac, expectedPCM: pcm, bits: format.bits,
                                                label: "ffmpeg \(format.bits)-bit \(signal) \(variant)")
                }
            }
        }
    }

    func testFlacCLIFixturesMatchAudioToolbox() throws {
        guard let flac = flacPath else { throw XCTSkip("flac is not installed") }
        let pcm = synthesize(.mixed, frames: 100_000, channels: 2, bits: 16, sampleRate: 44_100, seed: 9)
        let wav = directory.appendingPathComponent("cli.wav")
        try writeWAV(pcm, bits: 16, sampleRate: 44_100, to: wav)
        for (i, options) in [["-8", "-e"], ["-0"], ["--lax", "-l", "32", "-b", "65535"], ["--lax", "-r", "15", "-b", "192"]].enumerated() {
            let out = directory.appendingPathComponent("cli\(i).flac")
            XCTAssertEqual(try runTool(flac, ["-s", "-f"] + options + ["-o", out.path, wav.path]), 0)
            try compareWithAudioToolbox(out, expectedPCM: pcm, bits: 16, label: "flac \(options)")
        }
    }

    // MARK: Streaming and speed

    func testReadsAreBounded() throws {
        let pcm = synthesize(.noise, frames: 44_100 * 30, channels: 2, bits: 16, sampleRate: 44_100, seed: 3)
        var encoder = TestFLACEncoder(.init(allowLPC: false))
        let bytes = encoder.encode(pcm).bytes
        XCTAssertGreaterThan(bytes.count, 4 * 1_024 * 1_024)
        let source = CountingByteSource(bytes)
        let decoder = try FLACFormatDecoder.open(source)
        let decoded = try decodeAll(decoder, chunk: 10_000)
        XCTAssertEqual(decoded.first?.count, pcm[0].count)
        XCTAssertLessThanOrEqual(source.largestRead, 256 * 1_024)
        try decoder.seek(toFrame: 1_000_000)
        try decoder.seek(toFrame: 10)
        XCTAssertLessThanOrEqual(source.largestRead, 256 * 1_024)
    }

    func testDecodeSpeed() throws {
        let seconds = 120
        let pcm = synthesize(.mixed, frames: 44_100 * seconds, channels: 2, bits: 16, sampleRate: 44_100, seed: 4)
        let wav = directory.appendingPathComponent("speed.wav")
        let flac = directory.appendingPathComponent("speed.flac")
        try writeWAV(pcm, bits: 16, sampleRate: 44_100, to: wav)
        XCTAssertEqual(try runTool("/usr/bin/afconvert", ["-f", "flac", "-d", "flac", wav.path, flac.path]), 0)
        let bytes = try [UInt8](Data(contentsOf: flac))
        let start = Date()
        let decoder = try FLACFormatDecoder.open(ArrayByteSource(bytes))
        var frames = 0
        while true {
            let part = try decoder.read(maxFrames: 4_096)
            guard let first = part.first, !first.isEmpty else { break }
            frames += first.count
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(frames, pcm[0].count)
        let speed = Double(seconds) / elapsed
        print("FLAC 44.1 kHz 16-bit stereo: \(Int(speed))× realtime (\(elapsed) s for \(seconds) s)")
        XCTAssertGreaterThan(speed, 100)
    }
}
