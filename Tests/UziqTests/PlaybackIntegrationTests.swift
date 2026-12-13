import AVFoundation
import XCTest
@testable import Uziq
@testable import UziqAudioService

/// Plays generated tones through the real PlaybackEngine and AVAudioEngine,
/// at volume 0, with the audio worker's code running in-process. Checks the
/// behaviour that depends on decoded PCM reaching the player nodes on time:
/// progress, track changes across formats, seeking, pausing and crossfades.
///
/// These play in real time (about 25 s in total) and need an audio output
/// device, so they run only when UZIQ_PLAYBACK_TESTS=1. The engine updates
/// its position once a second, so position checks allow for that.
@MainActor
final class PlaybackIntegrationTests: XCTestCase {
    private var directory: URL!
    private var savedCrossfade: Any?

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["UZIQ_PLAYBACK_TESTS"] == "1", "set UZIQ_PLAYBACK_TESTS=1")
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("PlaybackIntegrationTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        savedCrossfade = UserDefaults.standard.object(forKey: "crossfade-duration")
    }

    override func tearDown() async throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
        if let savedCrossfade {
            UserDefaults.standard.set(savedCrossfade, forKey: "crossfade-duration")
        } else {
            UserDefaults.standard.removeObject(forKey: "crossfade-duration")
        }
    }

    private func makeEngine() -> PlaybackEngine {
        let engine = PlaybackEngine()
        engine.audioWorker = AudioWorker(localService: AudioService())
        engine.volume = 0
        engine.crossfadeDuration = 0
        return engine
    }

    private func tone(_ name: String, seconds: Double, sampleRate: Double, channels: Int, format: String = "WAVE", codec: String = "LEI16") throws -> Track {
        let wav = directory.appendingPathComponent("\(name)-source.wav")
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        do {
            let file = try AVAudioFile(forWriting: wav, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
            let frames = AVAudioFrameCount(seconds * sampleRate)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
            buffer.frameLength = frames
            for channel in 0..<channels {
                let data = try XCTUnwrap(buffer.floatChannelData)[channel]
                for index in 0..<Int(frames) { data[index] = Float(0.3 * sin(2 * .pi * 330 * Double(index) / sampleRate)) }
            }
            try file.write(from: buffer)
        }
        var url = wav
        if format != "WAVE" {
            url = directory.appendingPathComponent("\(name).\(format == "flac" ? "flac" : "m4a")")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
            process.arguments = ["-f", format, "-d", codec, wav.path, url.path]
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
        }
        return Track(
            id: name, url: url, fileName: name, title: name, artist: "Test", albumArtist: "Test",
            album: "Test", genre: "", year: "", trackNumber: nil, discNumber: nil, duration: seconds,
            codec: url.pathExtension.uppercased(), bitrate: nil, sampleRate: sampleRate,
            artworkData: nil, lyrics: nil, musicBrainzRecordingID: nil, musicBrainzReleaseID: nil,
            acoustID: nil, addedAt: .now, modifiedAt: .now, isFavorite: false, playCount: 0
        )
    }

    /// Waits until `condition` holds, checking every 50 ms.
    private func waitUntil(_ timeout: TimeInterval, _ description: String, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("timed out waiting for: \(description)")
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func testPlaysThroughTracksOfDifferentFormatsAndSeeks() async throws {
        let first = try tone("a", seconds: 2.5, sampleRate: 44_100, channels: 2)
        let second = try tone("b", seconds: 4, sampleRate: 96_000, channels: 1, format: "flac", codec: "flac")
        let third = try tone("c", seconds: 2, sampleRate: 48_000, channels: 2, format: "m4af", codec: "aac")
        let engine = makeEngine()

        let started = Date()
        engine.play(first, in: [first, second, third])
        XCTAssertEqual(engine.currentTrack?.id, "a")
        XCTAssertTrue(engine.isPlaying)
        XCTAssertEqual(engine.duration, 2.5, accuracy: 0.01)

        try await Task.sleep(for: .seconds(1.5))
        XCTAssertEqual(engine.currentTime, 1, accuracy: 0.6, "progress follows real time")

        // The first track ends on its own; the 96 kHz mono FLAC follows.
        try await waitUntil(3, "second track") { engine.currentTrack?.id == "b" }
        XCTAssertEqual(Date().timeIntervalSince(started), 2.5, accuracy: 0.6, "advanced when the first track ended")
        XCTAssertTrue(engine.isPlaying)
        XCTAssertEqual(engine.duration, 4, accuracy: 0.01)

        engine.seek(to: 2)
        XCTAssertEqual(engine.currentTime, 2, accuracy: 0.01)
        try await Task.sleep(for: .milliseconds(1_200))
        XCTAssertEqual(engine.currentTime, 2.7, accuracy: 0.55, "playing on from the seek position")

        engine.pause()
        let pausedAt = engine.currentTime
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertFalse(engine.isPlaying)
        XCTAssertEqual(engine.currentTrack?.id, "b", "paused, so the track did not end")
        XCTAssertEqual(engine.currentTime, pausedAt, accuracy: 0.05)

        engine.toggle()
        XCTAssertTrue(engine.isPlaying)
        try await waitUntil(2, "third track") { engine.currentTrack?.id == "c" }

        // The last track ends and playback stops.
        try await waitUntil(3.5, "end of queue") { !engine.isPlaying }
    }

    func testNextAndPreviousSwitchTracks() async throws {
        let tracks = try (0..<3).map { try tone("t\($0)", seconds: 5, sampleRate: 44_100, channels: 2) }
        let engine = makeEngine()
        engine.play(tracks[0], in: tracks)
        try await Task.sleep(for: .milliseconds(300))
        engine.next()
        XCTAssertEqual(engine.currentTrack?.id, "t1")
        try await Task.sleep(for: .milliseconds(1_300))
        XCTAssertTrue(engine.isPlaying)
        XCTAssertEqual(engine.currentTime, 0.8, accuracy: 0.55)
        engine.previous()
        XCTAssertEqual(engine.currentTrack?.id, "t0")
        engine.next()
        engine.next()
        XCTAssertEqual(engine.currentTrack?.id, "t2")
        engine.stop()
        XCTAssertFalse(engine.isPlaying)
    }

    func testCrossfadesIntoTheNextTrack() async throws {
        let first = try tone("x", seconds: 4, sampleRate: 44_100, channels: 2)
        let second = try tone("y", seconds: 3, sampleRate: 48_000, channels: 2, format: "flac", codec: "flac")
        let engine = makeEngine()
        engine.crossfadeDuration = 1.5

        let started = Date()
        engine.play(first, in: [first, second])
        // The next track starts when 1.5 s of the first are left.
        try await waitUntil(4, "crossfade start") { engine.currentTrack?.id == "y" }
        XCTAssertEqual(Date().timeIntervalSince(started), 2.5, accuracy: 0.6)
        XCTAssertTrue(engine.isPlaying)
        try await Task.sleep(for: .milliseconds(1_200))
        XCTAssertEqual(engine.currentTime, 0.7, accuracy: 0.55, "the new track plays from its start during the fade")
        // After the fade the old track has stopped; the new one plays to its end.
        try await waitUntil(3.5, "end of queue") { !engine.isPlaying }
    }
}
