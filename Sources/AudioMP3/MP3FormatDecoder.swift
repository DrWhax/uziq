// MP3 (MPEG-1/2/2.5 Layer III) for Uziq's audio worker: the whole file is read into memory
// (MP3 files are small; at most AudioCodecLimits.maximumInMemoryBytes), split into frames by
// MP3Stream (ID3v2 at the start; ID3v1, APEv2, Lyrics3 at the end; junk between frames) and
// decoded by MP3Decoder.
//
// Timeline (as SignalMediaDecoder's AudioTimeline in signal-safe): decoder output sample
// `skip` is presentation frame 0, where skip = LAME/Xing (or VBRI) encoder delay + the
// decoder's 529; the presentation ends `padding` samples before the last frame's end. Without
// an encoder tag only the decoder's 529 are skipped and the length is every frame's samples,
// as AudioToolbox does. (AudioToolbox ignores the LAME tag of MPEG-2/2.5 streams; this
// decoder applies it to every version, as LAME specifies and FFmpeg does.) A silent frame is
// decoded after the last one to flush the filterbank, so the presentation can reach the end
// of the last frame. Seeking restarts the decoder a few frames early (the bit reservoir and
// the IMDCT overlap) and drops the warm-up output, so a seek is sample-accurate and decodes
// exactly what a decode from the start produces at that frame.

public import AudioCodecAPI
import CodecCore

public enum MP3FormatDecoder: AudioFormatDecoder {
    /// An ID3v2 tag, or a Layer III frame header at the start.
    ///
    /// An ID3v2 tag may also precede an ADTS (AAC) stream; `open` then throws `.unsupported`
    /// and the file belongs to `AACFormatDecoder`.
    public static func matches(prefix: [UInt8]) -> Bool {
        if prefix.count >= 10, prefix[0] == 0x49, prefix[1] == 0x44, prefix[2] == 0x33,
           prefix[3] < 0xFF, prefix[4] < 0xFF, prefix[6] | prefix[7] | prefix[8] | prefix[9] < 0x80 {
            return true
        }
        guard prefix.count >= 4 else { return false }
        return MP3Header.parse(prefix[0], prefix[1], prefix[2], prefix[3]) != nil
    }

    public static func open(_ source: any ByteSource) throws(AudioCodecError) -> any AudioDecoder {
        let bytes = try readAll(source)
        let stream: MP3Stream
        do {
            stream = try MP3Stream.parse(bytes)
        } catch {
            if afterID3IsADTS(bytes) { throw .unsupported("ADTS (AAC) stream after an ID3v2 tag") }
            throw .unsupported("no MPEG Layer III frames (\(error))")
        }
        // A handful of accidental frame syncs in an ADTS stream must not pass for MP3.
        if afterID3IsADTS(bytes) && stream.frames.count < 4 { throw .unsupported("ADTS (AAC) stream after an ID3v2 tag") }
        return try MP3StreamDecoder(stream)
    }

    static func readAll(_ source: any ByteSource) throws(AudioCodecError) -> [UInt8] {
        let length = source.length
        guard length >= 0 else { throw .io("negative length") }
        guard length <= AudioCodecLimits.maximumInMemoryBytes else {
            throw .limit("MP3 file of \(length) bytes is larger than \(AudioCodecLimits.maximumInMemoryBytes)")
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(length)
        let chunk = 4 << 20
        while bytes.count < length {
            let part = try source.read(at: bytes.count, count: min(chunk, length - bytes.count))
            guard !part.isEmpty, part.count <= length - bytes.count else { break }   // the file shrank
            bytes += part
        }
        return bytes
    }

    /// The bytes after the leading ID3v2 tag(s) start with an ADTS header.
    static func afterID3IsADTS(_ b: [UInt8]) -> Bool {
        var p = 0
        var tags = 0
        while tags < 16, b.count - p >= 10, b[p] == 0x49, b[p + 1] == 0x44, b[p + 2] == 0x33 {
            let size = Int(b[p + 6] & 0x7F) << 21 | Int(b[p + 7] & 0x7F) << 14 | Int(b[p + 8] & 0x7F) << 7 | Int(b[p + 9] & 0x7F)
            p += 10 + size + (b[p + 5] & 0x10 != 0 ? 10 : 0)
            tags += 1
        }
        guard tags > 0, p + 2 <= b.count else { return false }
        return b[p] == 0xFF && b[p + 1] & 0xF6 == 0xF0
    }
}

/// One open MP3 stream: a timeline of Layer III frames with the presentation trim.
final class MP3StreamDecoder: AudioDecoder {
    let stream: MP3Stream
    let info: AudioStreamInfo
    let channels: Int
    let samplesPerFrame: Int
    let units: Int
    /// Decoder output samples before presentation frame 0.
    let skip: Int
    let totalFrames: Int
    /// Decoded after the last frame: all-zero side information, so it releases the IMDCT
    /// overlap and the synthesis history.
    let flushFrame: MP3Frame

    /// Most frames one `read` returns.
    static let maxReadFrames = 1 << 16

    private var decoder: MP3Decoder
    /// The next frame to decode.
    private var nextUnit = 0
    /// Presentation frame of the first sample in `buffer` after `bufferStart`.
    private var position = 0
    private var buffer: [[Float]]
    private var bufferStart = 0

    init(_ stream: MP3Stream) throws(AudioCodecError) {
        self.stream = stream
        let sampleRate = stream.sampleRate
        channels = stream.channels
        samplesPerFrame = stream.samplesPerFrame
        let units = stream.frames.count
        self.units = units
        guard units > 0 else { throw .unsupported("no audio frames after the encoder tag") }
        guard AudioCodecLimits.sampleRates.contains(sampleRate) else { throw .unsupported("sample rate \(sampleRate)") }
        guard (1...min(2, AudioCodecLimits.maximumChannels)).contains(channels), samplesPerFrame > 0 else {
            throw .unsupported("\(channels) channels")
        }
        let decoded = units * samplesPerFrame
        // The flush frame adds one frame of output.
        let available = decoded + samplesPerFrame
        if let delay = stream.info?.encoderDelay {
            // The padding only applies when the stream still ends where the tag says.
            let complete = stream.info?.frameCount.map { units >= $0 } ?? true
            let padding = complete ? (stream.info?.encoderPadding ?? 0) : 0
            skip = min(available, delay + MP3Decoder.decoderDelay)
            totalFrames = max(0, min(decoded - delay - padding, available - skip))
        } else {
            skip = MP3Decoder.decoderDelay
            totalFrames = decoded
        }
        let last = stream.frames[units - 1]
        let h = last.bytes.copyBytes()
        // protection_absent = 1, padding = 0; a header MP3Stream accepted parses again.
        let header = [h[0], h[1] | 1, h[2] & 0xFD, h[3]]
        if let fh = MP3Header.parse(header[0], header[1], header[2], header[3]) {
            flushFrame = MP3Frame(header: fh, bytes: ByteSlice(header + [UInt8](repeating: 0, count: fh.frameLength - 4)), offset: 0)
        } else {
            flushFrame = last
        }
        var audioBytes = 0
        for f in stream.frames { audioBytes += f.bytes.count }
        let seconds = Double(decoded) / Double(sampleRate)
        let bitrate = seconds > 0 ? Int((Double(audioBytes) * 8 / seconds).rounded()) : nil
        info = AudioStreamInfo(codec: "MP3", sampleRate: sampleRate, channels: channels, bitsPerSample: nil,
                               totalFrames: Int64(totalFrames), bitrate: bitrate)
        decoder = MP3Decoder(for: stream)
        buffer = Array(repeating: [], count: channels)
    }

    func read(maxFrames: Int) throws(AudioCodecError) -> [[Float]] {
        let want = min(max(0, maxFrames), Self.maxReadFrames, totalFrames - position)
        guard want > 0 else { return [] }
        while buffer[0].count - bufferStart < want && nextUnit <= units { decodeNext() }
        let n = min(want, buffer[0].count - bufferStart)
        guard n > 0 else { return [] }
        var out: [[Float]] = []
        out.reserveCapacity(channels)
        for c in 0..<channels { out.append(Array(buffer[c][bufferStart ..< bufferStart + n])) }
        bufferStart += n
        position += n
        if bufferStart == buffer[0].count {
            for c in 0..<channels { buffer[c].removeAll(keepingCapacity: true) }
            bufferStart = 0
        } else {
            // Drop what has been read: reads rarely end on a frame boundary,
            // and without this the buffer would keep the whole decoded track.
            for c in 0..<channels { buffer[c].removeFirst(bufferStart) }
            bufferStart = 0
        }
        return out
    }

    /// Decoded samples held between reads, for tests.
    var bufferedFrameCount: Int { buffer[0].count }

    func seek(toFrame frame: Int64) throws(AudioCodecError) {
        let target = Int(max(0, min(frame, Int64(totalFrames))))
        if target == position { return }
        // Forward within what is already decoded: drop it.
        if target > position && target - position <= buffer[0].count - bufferStart {
            bufferStart += target - position
            position = target
            return
        }
        position = target
        for c in 0..<channels { buffer[c].removeAll(keepingCapacity: true) }
        bufferStart = 0
        let unit = min(units, (target + skip) / samplesPerFrame)
        decoder = MP3Decoder(for: stream)
        nextUnit = unit - warmUp(before: unit)
    }

    /// Frames to decode before `unit` so that its output is exact: frames unit − 1 and
    /// unit − 2 must have all their main data (which starts up to 511 bytes back, in earlier
    /// frames) so that the overlap and the synthesis history `unit` starts from are right;
    /// one more frame for good measure.
    func warmUp(before unit: Int) -> Int {
        guard unit > 0 else { return 0 }
        var k = max(0, unit - 2)
        var bytes = 0
        while k > 0 && bytes < 512 {
            k -= 1
            let f = stream.frames[k]
            bytes += max(0, f.bytes.count - 4 - (f.header.hasCRC ? 2 : 0) - f.header.sideInfoLength)
        }
        return min(unit, unit - k + 1)
    }

    /// Decodes frame `nextUnit` (`units`: the flush frame) and keeps the part at or after `position` (a damaged frame
    /// decodes as silence, as players conceal it).
    private func decodeNext() {
        let u = nextUnit
        nextUnit += 1
        let pcm = (try? decoder.decode(u < units ? stream.frames[u] : flushFrame, channels: channels))
            ?? Array(repeating: [Float](repeating: 0, count: samplesPerFrame), count: channels)
        let first = u * samplesPerFrame - skip           // presentation index of pcm[_][0]
        let buffered = position + (buffer[0].count - bufferStart)   // the next index the buffer wants
        let lo = max(0, buffered - first)
        let hi = min(pcm[0].count, totalFrames - first)
        guard hi > lo else { return }
        // Clipped to [-1, 1] (the AudioDecoder contract; AudioToolbox clips the same way).
        for c in 0..<channels { buffer[c] += pcm[c][lo ..< hi].lazy.map { min(max($0, -1), 1) } }
    }
}
