// AAC for Uziq's audio worker: the first AAC track of an MP4 / M4A / M4B file, or a raw ADTS
// stream (.aac, optionally behind an ID3v2 tag).
//
// MP4: only the leading boxes (ftyp, moov) are read into memory; samples are read from the
// ByteSource as they are decoded, so long audiobooks do not need to fit in memory.
// Fragmented MP4 (moof) and every codec other than AAC-LC (ALAC, MP3-in-MP4, AAC Main/LTP/
// ER, 960-sample frames, program config elements, …) are refused with `.unsupported`, so the
// worker can fall back to Apple's decoder. HE-AAC (SBR, PS) is refused too unless
// `allowHECore` is set, in which case only its AAC-LC core is decoded (at half the rate, no
// SBR): Apple's decoder plays it at full bandwidth.
//
// Timeline (as SignalMediaDecoder's AudioTimeline in signal-safe): presentation frame 0 is
// decoder output sample `skip`. MP4: the first edit's media time and the edit's duration;
// without an edit list, iTunSMPB (priming and length, as Apple's encoders write it); without
// either, nothing is trimmed. ADTS: nothing is trimmed. Seeking restarts the decoder one
// frame early (the IMDCT overlap) and drops that frame's output: a seek is sample-accurate
// and exact, except in noise-substituted (PNS) bands, whose noise generator runs through the
// whole stream.

public import AudioCodecAPI
import CodecCore
import ContainerMP4

public enum AACFormatDecoder: AudioFormatDecoder {
    /// An MP4 file (`ftyp` box first) or an ADTS header at the start.
    ///
    /// ID3v2-tagged ADTS files start with "ID3", which `MP3FormatDecoder.matches` claims; its
    /// `open` refuses them with `.unsupported`, and this decoder's `open` accepts them.
    public static func matches(prefix: [UInt8]) -> Bool {
        if prefix.count >= 8, prefix[4] == 0x66, prefix[5] == 0x74, prefix[6] == 0x79, prefix[7] == 0x70 { return true }   // ftyp
        guard prefix.count >= 7, prefix[0] == 0xFF, prefix[1] & 0xF6 == 0xF0 else { return false }
        let sf = Int(prefix[2] >> 2) & 0xF, channels = Int(prefix[2] & 1) << 2 | Int(prefix[3] >> 6)
        let length = Int(prefix[3] & 3) << 11 | Int(prefix[4]) << 3 | Int(prefix[5]) >> 5
        return sf < 13 && channels > 0 && length >= 7
    }

    public static func open(_ source: any ByteSource) throws(AudioCodecError) -> any AudioDecoder {
        try open(source, allowHECore: false)
    }

    /// `allowHECore`: decode HE-AAC streams' AAC-LC core (at the core rate, without SBR)
    /// instead of refusing them.
    public static func open(_ source: any ByteSource, allowHECore: Bool) throws(AudioCodecError) -> any AudioDecoder {
        let head = try source.read(at: 0, count: 16)
        if head.count >= 8 && isTopLevelBox(Array(head[4 ..< 8])) {
            return try openMP4(source, allowHECore: allowHECore)
        }
        return try openADTS(source, allowHECore: allowHECore)
    }

    static func fourCC(_ b: [UInt8]) -> UInt32 { b.prefix(4).reduce(0) { $0 << 8 | UInt32($1) } }

    static func isTopLevelBox(_ type: [UInt8]) -> Bool {
        ["ftyp", "moov", "mdat", "free", "skip", "wide", "pnot"].contains { Array($0.utf8) == type }
    }

    // MARK: MP4

    /// Largest moov box read into memory.
    static let maximumMoovBytes = 128 << 20

    static func openMP4(_ source: any ByteSource, allowHECore: Bool) throws(AudioCodecError) -> any AudioDecoder {
        let length = source.length
        // Top-level boxes: only their headers are read, except ftyp and moov.
        var offset = 0
        var leading: [UInt8] = []
        var boxes = 0
        var haveMoov = false
        while offset < length {
            boxes += 1
            guard boxes <= 10_000 else { throw .limit("more than 10000 top-level boxes") }
            let h = try source.read(at: offset, count: 16)
            guard h.count >= 8 else { break }     // a few stray bytes at the end
            let size32 = Int(fourCC(Array(h[0 ..< 4])))
            let type = Array(h[4 ..< 8])
            var size = size32
            if size32 == 1 {
                guard h.count >= 16 else { throw .malformed("truncated box header") }
                let large = UInt64(fourCC(Array(h[8 ..< 12]))) << 32 | UInt64(fourCC(Array(h[12 ..< 16])))
                guard large <= UInt64(Int.max) else { throw .malformed("box size") }
                size = Int(large)
            } else if size32 == 0 {
                size = length - offset
            }
            guard size >= (size32 == 1 ? 16 : 8) else { throw .malformed("box size \(size)") }
            let available = length - offset
            switch type {
            case Array("moof".utf8):
                throw .unsupported("fragmented MP4")
            case Array("ftyp".utf8), Array("moov".utf8):
                guard size <= available else { throw .malformed("truncated \(String(decoding: type, as: UTF8.self)) box") }
                if type == Array("moov".utf8) {
                    guard !haveMoov else { throw .malformed("more than one moov") }
                    haveMoov = true
                }
                guard size <= maximumMoovBytes, leading.count + size <= maximumMoovBytes else { throw .limit("moov of \(size) bytes") }
                let body = try source.read(at: offset, count: size)
                guard body.count == size else { throw .io("short read") }
                leading += body
            default:
                break
            }
            guard size < available else { break }    // the last box (possibly a truncated mdat)
            offset += size
        }
        guard haveMoov else { throw .malformed("no moov box") }
        let file: MP4File
        do {
            file = try MP4Demuxer.parse(leading, fileSize: length)
        } catch {
            throw .malformed("MP4: \(error)")
        }
        // The first audio track whose (only) sample description is MPEG-4 or MPEG-2 AAC.
        var chosen: (track: MP4Track, config: AACConfiguration)?
        var seen: [String] = []
        for track in file.audioTracks {
            guard let first = track.sampleEntries.first else { continue }
            seen.append(first.fourCC.fourCCString)
            guard case .aac(_, _, let config) = first, [0x40, 0x66, 0x67, 0x68].contains(config.objectTypeIndication) else { continue }
            guard track.samples.allSatisfy({ $0.descriptionIndex == 1 }) else { continue }
            chosen = (track, config)
            break
        }
        guard let (track, esds) = chosen.map({ ($0.track, $0.config) }) else {
            throw .unsupported("no AAC audio track (\(seen.isEmpty ? "no audio tracks" : seen.joined(separator: ", ")))")
        }
        let config: AACConfig
        do {
            config = try AACConfig.parse(esds.audioSpecificConfig)
        } catch {
            throw .unsupported("AAC configuration: \(error)")
        }
        let units = AACUnits.file(offsets: track.samples.map(\.offset), sizes: track.samples.map(\.size))
        let reader = AACUnitReader(source: source, units: units)
        try checkProfile(config, reader: reader, allowHECore: allowHECore)

        // Presentation trim: times in the media timescale (the output rate, for HE-AAC) and
        // the movie timescale.
        let rate = config.sampleRate
        let decoded = track.samples.count * 1024
        func core(_ value: Double, _ timescale: UInt32) -> Int {
            guard timescale > 0 else { return 0 }
            let x = (value * Double(rate) / Double(timescale)).rounded()
            guard x > 0 else { return 0 }
            return x >= Double(decoded) ? decoded : Int(x)
        }
        var skip = 0, presented = decoded
        if let edit = track.editList.first(where: { $0.mediaTime >= 0 }) {
            skip = core(Double(edit.mediaTime), track.timescale)
            presented = edit.segmentDuration > 0 && file.movieTimescale > 0 ? core(Double(edit.segmentDuration), file.movieTimescale) : decoded - skip
        } else if let g = file.gapless {
            skip = core(Double(g.priming), track.timescale)
            presented = core(Double(g.totalSamples), track.timescale)
        }
        skip = min(max(0, skip), decoded)
        let total = min(max(0, presented), decoded - skip)
        var bytes = 0
        for s in track.samples { bytes += s.size }
        return try AACStreamDecoder(config: config, reader: reader, skip: skip, totalFrames: total, payloadBytes: bytes)
    }

    // MARK: ADTS

    static func openADTS(_ source: any ByteSource, allowHECore: Bool) throws(AudioCodecError) -> any AudioDecoder {
        let length = source.length
        guard length >= 0, length <= AudioCodecLimits.maximumInMemoryBytes else { throw .limit("ADTS file of \(length) bytes") }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(length)
        while bytes.count < length {
            let part = try source.read(at: bytes.count, count: min(4 << 20, length - bytes.count))
            guard !part.isEmpty, part.count <= length - bytes.count else { break }
            bytes += part
        }
        let frames: [ADTSFrame]
        do {
            frames = try ADTS.frames(bytes)
        } catch {
            switch error.rule {
            case "adts.syncword", "ID3v2": throw .unsupported("not an ADTS stream")
            case "adts.profile": throw .unsupported("ADTS profile other than AAC-LC")
            default: throw .malformed("ADTS: \(error)")
            }
        }
        guard let first = frames.first else { throw .unsupported("no ADTS frames") }
        guard frames.allSatisfy({ $0.rawDataBlocks == 1 && $0.config == first.config }) else {
            throw .unsupported("ADTS frames with several raw data blocks or changing configuration")
        }
        let reader = AACUnitReader(source: source, units: .memory(frames.map(\.payload)))
        try checkProfile(first.config, reader: reader, allowHECore: allowHECore)
        var payload = 0
        for f in frames { payload += f.payload.count }
        return try AACStreamDecoder(config: first.config, reader: reader, skip: 0, totalFrames: frames.count * 1024, payloadBytes: payload)
    }

    /// HE-AAC: signalled in the configuration, or SBR data in the first frames.
    static func checkProfile(_ config: AACConfig, reader: AACUnitReader, allowHECore: Bool) throws(AudioCodecError) {
        guard !allowHECore else { return }
        if config.sbrSignalled { throw .unsupported("HE-AAC (SBR/PS)") }
        var probe = AACDecoder(config: config)
        for u in 0 ..< min(reader.count, 4) {
            guard let unit = try? reader.unit(u) else { continue }
            _ = try? probe.decode(unit)
            if probe.statistics.sbrElements > 0 { throw .unsupported("HE-AAC (SBR in the stream)") }
        }
    }
}

enum AACUnits {
    /// ADTS payloads, in memory.
    case memory([ByteSlice])
    /// MP4 samples, read from the source.
    case file(offsets: [Int], sizes: [Int])
}

/// Access units by index; MP4 samples come from a window of the file read ahead.
final class AACUnitReader {
    let source: any ByteSource
    let units: AACUnits
    /// Largest access unit read (an AAC frame is at most 768 bytes per channel).
    static let maximumUnitBytes = 1 << 16
    static let windowBytes = 64 << 10
    private var window: [UInt8] = []
    private var windowStart = 0

    init(source: any ByteSource, units: AACUnits) {
        self.source = source
        self.units = units
    }

    var count: Int {
        switch units {
        case .memory(let u): u.count
        case .file(let offsets, _): offsets.count
        }
    }

    func unit(_ i: Int) throws(AudioCodecError) -> ByteSlice {
        switch units {
        case .memory(let u):
            return u[i]
        case .file(let offsets, let sizes):
            let offset = offsets[i], size = sizes[i]
            guard size <= Self.maximumUnitBytes else { throw .limit("access unit of \(size) bytes") }
            if offset < windowStart || offset - windowStart + size > window.count {
                window = try source.read(at: offset, count: max(size, Self.windowBytes))
                windowStart = offset
                guard window.count >= size else { throw .malformed("sample past the end of the file") }
            }
            let lo = offset - windowStart
            return ByteSlice(Array(window[lo ..< lo + size]))
        }
    }
}

/// One open AAC stream: a timeline of 1024-sample access units with the presentation trim.
final class AACStreamDecoder: AudioDecoder {
    let config: AACConfig
    let reader: AACUnitReader
    let info: AudioStreamInfo
    let channels: Int
    let units: Int
    let skip: Int
    let totalFrames: Int
    static let samplesPerUnit = 1024
    static let maxReadFrames = 1 << 16

    private var decoder: AACDecoder
    private var nextUnit = 0
    private var position = 0
    private var buffer: [[Float]]
    private var bufferStart = 0

    init(config: AACConfig, reader: AACUnitReader, skip: Int, totalFrames: Int, payloadBytes: Int) throws(AudioCodecError) {
        self.config = config
        self.reader = reader
        channels = config.channels
        units = reader.count
        self.skip = skip
        self.totalFrames = totalFrames
        guard AudioCodecLimits.sampleRates.contains(config.sampleRate) else { throw .unsupported("sample rate \(config.sampleRate)") }
        guard (1...AudioCodecLimits.maximumChannels).contains(channels) else { throw .unsupported("\(channels) channels") }
        let seconds = Double(units * Self.samplesPerUnit) / Double(config.sampleRate)
        info = AudioStreamInfo(codec: "AAC", sampleRate: config.sampleRate, channels: channels, bitsPerSample: nil,
                               totalFrames: Int64(totalFrames),
                               bitrate: seconds > 0 ? Int((Double(payloadBytes) * 8 / seconds).rounded()) : nil)
        decoder = AACDecoder(config: config)
        buffer = Array(repeating: [], count: channels)
    }

    func read(maxFrames: Int) throws(AudioCodecError) -> [[Float]] {
        let want = min(max(0, maxFrames), Self.maxReadFrames, totalFrames - position)
        guard want > 0 else { return [] }
        while buffer[0].count - bufferStart < want && nextUnit < units { decodeNext() }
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
        if target > position && target - position <= buffer[0].count - bufferStart {
            bufferStart += target - position
            position = target
            return
        }
        position = target
        for c in 0..<channels { buffer[c].removeAll(keepingCapacity: true) }
        bufferStart = 0
        let unit = min(units, (target + skip) / Self.samplesPerUnit)
        decoder = AACDecoder(config: config)
        // One frame back for the overlap.
        nextUnit = max(0, unit - 1)
    }

    private func decodeNext() {
        let u = nextUnit
        nextUnit += 1
        // A damaged or unreadable access unit decodes as silence, as players conceal it.
        let pcm: [[Float]]
        if let unit = try? reader.unit(u), let out = try? decoder.decode(unit), out.count == channels {
            pcm = out
        } else {
            pcm = Array(repeating: [Float](repeating: 0, count: Self.samplesPerUnit), count: channels)
        }
        let first = u * Self.samplesPerUnit - skip
        let buffered = position + (buffer[0].count - bufferStart)
        let lo = max(0, buffered - first)
        let hi = min(Self.samplesPerUnit, totalFrames - first)
        guard hi > lo else { return }
        // Clipped to [-1, 1] (the AudioDecoder contract; AudioToolbox clips the same way).
        for c in 0..<channels { buffer[c] += pcm[c][lo ..< hi].lazy.map { min(max($0, -1), 1) } }
    }
}
