import AudioCodecAPI

// FLAC stream preamble (RFC 9639 §8): optional ID3v2 tags, the "fLaC" marker
// and metadata blocks. Only STREAMINFO and SEEKTABLE are interpreted; every
// other block is skipped by its length, which must lie within the file.

struct StreamInfo {
    var minimumBlockSize: Int
    var maximumBlockSize: Int
    var minimumFrameSize: Int
    var maximumFrameSize: Int
    var sampleRate: Int
    var channels: Int
    var bitsPerSample: Int
    /// 0 when unknown.
    var totalSamples: Int64
}

struct SeekPoint {
    /// First sample of the target frame (absolute, as the encoder numbered it).
    var sample: Int64
    /// Byte offset of the target frame from the first frame header.
    var offset: Int
}

struct StreamPreamble {
    var streamInfo: StreamInfo
    /// Sorted by sample, placeholders and unusable points removed.
    var seekPoints: [SeekPoint]
    /// File offset just past the last metadata block.
    var audioOffset: Int
}

enum FLACPreamble {
    static let marker: [UInt8] = [0x66, 0x4C, 0x61, 0x43]  // "fLaC"
    static let maximumID3Tags = 8
    static let maximumMetadataBlocks = 4_096
    static let maximumSeekPoints = 65_536

    /// Size of the ID3v2 tag starting at `bytes[0]` (header, body and footer), or nil.
    static func id3v2TagSize(_ b: [UInt8]) -> Int? {
        guard b.count >= 10, b[0] == 0x49, b[1] == 0x44, b[2] == 0x33,  // "ID3"
              b[3] != 0xFF, b[4] != 0xFF,
              b[6] < 0x80, b[7] < 0x80, b[8] < 0x80, b[9] < 0x80 else { return nil }
        let body = Int(b[6]) << 21 | Int(b[7]) << 14 | Int(b[8]) << 7 | Int(b[9])
        let footer = b[5] & 0x10 != 0 ? 10 : 0
        return 10 + body + footer
    }

    /// Offset of the "fLaC" marker: 0, or after leading ID3v2 tags.
    static func markerOffset(_ window: inout ByteWindow) throws(AudioCodecError) -> Int {
        var offset = 0
        for _ in 0...maximumID3Tags {
            try window.cover(offset, minimum: 10)
            guard let head = window.copy(offset, count: min(10, window.fileLength - offset)) else { break }
            if head.count >= 4 && Array(head[0..<4]) == marker { return offset }
            guard let size = id3v2TagSize(head), size <= window.fileLength - offset else { break }
            offset += size
        }
        throw .unsupported("not a FLAC stream")
    }

    static func read(_ window: inout ByteWindow) throws(AudioCodecError) -> StreamPreamble {
        let markerOffset = try markerOffset(&window)
        var p = markerOffset + 4
        var streamInfo: StreamInfo?
        var seekPoints: [SeekPoint] = []
        var isLast = false
        var blockCount = 0
        while !isLast {
            guard blockCount < maximumMetadataBlocks else { throw .malformed("too many FLAC metadata blocks") }
            try window.cover(p, minimum: 4)
            guard let head = window.copy(p, count: 4) else { throw .malformed("FLAC metadata is truncated") }
            isLast = head[0] & 0x80 != 0
            let type = head[0] & 0x7F
            let length = Int(head[1]) << 16 | Int(head[2]) << 8 | Int(head[3])
            let body = p + 4
            guard type != 127 else { throw .malformed("invalid FLAC metadata block type") }
            guard length <= window.fileLength - body else { throw .malformed("FLAC metadata block runs past the end of the file") }
            if blockCount == 0 {
                guard type == 0, length >= 34 else { throw .malformed("FLAC stream does not start with STREAMINFO") }
                try window.cover(body, minimum: 34)
                guard let bytes = window.copy(body, count: 34) else { throw .malformed("STREAMINFO is truncated") }
                streamInfo = try parseStreamInfo(bytes)
            } else if type == 3 {
                seekPoints = try parseSeekTable(&window, at: body, length: length)
            }
            p = body + length
            blockCount += 1
        }
        guard let streamInfo else { throw .malformed("FLAC stream has no STREAMINFO") }
        return StreamPreamble(streamInfo: streamInfo, seekPoints: seekPoints, audioOffset: p)
    }

    static func parseStreamInfo(_ b: [UInt8]) throws(AudioCodecError) -> StreamInfo {
        let minimumBlockSize = Int(b[0]) << 8 | Int(b[1])
        let maximumBlockSize = Int(b[2]) << 8 | Int(b[3])
        let minimumFrameSize = Int(b[4]) << 16 | Int(b[5]) << 8 | Int(b[6])
        let maximumFrameSize = Int(b[7]) << 16 | Int(b[8]) << 8 | Int(b[9])
        let sampleRate = Int(b[10]) << 12 | Int(b[11]) << 4 | Int(b[12] >> 4)
        let channels = Int((b[12] >> 1) & 7) + 1
        let bitsPerSample = (Int(b[12] & 1) << 4 | Int(b[13] >> 4)) + 1
        var total = Int64(b[13] & 0x0F)
        for i in 14..<18 { total = total << 8 | Int64(b[i]) }

        guard sampleRate > 0 else { throw .malformed("FLAC sample rate is 0") }
        guard AudioCodecLimits.sampleRates.contains(sampleRate) else {
            throw .limit("FLAC sample rate \(sampleRate) Hz is outside the supported range")
        }
        guard channels <= AudioCodecLimits.maximumChannels else { throw .limit("too many FLAC channels") }
        guard FLACLimits.bitsPerSample.contains(bitsPerSample) else {
            throw .malformed("FLAC bits per sample \(bitsPerSample) is outside 4–32")
        }
        return StreamInfo(
            minimumBlockSize: minimumBlockSize,
            maximumBlockSize: maximumBlockSize,
            minimumFrameSize: minimumFrameSize,
            maximumFrameSize: maximumFrameSize,
            sampleRate: sampleRate,
            channels: channels,
            bitsPerSample: bitsPerSample,
            totalSamples: total
        )
    }

    static func parseSeekTable(_ window: inout ByteWindow, at body: Int, length: Int) throws(AudioCodecError) -> [SeekPoint] {
        let count = min(length / 18, maximumSeekPoints)
        var points: [SeekPoint] = []
        points.reserveCapacity(count)
        for i in 0..<count {
            let at = body + i * 18
            try window.cover(at, minimum: 18)
            guard let b = window.copy(at, count: 18) else { break }
            var sample: UInt64 = 0
            var offset: UInt64 = 0
            for j in 0..<8 {
                sample = sample << 8 | UInt64(b[j])
                offset = offset << 8 | UInt64(b[8 + j])
            }
            // Placeholders (all ones) and points that cannot be in the file are ignored.
            guard sample != UInt64.max, sample < 1 << 40, offset < UInt64(window.fileLength) else { continue }
            points.append(SeekPoint(sample: Int64(sample), offset: Int(offset)))
        }
        // Points must ascend in both sample and offset; keep a consistent run.
        points.sort { $0.sample < $1.sample }
        var usable: [SeekPoint] = []
        for point in points {
            if let last = usable.last, point.sample <= last.sample || point.offset <= last.offset { continue }
            usable.append(point)
        }
        return usable
    }
}
