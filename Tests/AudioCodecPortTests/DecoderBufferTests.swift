import AudioCodecAPI
import Foundation
import XCTest
@testable import AudioAAC
@testable import AudioMP3

/// Playback reads half a second at a time, which rarely ends on a frame
/// boundary. The decoders must drop what has been read rather than keep the
/// whole decoded track in memory.
final class DecoderBufferTests: XCTestCase {
    private func assertBufferStaysSmall(_ decoder: any AudioDecoder, chunk: Int, file: StaticString = #filePath, line: UInt = #line) throws {
        var reads = 0
        var largest = 0
        while true {
            let output = try decoder.read(maxFrames: chunk)
            guard let first = output.first, !first.isEmpty else { break }
            reads += 1
            if let mp3 = decoder as? MP3StreamDecoder { largest = max(largest, mp3.bufferedFrameCount) }
            if let aac = decoder as? AACStreamDecoder { largest = max(largest, aac.bufferedFrameCount) }
        }
        XCTAssertGreaterThan(reads, 3, "the test needs several reads", file: file, line: line)
        // At most one frame's worth of samples may be left over between reads.
        XCTAssertLessThan(largest, 4_096, "decoded samples pile up between reads", file: file, line: line)
    }

    func testMP3DecoderDropsSamplesAlreadyRead() throws {
        for fixture in MP3Fixtures.all {
            let decoder = try MP3FormatDecoder.open(ArrayByteSource(fixture.bytes))
            try assertBufferStaysSmall(decoder, chunk: max(1_000, decoder.info.sampleRate / 10) + 7)
        }
    }

    func testAACDecoderDropsSamplesAlreadyRead() throws {
        let dir = try TempDir()
        let rate = 44_100
        let source = dir.file("source.wav")
        try write(floatWAV(Signal.make(frames: rate * 8, channels: 2, sampleRate: rate), sampleRate: rate), to: source)
        let url = try Tools.convert(source, in: dir.url, name: "long.m4a", format: "m4af", data: "aac@44100")
        let decoder = try AACFormatDecoder.open(ArrayByteSource(bytes(url)))
        try assertBufferStaysSmall(decoder, chunk: rate / 2)
    }
}
