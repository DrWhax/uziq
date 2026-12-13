import AudioCodecAPI
import CodecCore

// ID3v2.2, 2.3 and 2.4 (id3.org specifications).
//
//   tag    := "ID3" major:8 revision:8 flags:8 size:syncsafe32 [ext-header] frame* padding [footer]
//   frame  := id:3|4 size:24|32|syncsafe32 [flags:16] body
//
// Frames are streamed from the source: only the frames Uziq uses are read,
// each bounded by its kind (text, picture). Whole-tag unsynchronisation in
// v2.2/2.3 changes frame boundaries, so such a tag is read whole (bounded)
// and resynchronised first. v2.4 unsynchronises per frame.

enum ID3v2 {
    struct Header {
        let major: Int
        let flags: UInt8
        /// Size of everything after the 10-byte header, footer excluded.
        let bodySize: Int
        /// Header + body + footer.
        var totalSize: Int { 10 + bodySize + (major == 4 && flags & 0x10 != 0 ? 10 : 0) }
    }

    private static let maximumFrames = 10_000
    /// Largest v2.2/2.3 tag read whole for resynchronisation.
    private static let maximumWholeTag = AudioCodecLimits.maximumArtworkBytes + 8 * AudioCodecLimits.maximumTextBytes
    static let textFrameLimit = 4 * AudioCodecLimits.maximumTextBytes
    static let pictureFrameLimit = AudioCodecLimits.maximumArtworkBytes + AudioCodecLimits.maximumTextBytes

    /// Parses a 10-byte tag header.
    static func header(_ b: [UInt8]) -> Header? {
        guard b.count >= 10, Bytes.matches(b, at: 0, "ID3"), (2...4).contains(b[3]), b[4] != 0xFF,
              let size = syncsafe(b, 6) else { return nil }
        return Header(major: Int(b[3]), flags: b[5], bodySize: size)
    }

    static func syncsafe(_ b: [UInt8], _ i: Int) -> Int? {
        guard i >= 0, b.count - i >= 4 else { return nil }
        var v = 0
        for k in 0..<4 {
            guard b[i + k] < 0x80 else { return nil }
            v = v << 7 | Int(b[i + k])
        }
        return v
    }

    /// Removes unsynchronisation: every 0xFF 0x00 becomes 0xFF.
    static func resynchronise(_ b: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(b.count)
        var previousFF = false
        for byte in b {
            if previousFF && byte == 0 {
                previousFF = false
                continue
            }
            out.append(byte)
            previousFF = byte == 0xFF
        }
        return out
    }

    /// Reads the tag at `offset`. The tag may not extend past `end` (the end
    /// of a RIFF/AIFF chunk, or the file); a truncated tag yields the frames
    /// that fit.
    static func read(_ r: SourceReader, at offset: Int, end: Int) throws(AudioCodecError) -> AudioTags {
        guard let h = header(try r.prefix(at: offset, count: 10)) else { throw .unsupported("no ID3v2 header") }
        let bodyStart = offset + 10
        let bodyEnd = max(bodyStart, min(bodyStart + h.bodySize, end, r.length))
        var collector = Collector()
        try attempt { () throws(AudioCodecError) in
            if h.major == 2, h.flags & 0x40 != 0 { throw .unsupported("compressed ID3v2.2 tag") }
            if h.flags & 0x80 != 0, h.major < 4 {
                let body = try r.bytes(at: bodyStart, count: bodyEnd - bodyStart, limit: maximumWholeTag)
                let plain = SourceReader(ArrayByteSource(resynchronise(body)))
                try walkFrames(plain, from: 0, to: plain.length, header: h, tagUnsynchronised: false, into: &collector)
            } else {
                try walkFrames(r, from: bodyStart, to: bodyEnd, header: h, tagUnsynchronised: h.flags & 0x80 != 0, into: &collector)
            }
        }
        return collector.finish()
    }

    private static func isFrameIDByte(_ b: UInt8) -> Bool {
        (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z")) || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
    }

    private static func walkFrames(
        _ r: SourceReader, from start: Int, to end: Int, header h: Header, tagUnsynchronised: Bool,
        into collector: inout Collector
    ) throws(AudioCodecError) {
        var c = SourceCursor(r, from: start, to: end)
        if h.flags & 0x40 != 0, h.major >= 3 {
            if h.major == 3 {
                try c.skip(try c.u32be())
            } else {
                guard let size = syncsafe(try c.bytes(4), 0), size >= 6 else { throw .malformed("ID3v2.4 extended header") }
                try c.skip(size - 4)
            }
        }
        let headerSize = h.major == 2 ? 6 : 10
        let idLength = h.major == 2 ? 3 : 4
        var frames = 0
        while c.remaining >= headerSize, frames < maximumFrames {
            frames += 1
            let frameStart = c.position
            let fh = try c.bytes(headerSize)
            if fh[0] == 0 { break }  // padding
            guard fh[0..<idLength].allSatisfy(isFrameIDByte) else { break }
            let id = Text.latin1(Array(fh[0..<idLength]))
            var size: Int
            var flags = 0
            switch h.major {
            case 2:
                size = Int(fh[3]) << 16 | Int(fh[4]) << 8 | Int(fh[5])
            case 3:
                size = Bytes.u32be(fh, 4)
                flags = Int(fh[9])
            default:
                size = v24FrameSize(fh, frameStart: frameStart, cursor: c)
                flags = Int(fh[9])
            }
            guard size <= c.remaining else { break }  // truncated frame
            let canonical = h.major == 2 ? (v22Names[id] ?? id) : id
            if let limit = collector.limit(for: canonical), size <= limit {
                let stored = try c.bytes(size)
                if let body = decodeBody(stored, flags: flags, major: h.major, tagUnsynchronised: tagUnsynchronised, limit: limit) {
                    collector.handle(canonical, body, v22Picture: h.major == 2)
                }
            } else {
                try c.skip(size)
            }
        }
    }

    /// v2.4 sizes are syncsafe, but iTunes and others wrote plain integers.
    /// When the readings differ, take the one that lands on a frame header,
    /// padding or the end of the tag (as mutagen and TagLib do).
    private static func v24FrameSize(_ fh: [UInt8], frameStart: Int, cursor c: SourceCursor) -> Int {
        let plain = Bytes.u32be(fh, 4)
        guard let safe = syncsafe(fh, 4) else { return plain }
        if safe == plain { return safe }
        func plausible(_ size: Int) -> Bool {
            let next = frameStart + 10 + size
            if next == c.end { return true }
            guard next < c.end else { return false }
            guard let b = c.peek(at: next, count: min(4, c.end - next)) else { return false }
            return b.allSatisfy { $0 == 0 } || (b.count == 4 && b.allSatisfy(isFrameIDByte))
        }
        if plausible(safe) { return safe }
        if plausible(plain) { return plain }
        return safe
    }

    /// Undoes per-frame flags: grouping, data length indicator,
    /// unsynchronisation and zlib compression. Encrypted frames are nil.
    private static func decodeBody(
        _ stored: [UInt8], flags: Int, major: Int, tagUnsynchronised: Bool, limit: Int
    ) -> [UInt8]? {
        var skip = 0
        var compressed = false
        var unsynchronised = false
        if major == 3 {
            if flags & 0x80 != 0 { compressed = true; skip += 4 }  // decompressed size
            if flags & 0x40 != 0 { return nil }                    // encrypted
            if flags & 0x20 != 0 { skip += 1 }                     // group id
        } else if major == 4 {
            if flags & 0x40 != 0 { skip += 1 }                     // group id
            if flags & 0x04 != 0 { return nil }                    // encrypted
            if flags & 0x08 != 0 { compressed = true }
            if flags & 0x02 != 0 || tagUnsynchronised { unsynchronised = true }
            if flags & 0x01 != 0 { skip += 4 }                     // data length indicator
        }
        guard skip <= stored.count else { return nil }
        var data = skip == 0 ? stored : Array(stored[skip...])
        if unsynchronised { data = resynchronise(data) }
        if compressed {
            guard let inflated = try? Zlib.decompress(ByteSlice(data), maxOutput: limit, trailing: .ignore) else { return nil }
            data = inflated
        }
        return data
    }

    private static let v22Names: [String: String] = [
        "TT2": "TIT2", "TP1": "TPE1", "TP2": "TPE2", "TAL": "TALB", "TCO": "TCON",
        "TYE": "TYER", "TDA": "TDAT", "TRK": "TRCK", "TPA": "TPOS", "ULT": "USLT",
        "PIC": "APIC", "TXX": "TXXX", "UFI": "UFID",
    ]

    private static let textFrames: Set<String> = [
        "TIT2", "TPE1", "TPE2", "TALB", "TCON", "TDRC", "TYER", "TDAT", "TRCK", "TPOS",
    ]

    /// Gathers frame values; the first frame of each kind wins.
    private struct Collector {
        var text: [String: [String]] = [:]
        var txxx = KeyedTags()
        var lyrics: String?
        var musicBrainzRecording: String?
        var picker = ArtworkPicker()

        func limit(for id: String) -> Int? {
            if textFrames.contains(id) { return text[id] == nil ? textFrameLimit : nil }
            switch id {
            case "TXXX": return textFrameLimit
            case "USLT": return lyrics == nil ? textFrameLimit : nil
            case "UFID": return musicBrainzRecording == nil ? 1_024 : nil
            case "APIC": return picker.hasFrontCover ? nil : pictureFrameLimit
            default: return nil
            }
        }

        mutating func handle(_ id: String, _ body: [UInt8], v22Picture: Bool) {
            guard let encoding = body.first else { return }
            let rest = Array(body[1...])
            if textFrames.contains(id) {
                let values = ID3Text.values(rest, encoding: encoding)
                if !Text.cleanAll(values).isEmpty { text[id] = values }
                return
            }
            switch id {
            case "TXXX":
                let (description, value) = ID3Text.splitTerminated(rest, encoding: encoding)
                let key = Text.trim(ID3Text.decode(description, encoding: encoding, bigEndian: nil))
                guard !key.isEmpty else { return }
                for v in ID3Text.values(value, encoding: encoding) { txxx.add(key, v) }
            case "USLT":
                guard rest.count >= 3 else { return }
                let (_, text) = ID3Text.splitTerminated(Array(rest[3...]), encoding: encoding)
                lyrics = Text.clean(ID3Text.decode(text, encoding: encoding, bigEndian: nil))
            case "UFID":
                // No encoding byte: owner is Latin-1, terminated, then up to 64 bytes.
                let parts = body.split(separator: 0, maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2, Text.latin1(Array(parts[0])) == "http://musicbrainz.org" else { return }
                musicBrainzRecording = Text.clean(Text.utf8(Array(parts[1])))
            case "APIC":
                var c = rest[...]
                if v22Picture {
                    guard c.count >= 4 else { return }
                    c = c.dropFirst(3)  // image format, e.g. "JPG"
                } else {
                    guard let nul = c.firstIndex(of: 0) else { return }
                    c = c[(nul + 1)...]  // MIME type
                }
                guard let type = c.first else { return }
                let (_, data) = ID3Text.splitTerminated(Array(c.dropFirst()), encoding: encoding)
                picker.offer(type: Int(type), data: data)
            default:
                return
            }
        }

        func finish() -> AudioTags {
            var t = AudioTags()
            t.title = Text.first(text["TIT2"] ?? [])
            t.artist = Text.joined(text["TPE1"] ?? [])
            t.albumArtist = Text.joined(text["TPE2"] ?? [])
            t.album = Text.first(text["TALB"] ?? [])
            t.genre = Genres.resolveID3(text["TCON"] ?? [])
            t.date = Text.first(text["TDRC"] ?? []) ?? Self.legacyDate(text["TYER"], text["TDAT"])
            t.trackNumber = TagValue.number(Text.first(text["TRCK"] ?? []))
            t.discNumber = TagValue.number(Text.first(text["TPOS"] ?? []))
            t.lyrics = lyrics
            t.musicBrainzTrackID = musicBrainzRecording
            t.artwork = picker.best
            // TXXX supplies MusicBrainz/ReplayGain values and fills gaps
            // through the Vorbis-style names ("ALBUM ARTIST", …).
            t.fillMissing(from: txxx.tags())
            return t
        }

        /// v2.3 TYER "2004" + TDAT "1705" (DDMM) → "2004-05-17".
        static func legacyDate(_ year: [String]?, _ dayMonth: [String]?) -> String? {
            guard let y = Text.first(year ?? []) else { return nil }
            if y.count == 4, let dm = Text.first(dayMonth ?? []), dm.count == 4, dm.allSatisfy(Text.isASCIIDigit) {
                return "\(y)-\(dm.dropFirst(2))-\(dm.prefix(2))"
            }
            return y
        }
    }
}

/// ID3v2 text encodings: 0 ISO-8859-1, 1 UTF-16 with BOM, 2 UTF-16BE, 3 UTF-8.
enum ID3Text {
    static func isWide(_ encoding: UInt8) -> Bool { encoding == 1 || encoding == 2 }

    static func decode(_ bytes: [UInt8], encoding: UInt8, bigEndian: Bool?) -> String {
        switch encoding {
        case 1: return Text.utf16(bytes, bigEndian: bigEndian)
        case 2: return Text.utf16(bytes, bigEndian: true)
        case 3: return Text.utf8(bytes)
        default: return Text.latin1(bytes)
        }
    }

    /// The NUL-separated values of a text frame (several only in v2.4).
    /// In UTF-16 a value without its own BOM uses the previous value's order.
    static func values(_ bytes: [UInt8], encoding: UInt8) -> [String] {
        let parts = isWide(encoding) ? Text.splitNul16(bytes) : Text.splitNul8(bytes)
        var out: [String] = []
        var order: Bool?
        for part in parts {
            if part.count >= 2 {
                if part[0] == 0xFF, part[1] == 0xFE { order = false }
                if part[0] == 0xFE, part[1] == 0xFF { order = true }
            }
            out.append(decode(part, encoding: encoding, bigEndian: order))
        }
        while let last = out.last, Text.trim(last).isEmpty { out.removeLast() }
        return out
    }

    /// Splits at the first terminator (NUL, or NUL NUL at an even offset in UTF-16).
    static func splitTerminated(_ bytes: [UInt8], encoding: UInt8) -> ([UInt8], [UInt8]) {
        if isWide(encoding) {
            var i = 0
            while i + 1 < bytes.count {
                if bytes[i] == 0, bytes[i + 1] == 0 { return (Array(bytes[..<i]), Array(bytes[(i + 2)...])) }
                i += 2
            }
            return (bytes, [])
        }
        guard let nul = bytes.firstIndex(of: 0) else { return (bytes, []) }
        return (Array(bytes[..<nul]), Array(bytes[(nul + 1)...]))
    }
}
