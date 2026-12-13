import AudioCodecAPI
import CodecCore

// Chunked containers: RIFF/RF64 WAVE (little-endian sizes) and AIFF/AIFC
// (big-endian sizes). Walks the top-level chunk headers and reads only the
// tag chunks. An embedded ID3v2 chunk ("id3 " / "ID3 ") takes precedence over
// LIST/INFO (WAV) and NAME/AUTH (AIFF), which fill the fields it lacks.

enum ChunkTags {
    private static let maximumChunks = 4_096
    private static let maximumListBytes = 8 * AudioCodecLimits.maximumTextBytes

    private struct Chunk {
        let id: String
        let dataStart: Int
        let size: Int
    }

    private static func isChunkIDByte(_ b: UInt8) -> Bool { b >= 0x20 && b <= 0x7E }

    /// Walks chunks from `start`, calling `visit` for each whole chunk. Sizes
    /// come from the chunk headers, never from the (often wrong) form size.
    private static func walk(
        _ r: SourceReader, from start: Int, littleEndian: Bool,
        resolveSize: (String, Int) -> Int = { $1 },
        _ visit: (Chunk) throws(AudioCodecError) -> Void
    ) throws(AudioCodecError) {
        var pos = start
        var count = 0
        while r.length - pos >= 8, count < maximumChunks {
            count += 1
            let h = try r.bytes(at: pos, count: 8)
            guard h[0..<4].allSatisfy(isChunkIDByte) else { throw .malformed("chunk id at \(pos)") }
            let id = Bytes.fourCC(h, 0)
            let size = resolveSize(id, littleEndian ? Bytes.u32le(h, 4) : Bytes.u32be(h, 4))
            let dataStart = pos + 8
            guard size >= 0, size <= r.length - dataStart else { throw .malformed("chunk \(id) past end of file") }
            try visit(Chunk(id: id, dataStart: dataStart, size: size))
            pos = dataStart + size + (size & 1)
        }
    }

    // MARK: WAV

    static func readRIFF(_ r: SourceReader) throws(AudioCodecError) -> AudioTags {
        let h = try r.bytes(at: 0, count: 12)
        let isRF64 = Bytes.matches(h, at: 0, "RF64")
        guard Bytes.matches(h, at: 0, "RIFF") || isRF64, Bytes.matches(h, at: 8, "WAVE") else {
            throw .unsupported("not RIFF WAVE")
        }
        var id3: AudioTags?
        var info = AudioTags()
        var ds64DataSize: Int?
        try attempt { () throws(AudioCodecError) in
            try walk(r, from: 12, littleEndian: true, resolveSize: { id, size in
                // RF64 stores the real data size in ds64.
                if isRF64, id == "data", size == 0xFFFF_FFFF, let real = ds64DataSize { return real }
                return size
            }) { (chunk) throws(AudioCodecError) in
                switch chunk.id {
                case "ds64" where chunk.size >= 16:
                    let b = try r.bytes(at: chunk.dataStart, count: 16)
                    let size = Bytes.u64le(b, 8)
                    ds64DataSize = size <= UInt64(Int.max) ? Int(size) : nil
                case "LIST" where chunk.size >= 4:
                    let list = try r.bytes(at: chunk.dataStart, count: chunk.size, limit: maximumListBytes)
                    if Bytes.matches(list, at: 0, "INFO") { info.fillMissing(from: parseINFO(list)) }
                case "id3 ", "ID3 ":
                    if id3 == nil {
                        id3 = try ID3v2.read(r, at: chunk.dataStart, end: chunk.dataStart + chunk.size)
                    }
                default:
                    break
                }
            }
        }
        var tags = id3 ?? AudioTags()
        tags.fillMissing(from: info)
        return tags
    }

    /// LIST/INFO sub-chunks: id:4 size:32le text, padded to even length.
    private static func parseINFO(_ list: [UInt8]) -> AudioTags {
        var t = AudioTags()
        var c = ByteCursor(list)
        _ = try? c.skip(4)
        while c.remaining >= 8 {
            guard let id = try? c.bytes(4).copyBytes(), let size = try? Int(c.u32le()),
                  let data = try? c.bytes(size).copyBytes() else { break }
            if size & 1 == 1 { _ = try? c.skip(1) }
            let text = data.split(separator: 0, maxSplits: 1, omittingEmptySubsequences: false).first.map { Array($0) } ?? []
            let value = Text.clean(Text.utf8OrLatin1(text))
            switch Bytes.fourCC(id, 0) {
            case "INAM": if t.title == nil { t.title = value }
            case "IART": if t.artist == nil { t.artist = value }
            case "IPRD": if t.album == nil { t.album = value }
            case "ICRD": if t.date == nil { t.date = value }
            case "IGNR": if t.genre == nil { t.genre = value }
            case "ITRK", "IPRT": if t.trackNumber == nil { t.trackNumber = TagValue.number(value) }
            default: break
            }
        }
        return t
    }

    // MARK: AIFF

    static func readAIFF(_ r: SourceReader) throws(AudioCodecError) -> AudioTags {
        let h = try r.bytes(at: 0, count: 12)
        guard Bytes.matches(h, at: 0, "FORM"), Bytes.matches(h, at: 8, "AIFF") || Bytes.matches(h, at: 8, "AIFC") else {
            throw .unsupported("not AIFF")
        }
        var id3: AudioTags?
        var native = AudioTags()
        try attempt { () throws(AudioCodecError) in
            try walk(r, from: 12, littleEndian: false) { (chunk) throws(AudioCodecError) in
                switch chunk.id {
                case "ID3 ", "id3 ":
                    if id3 == nil {
                        id3 = try ID3v2.read(r, at: chunk.dataStart, end: chunk.dataStart + chunk.size)
                    }
                case "NAME", "AUTH":
                    guard chunk.size <= AudioCodecLimits.maximumTextBytes else { return }
                    let data = try r.bytes(at: chunk.dataStart, count: chunk.size)
                    let text = data.split(separator: 0, maxSplits: 1, omittingEmptySubsequences: false).first.map { Array($0) } ?? []
                    let value = Text.clean(Text.utf8OrLatin1(text))
                    if chunk.id == "NAME", native.title == nil { native.title = value }
                    if chunk.id == "AUTH", native.artist == nil { native.artist = value }
                default:
                    break
                }
            }
        }
        var tags = id3 ?? AudioTags()
        tags.fillMissing(from: native)
        return tags
    }
}
