import AudioCodecAPI
import AVFoundation
import XCTest
@testable import Uziq
@testable import UziqAudioService
import UziqAudioProtocol

/// Runs the audio worker's code in-process and checks that decoded audio
/// reaches the app intact, compared with AVAudioFile.
final class AudioWorkerTests: XCTestCase {
    private var directory: URL!
    private let worker = AudioWorker(localService: AudioService())

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("AudioWorkerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Writes a stereo test tone (different frequency per channel) as 16-bit WAV.
    private func makeWAV(seconds: Double = 2, sampleRate: Double = 44_100, name: String = "tone.wav") throws -> URL {
        let url = directory.appendingPathComponent(name)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = AVAudioFrameCount(seconds * sampleRate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
        buffer.frameLength = frames
        let channels = try XCTUnwrap(buffer.floatChannelData)
        for index in 0..<Int(frames) {
            let time = Double(index) / sampleRate
            channels[0][index] = Float(0.5 * sin(2 * .pi * 440 * time))
            channels[1][index] = Float(0.25 * sin(2 * .pi * 660 * time))
        }
        try file.write(from: buffer)
        return url
    }

    private func encode(_ wav: URL, format: String, codec: String, name: String) throws -> URL {
        let output = directory.appendingPathComponent(name)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        process.arguments = ["-f", format, "-d", codec, wav.path, output.path]
        try process.run()
        process.waitUntilExit()
        try XCTSkipUnless(process.terminationStatus == 0, "afconvert cannot write \(codec)")
        return output
    }

    private func referenceSamples(_ url: URL) throws -> [[Float]] {
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let channels = try XCTUnwrap(buffer.floatChannelData)
        return (0..<Int(buffer.format.channelCount)).map { Array(UnsafeBufferPointer(start: channels[$0], count: Int(buffer.frameLength))) }
    }

    private func decodeAll(_ source: DecodedAudioSource, chunk: Int = 10_000) async throws -> [[Float]] {
        var output = [[Float]](repeating: [], count: Int(source.format.channelCount))
        var frame: AVAudioFramePosition = 0
        while true {
            let (buffer, ended) = try await source.read(from: frame, maxFrames: chunk)
            if let buffer, let data = buffer.floatChannelData {
                for channel in output.indices {
                    output[channel].append(contentsOf: UnsafeBufferPointer(start: data[channel], count: Int(buffer.frameLength)))
                }
                frame += AVAudioFramePosition(buffer.frameLength)
            }
            if ended || buffer == nil { break }
        }
        return output
    }

    func testDecodesWAVIdenticallyToAVAudioFile() async throws {
        let url = try makeWAV()
        let source = try await DecodedAudioSource.open(url, worker: worker)
        XCTAssertEqual(source.format.sampleRate, 44_100)
        XCTAssertEqual(source.format.channelCount, 2)
        XCTAssertEqual(source.length, 88_200)
        XCTAssertEqual(source.description.decoder, "uziq", "WAV uses Uziq's own decoder")
        let decoded = try await decodeAll(source)
        XCTAssertEqual(decoded, try referenceSamples(url))
    }

    func testDecodesFLACAndAACLikeAVAudioFile() async throws {
        let wav = try makeWAV(seconds: 1.5, sampleRate: 48_000)
        let flac = try encode(wav, format: "flac", codec: "flac", name: "tone.flac")
        let flacSource = try await DecodedAudioSource.open(flac, worker: worker)
        XCTAssertEqual(flacSource.description.codec, "FLAC")
        XCTAssertEqual(flacSource.description.decoder, "uziq", "FLAC uses Uziq's own decoder")
        XCTAssertEqual(flacSource.description.bitsPerSample, 16)
        let flacDecoded = try await decodeAll(flacSource)
        XCTAssertEqual(flacDecoded, try referenceSamples(flac))

        let m4a = try encode(wav, format: "m4af", codec: "aac", name: "tone.m4a")
        let aacSource = try await DecodedAudioSource.open(m4a, worker: worker)
        XCTAssertEqual(aacSource.description.codec, "AAC")
        XCTAssertEqual(aacSource.description.decoder, "uziq", "AAC-LC uses Uziq's own decoder")
        let aacDecoded = try await decodeAll(aacSource)
        let reference = try referenceSamples(m4a)
        XCTAssertEqual(aacDecoded.map(\.count), reference.map(\.count))
        XCTAssertEqual(aacSource.length, AVAudioFramePosition(reference[0].count))
    }

    func testSeekingReturnsTheSameSamplesAsSequentialDecoding() async throws {
        let url = try makeWAV()
        let source = try await DecodedAudioSource.open(url, worker: worker)
        let reference = try referenceSamples(url)
        for start in [AVAudioFramePosition(0), 12_345, 60_000, 88_000] {
            let (buffer, _) = try await source.read(from: start, maxFrames: 150)
            let decoded = try XCTUnwrap(buffer)
            let data = try XCTUnwrap(decoded.floatChannelData)
            let expected = Array(reference[1][Int(start)..<min(reference[1].count, Int(start) + 150)])
            XCTAssertEqual(Array(UnsafeBufferPointer(start: data[1], count: Int(decoded.frameLength))), expected, "seek to \(start)")
        }
        let (past, ended) = try await source.read(from: 100_000, maxFrames: 100)
        XCTAssertNil(past)
        XCTAssertTrue(ended)
    }

    func testReportsEndOfStreamOnTheFinalChunk() async throws {
        let url = try makeWAV(seconds: 0.5)
        let source = try await DecodedAudioSource.open(url, worker: worker)
        let (first, firstEnded) = try await source.read(from: 0, maxFrames: 20_000)
        XCTAssertEqual(first?.frameLength, 20_000)
        XCTAssertFalse(firstEnded)
        let (last, lastEnded) = try await source.read(from: 20_000, maxFrames: 20_000)
        XCTAssertEqual(last?.frameLength, 2_050)
        XCTAssertTrue(lastEnded)
    }

    func testRejectsFilesThatAreNotAudio() async throws {
        let url = directory.appendingPathComponent("fake.flac")
        try Data((0..<4_096).map { UInt8(truncatingIfNeeded: $0 &* 7919) }).write(to: url)
        do {
            _ = try await DecodedAudioSource.open(url, worker: worker)
            XCTFail("opened garbage as audio")
        } catch {}
        let empty = directory.appendingPathComponent("empty.mp3")
        try Data().write(to: empty)
        do {
            _ = try await DecodedAudioSource.open(empty, worker: worker)
            XCTFail("opened an empty file as audio")
        } catch {}
    }

    func testWaveformHasRequestedBucketsWithinRange() async throws {
        let url = try makeWAV()
        let levels = await worker.waveform(for: url, buckets: 50)
        XCTAssertEqual(levels.count, 50)
        XCTAssertTrue(levels.allSatisfy { $0 > 0.2 && $0 <= 1 })
        let scaled = WaveformSampler.scaled(levels)
        XCTAssertEqual(scaled.max() ?? 0, 1, accuracy: 0.0001)
    }

    func testWaveformOfALongTrackFollowsItsLoudness() throws {
        // Two minutes whose loudness rises and falls, in both channels.
        let url = directory.appendingPathComponent("long.wav")
        let sampleRate = 44_100.0
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let frames = AVAudioFrameCount(120 * sampleRate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
        buffer.frameLength = frames
        let data = try XCTUnwrap(buffer.floatChannelData)
        for index in 0..<Int(frames) {
            let time = Double(index) / sampleRate
            let envelope = 0.05 + 0.9 * abs(sin(.pi * time / 60))
            data[0][index] = Float(envelope * sin(2 * .pi * 220 * time))
            data[1][index] = Float(envelope * 0.5 * sin(2 * .pi * 330 * time))
        }
        try file.write(from: buffer)

        let decoder = try DecoderSelection.open(FileByteSource(handle: FileHandle(forReadingFrom: url)), fileExtension: "wav").0
        let started = Date()
        let levels = try AudioService.levels(decoder: decoder, buckets: 120)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
        XCTAssertEqual(levels.count, 120)
        // Each bucket is one second: the level follows the envelope of both
        // channels mixed (RMS of a sine is amplitude / √2).
        for bucket in [0, 15, 30, 45, 59, 75, 90, 119] {
            let time = Double(bucket) + 0.5
            let envelope = 0.05 + 0.9 * abs(sin(.pi * time / 60))
            let expected = envelope * ((1 + 0.25) / 4).squareRoot()
            XCTAssertEqual(Double(levels[bucket]), expected, accuracy: 0.03, "bucket \(bucket)")
        }
    }

    func testMetadataReportsStreamDetails() async throws {
        let url = try makeWAV()
        let metadata = try await worker.metadata(for: url)
        let stream = try XCTUnwrap(metadata.stream)
        XCTAssertEqual(stream.sampleRate, 44_100)
        XCTAssertEqual(stream.channels, 2)
        XCTAssertEqual(stream.totalFrames, 88_200)
    }

    func testRejectsMalformedReplyFromWorker() async throws {
        let url = try makeWAV(seconds: 0.2)
        let lying = AudioWorker(localService: LyingAudioService(wrapping: AudioService()))
        let source = try await DecodedAudioSource.open(url, worker: lying)
        do {
            _ = try await source.read(from: 0, maxFrames: 1_000)
            XCTFail("accepted PCM data shorter than the frame count")
        } catch {}
    }

    func testReopensWhenTheWorkerForgetsTheSession() async throws {
        let url = try makeWAV(seconds: 0.5)
        let service = AudioService()
        let source = try await DecodedAudioSource.open(url, worker: AudioWorker(localService: service))
        // Simulate a worker restart: every session is gone.
        service.closeAllSessions()
        let (buffer, _) = try await source.read(from: 1_000, maxFrames: 500)
        XCTAssertEqual(buffer?.frameLength, 500)
    }
}

/// Claims more frames than it sends.
private final class LyingAudioService: NSObject, AudioServiceProtocol {
    let inner: AudioService
    init(wrapping inner: AudioService) { self.inner = inner }

    func open(_ file: FileHandle, fileExtension: String, reply: @escaping (Int, Data?, String?) -> Void) {
        inner.open(file, fileExtension: fileExtension, reply: reply)
    }

    func read(session: Int, fromFrame: Int64, maxFrames: Int, reply: @escaping (Data?, Int, Bool, String?) -> Void) {
        inner.read(session: session, fromFrame: fromFrame, maxFrames: maxFrames) { pcm, frames, ended, error in
            reply(pcm?.prefix((pcm?.count ?? 0) / 2), frames, ended, error)
        }
    }

    func close(session: Int) { inner.close(session: session) }

    func metadata(_ file: FileHandle, fileExtension: String, reply: @escaping (Data?, String?) -> Void) {
        inner.metadata(file, fileExtension: fileExtension, reply: reply)
    }

    func waveform(_ file: FileHandle, fileExtension: String, buckets: Int, reply: @escaping (Data?) -> Void) {
        inner.waveform(file, fileExtension: fileExtension, buckets: buckets, reply: reply)
    }
}
