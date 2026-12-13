import AudioCodecAPI

/// Decoder for one FLAC stream, reading the file through a bounded window.
///
/// Damaged data: when a frame fails its CRC-16 or is malformed, or no valid
/// frame header is where the next frame should start, the decoder scans
/// forward (at most `resyncLimit` bytes) for the next frame with a valid
/// header CRC-8 *and* frame CRC-16, and outputs silence for the samples in
/// between. The length of that silence comes from the coded sample numbers of
/// the frames around the damage (or the damaged frame's own block size, or
/// the declared length when damage reaches the end), so the stream keeps its
/// length and timing. A frame cut short by the end of the file ends the
/// stream. When STREAMINFO declares a length, output stops there.
final class FLACDecoder: AudioDecoder {
    let info: AudioStreamInfo

    static let windowSize = 256 * 1_024
    /// No frame may be larger (the largest legal frame, 8 channels of 65535
    /// verbatim 33-bit samples, is about 2.2 MB).
    static let frameSizeCap = 4 * 1_024 * 1_024
    /// How far to look for the next frame after damage.
    static let resyncLimit = 16 * 1_024 * 1_024
    /// Largest stretch of silence put in place of damaged frames.
    static let maximumGap: Int64 = 1 << 20
    /// Seek bisection stops when the remaining byte range is this small.
    static let bisectionStop = 64 * 1_024

    private var window: ByteWindow
    private let streamInfo: StreamInfo
    private let seekPoints: [SeekPoint]
    /// Offset of the first frame header as the metadata says (seek points count from here).
    private let metadataEnd: Int
    /// Offset where decoding starts (the end of the metadata; a damaged or
    /// missing first frame is concealed like any other).
    private let audioStart: Int
    /// Absolute coded sample number of the first frame (sample numbers are relative to it).
    private let firstSample: Int64
    /// Samples per frame in a fixed-block-size stream (frame number × this = sample number).
    private let fixedBlockSize: Int64
    private let totalSamples: Int64?
    private let frameSizeGuess: Int
    private var frames = FrameDecoder()

    // Position.
    /// Offset of the next frame to decode.
    private var offset: Int
    /// Presentation frame of the next sample `read` returns.
    private var position: Int64 = 0
    /// Coded (relative) sample number the next frame should start at.
    private var expectedStart: Int64 = 0
    /// Silence to output before the buffered block.
    private var pendingSilence: Int64 = 0
    /// The decoded block in `frames.channels`: `blockLength` samples, `blockCursor` used.
    private var blockLength = 0
    private var blockCursor = 0
    private var atEnd = false

    private let scale: Float
    private let sampleMin: Int64
    private let sampleMax: Int64

    init(source: any ByteSource) throws(AudioCodecError) {
        window = ByteWindow(source: source, readSize: Self.windowSize)
        let preamble = try FLACPreamble.read(&window)
        streamInfo = preamble.streamInfo
        seekPoints = preamble.seekPoints
        metadataEnd = preamble.audioOffset
        totalSamples = streamInfo.totalSamples > 0 ? streamInfo.totalSamples : nil
        frameSizeGuess = min(Self.frameSizeCap, max(16 * 1_024, streamInfo.maximumFrameSize + 64))
        let bps = streamInfo.bitsPerSample
        scale = Float(sign: .plus, exponent: -(bps - 1), significand: 1)
        sampleMax = (Int64(1) << Int64(bps - 1)) - 1
        sampleMin = -(Int64(1) << Int64(bps - 1))

        // The first frame should start right after the metadata. If it is
        // damaged (or junk precedes it), decoding still starts there, the
        // stream is taken to start at sample 0, and the damage is concealed.
        offset = metadataEnd
        var first: FrameHeader?
        var firstIsIntact = false
        switch try Self.decodeFrame(at: metadataEnd, &window, &frames, streamInfo, frameSizeGuess) {
        case .decoded(let header, _):
            first = header
            firstIsIntact = true
        case .truncated:
            first = nil
        case .badHeader, .badFrame:
            first = try Self.findFrame(from: metadataEnd, limit: Self.resyncLimit, &window, &frames, streamInfo, frameSizeGuess)?.header
        }
        if let header = first {
            audioStart = metadataEnd
            if header.variableBlockSize {
                fixedBlockSize = 0
                firstSample = firstIsIntact ? Int64(header.codedNumber) : 0
            } else {
                let streamBlock = streamInfo.minimumBlockSize == streamInfo.maximumBlockSize ? streamInfo.minimumBlockSize : 0
                fixedBlockSize = Int64(streamBlock > 0 ? streamBlock : header.blockSize)
                firstSample = firstIsIntact ? Int64(header.codedNumber) &* fixedBlockSize : 0
            }
        } else {
            // No audio frames. An empty stream is fine; a stream that says it has audio is not.
            guard totalSamples == nil else { throw .malformed("FLAC stream has no decodable frames") }
            audioStart = window.fileLength
            fixedBlockSize = Int64(max(1, streamInfo.maximumBlockSize))
            firstSample = 0
            atEnd = true
        }
        offset = audioStart

        var bitrate: Int?
        if let totalSamples {
            let seconds = Double(totalSamples) / Double(streamInfo.sampleRate)
            let bits = Double(max(0, window.fileLength - audioStart)) * 8
            let rate = (bits / seconds).rounded()
            if rate.isFinite && rate >= 0 && rate < 1e15 { bitrate = Int(rate) }
        }
        info = AudioStreamInfo(
            codec: "FLAC",
            sampleRate: streamInfo.sampleRate,
            channels: streamInfo.channels,
            bitsPerSample: streamInfo.bitsPerSample,
            totalFrames: totalSamples,
            bitrate: bitrate
        )
    }

    // MARK: Reading

    func read(maxFrames: Int) throws(AudioCodecError) -> [[Float]] {
        let channelCount = streamInfo.channels
        var out = [[Float]](repeating: [], count: channelCount)
        var wanted = Int64(max(0, maxFrames))
        if let totalSamples { wanted = min(wanted, max(0, totalSamples - position)) }
        guard wanted > 0 else { return out }
        let capacity = Int(min(wanted, 1 << 16))
        for c in 0..<channelCount { out[c].reserveCapacity(capacity) }

        var produced: Int64 = 0
        while produced < wanted {
            if pendingSilence > 0 {
                let n = Int(min(pendingSilence, wanted - produced))
                for c in 0..<channelCount { out[c].append(contentsOf: repeatElement(0, count: n)) }
                pendingSilence -= Int64(n)
                produced += Int64(n)
                position += Int64(n)
            } else if blockCursor < blockLength {
                let n = Int(min(Int64(blockLength - blockCursor), wanted - produced))
                for c in 0..<channelCount {
                    Self.appendConverted(frames.channels[c], from: blockCursor, count: n, to: &out[c],
                                         scale: scale, minimum: sampleMin, maximum: sampleMax)
                }
                blockCursor += n
                produced += Int64(n)
                position += Int64(n)
            } else if try !nextBlock() {
                break
            }
        }
        return out
    }

    private static func appendConverted(
        _ samples: [Int64], from start: Int, count: Int, to out: inout [Float],
        scale: Float, minimum: Int64, maximum: Int64
    ) {
        out.append(contentsOf: samples[start..<(start + count)].lazy.map {
            Float(min(max($0, minimum), maximum)) * scale
        })
    }

    /// Decodes the next frame into the block buffer (after any silence that
    /// stands in for damage). False at the end of the stream.
    private func nextBlock() throws(AudioCodecError) -> Bool {
        blockLength = 0
        blockCursor = 0
        guard !atEnd, offset < window.fileLength else {
            atEnd = true
            return false
        }
        var damagedBlockSize: Int64?
        switch try Self.decodeFrame(at: offset, &window, &frames, streamInfo, frameSizeGuess) {
        case .decoded(let header, let end):
            accept(header, end: end)
            return true
        case .truncated:
            atEnd = true
            return false
        case .badFrame(let header):
            damagedBlockSize = Int64(header.blockSize)
        case .badHeader:
            break
        }
        // Damage: resynchronise and stand in silence for what was lost.
        guard let found = try Self.findFrame(from: offset + 1, limit: Self.resyncLimit,
                                             &window, &frames, streamInfo, frameSizeGuess) else {
            // Damage up to the end: fill to the declared length when that is plausible.
            atEnd = true
            offset = window.fileLength
            if let totalSamples, totalSamples > expectedStart, totalSamples - expectedStart <= Self.maximumGap {
                pendingSilence = totalSamples - expectedStart
            } else {
                pendingSilence = damagedBlockSize ?? 0
            }
            return pendingSilence > 0
        }
        let start = sampleNumber(found.header)
        if start >= expectedStart && start - expectedStart <= Self.maximumGap {
            pendingSilence = start - expectedStart
        } else {
            pendingSilence = damagedBlockSize ?? 0
        }
        accept(found.header, end: found.end)
        return true
    }

    private func accept(_ header: FrameHeader, end: Int) {
        blockLength = header.blockSize
        blockCursor = 0
        offset = end
        expectedStart = sampleNumber(header) &+ Int64(header.blockSize)
    }

    /// The frame's first sample, relative to the first frame of the stream.
    private func sampleNumber(_ header: FrameHeader) -> Int64 {
        let absolute = header.variableBlockSize
            ? Int64(header.codedNumber)
            : Int64(header.codedNumber) &* (fixedBlockSize > 0 ? fixedBlockSize : Int64(header.blockSize))
        return absolute &- firstSample
    }

    // MARK: Seeking

    func seek(toFrame frame: Int64) throws(AudioCodecError) {
        var target = max(0, frame)
        if let totalSamples { target = min(target, totalSamples) }

        // Inside the block already decoded.
        if pendingSilence == 0, blockLength > 0 {
            let blockStart = position - Int64(blockCursor)
            if target >= blockStart && target < blockStart + Int64(blockLength) {
                blockCursor = Int(target - blockStart)
                position = target
                return
            }
        }
        pendingSilence = 0
        blockLength = 0
        blockCursor = 0
        atEnd = false
        if let totalSamples, target >= totalSamples {
            position = totalSamples
            offset = window.fileLength
            atEnd = true
            return
        }

        // Narrow down a frame at or before the target: seek table, then bisection.
        var low = (offset: audioStart, sample: Int64(0))
        var high = window.fileLength
        if target > 0 {
            try narrowWithSeekTable(target, &low, &high)
            try bisect(target, &low, &high)
        }

        // Walk forward frame by frame to the one holding the target.
        offset = low.offset
        position = low.sample
        expectedStart = low.sample
        while true {
            guard try nextBlock() else { return }  // The stream ended first: clamp to the end.
            if pendingSilence > 0 {
                if target < position + pendingSilence {
                    pendingSilence -= target - position
                    position = target
                    return
                }
                position += pendingSilence
                pendingSilence = 0
            }
            if target < position + Int64(blockLength) {
                blockCursor = Int(target - position)
                position = target
                return
            }
            position += Int64(blockLength)
            blockLength = 0
        }
    }

    private func narrowWithSeekTable(_ target: Int64, _ low: inout (offset: Int, sample: Int64), _ high: inout Int) throws(AudioCodecError) {
        guard !seekPoints.isEmpty else { return }
        // Last point at or before the target.
        var lo = 0
        var hi = seekPoints.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if seekPoints[mid].sample &- firstSample <= target { lo = mid + 1 } else { hi = mid }
        }
        if lo < seekPoints.count {
            let next = seekPoints[lo]
            if next.offset <= window.fileLength - metadataEnd { high = min(high, metadataEnd + next.offset) }
        }
        guard lo > 0 else { return }
        let point = seekPoints[lo - 1]
        let pointSample = point.sample &- firstSample
        guard point.offset <= window.fileLength - metadataEnd, pointSample >= 0 else { return }
        let pointOffset = metadataEnd + point.offset
        guard pointOffset > low.offset else { return }
        // Trust the point only if a valid frame with that sample number is there.
        if case .decoded(let header, _) = try Self.decodeFrame(at: pointOffset, &window, &frames, streamInfo, frameSizeGuess),
           sampleNumber(header) == pointSample {
            low = (pointOffset, pointSample)
        }
        if high <= low.offset { high = window.fileLength }
    }

    private func bisect(_ target: Int64, _ low: inout (offset: Int, sample: Int64), _ high: inout Int) throws(AudioCodecError) {
        var iterations = 0
        while high - low.offset > Self.bisectionStop && iterations < 64 {
            iterations += 1
            let mid = low.offset + (high - low.offset) / 2
            guard let found = try Self.findFrame(from: mid, limit: high - mid, &window, &frames, streamInfo, frameSizeGuess) else {
                high = mid
                continue
            }
            let sample = sampleNumber(found.header)
            // Sample numbers that do not ascend: stop narrowing and walk from what is known.
            guard sample > low.sample else { return }
            if sample <= target {
                low = (found.offset, sample)
            } else {
                high = mid
            }
        }
    }

    // MARK: Frames

    enum FrameResult {
        case decoded(FrameHeader, end: Int)
        /// No valid frame header at the offset.
        case badHeader
        /// A valid header, but the frame is malformed or fails its CRC-16.
        case badFrame(FrameHeader)
        /// The file ends inside the frame.
        case truncated
    }

    /// Decodes the frame at `offset` into `frames`, growing the window when
    /// the frame is larger than expected.
    static func decodeFrame(
        at offset: Int, _ window: inout ByteWindow, _ frames: inout FrameDecoder,
        _ streamInfo: StreamInfo, _ sizeGuess: Int
    ) throws(AudioCodecError) -> FrameResult {
        var guess = sizeGuess
        while true {
            let available = window.fileLength - offset
            guard available > 0 else { return .truncated }
            try window.cover(offset, minimum: min(guess, available))
            let start = offset - window.base
            let bytes = window.bytes
            let reachesEnd = window.end >= window.fileLength
            switch parseFrameHeader(bytes, at: start, end: bytes.count, streamBitsPerSample: streamInfo.bitsPerSample) {
            case .invalid:
                return .badHeader
            case .needMore:
                if reachesEnd { return .truncated }
                guess = min(frameSizeCap, max(guess * 2, 64))
            case .header(let header):
                guard header.channelCount == streamInfo.channels,
                      header.bitsPerSample == streamInfo.bitsPerSample else { return .badHeader }
                do {
                    let end = try frames.decode(bytes, start: start, end: bytes.count, header: header)
                    return .decoded(header, end: window.base + end)
                } catch .overrun {
                    if reachesEnd { return .truncated }
                    if window.end - offset >= frameSizeCap { return .badFrame(header) }
                    guess = min(frameSizeCap, max(guess, window.end - offset) * 2)
                } catch {
                    return .badFrame(header)
                }
            }
        }
    }

    struct FoundFrame {
        var offset: Int
        var header: FrameHeader
        var end: Int
    }

    /// The first frame starting in `[from, from + limit)` that has a valid
    /// header and passes its CRC-16 (decoded into `frames`), or nil.
    static func findFrame(
        from: Int, limit: Int, _ window: inout ByteWindow, _ frames: inout FrameDecoder,
        _ streamInfo: StreamInfo, _ sizeGuess: Int
    ) throws(AudioCodecError) -> FoundFrame? {
        var p = max(0, from)
        let stop = min(window.fileLength, from + max(0, limit))
        while p < stop {
            try window.cover(p, minimum: min(window.fileLength - p, 64 * 1_024))
            // Scan in a scope of its own, so no copy of the window's bytes is
            // alive when decoding moves the window.
            let candidate: Int
            do {
                let bytes = window.bytes
                let base = window.base
                guard let index = findSyncCode(bytes, from: p - base, to: stop - base) else {
                    // The last byte may start a sync code continued in the next window.
                    let next = base + min(stop - base, bytes.count - 1)
                    if next >= stop || next <= p { return nil }
                    p = next
                    continue
                }
                candidate = base + index
                // Cheap check before a full decode.
                if case .invalid = parseFrameHeader(bytes, at: index, end: bytes.count,
                                                    streamBitsPerSample: streamInfo.bitsPerSample) {
                    p = candidate + 1
                    continue
                }
            }
            if case .decoded(let header, let end) = try decodeFrame(at: candidate, &window, &frames, streamInfo, sizeGuess) {
                return FoundFrame(offset: candidate, header: header, end: end)
            }
            p = candidate + 1
        }
        return nil
    }
}
