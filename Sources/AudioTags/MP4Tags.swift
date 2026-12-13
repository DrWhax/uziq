import AudioCodecAPI
import CodecCore

// MP4/M4A/M4B (ISO BMFF with the iTunes metadata layout):
//
//   box  := size:32be type:4 [largesize:64be if size == 1] payload
//           (size 0: to the end of the enclosing box)
//   moov / udta / meta (full box: version+flags) / ilst / item / data
//   data := size type "data" kind:32be (version 0 + well-known type) locale:32be value
//
// Only box headers are read while walking; each wanted ilst item is read
// whole within a per-kind bound.

enum MP4Tags {
    private static let maximumBoxesPerLevel = 4_096
    private static let maximumItemBytes = AudioCodecLimits.maximumArtworkBytes + 65_536

    private struct Box {
        let type: String
        let payload: Int
        let end: Int
        var size: Int { end - payload }
    }

    /// The child boxes in `[start, end)`. A box whose size runs past `end`
    /// stops the walk (earlier boxes are returned).
    private static func boxes(
        _ r: SourceReader, from start: Int, to end: Int, until wanted: String? = nil
    ) throws(AudioCodecError) -> [Box] {
        var out: [Box] = []
        var pos = start
        let end = min(end, r.length)
        var visited = 0
        while end - pos >= 8, visited < maximumBoxesPerLevel {
            visited += 1
            let h = try r.bytes(at: pos, count: 8)
            let size32 = Bytes.u32be(h, 0)
            var headerLength = 8
            var size: Int
            if size32 == 1 {
                guard end - pos >= 16 else { break }
                let large = Bytes.u64be(try r.bytes(at: pos + 8, count: 8), 0)
                guard large <= UInt64(end - pos) else { break }
                size = Int(large)
                headerLength = 16
            } else if size32 == 0 {
                size = end - pos
            } else {
                size = size32
            }
            guard size >= headerLength, size <= end - pos else { break }
            let box = Box(type: Bytes.fourCC(h, 4), payload: pos + headerLength, end: pos + size)
            if let wanted {
                if box.type == wanted { return [box] }
            } else {
                out.append(box)
            }
            pos += size
        }
        return out
    }

    private static func child(_ r: SourceReader, _ type: String, in parent: Box) throws(AudioCodecError) -> Box? {
        try boxes(r, from: parent.payload, to: parent.end, until: type).first
    }

    /// True when the first bytes look like an ISO BMFF file: an "ftyp" box,
    /// or (older QuickTime-style files) another top-level box with a sane size.
    static func matches(_ prefix: [UInt8]) -> Bool {
        guard prefix.count >= 8 else { return false }
        if Bytes.matches(prefix, at: 4, "ftyp") { return true }
        let size = Bytes.u32be(prefix, 0)
        return (size == 1 || size >= 8) && ["moov", "wide", "free", "skip", "mdat"].contains(Bytes.fourCC(prefix, 4))
    }

    static func read(_ r: SourceReader) throws(AudioCodecError) -> AudioTags {
        var tags = AudioTags()
        var keyed = KeyedTags()
        var picker = ArtworkPicker()
        var gnre: String?
        try attempt { () throws(AudioCodecError) in
            guard let moov = try boxes(r, from: 0, to: r.length, until: "moov").first else { return }
            var meta: Box?
            if let udta = try child(r, "udta", in: moov) { meta = try child(r, "meta", in: udta) }
            if meta == nil { meta = try child(r, "meta", in: moov) }
            guard let meta, meta.size >= 12 else { return }
            // meta is a full box (4 bytes version/flags) except in some
            // QuickTime files, where a child box header starts right away.
            let probe = try r.bytes(at: meta.payload, count: 12)
            let childrenStart = Bytes.matches(probe, at: 4, "hdlr") || Bytes.matches(probe, at: 4, "ilst")
                ? meta.payload : meta.payload + 4
            let metaChildren = Box(type: "meta", payload: childrenStart, end: meta.end)
            guard let ilst = try child(r, "ilst", in: metaChildren) else { return }
            for item in try boxes(r, from: ilst.payload, to: ilst.end) {
                guard let limit = itemLimit(item.type), item.size <= limit else { continue }
                let payload = try r.bytes(at: item.payload, count: item.size)
                handle(item.type, payload, tags: &tags, keyed: &keyed, picker: &picker, gnre: &gnre)
            }
        }
        if tags.genre == nil { tags.genre = gnre }
        tags.artwork = picker.best
        tags.fillMissing(from: keyed.tags())
        return tags
    }

    private static let textItems: Set<String> = ["©nam", "©ART", "aART", "©alb", "©gen", "©day", "©lyr"]

    private static func itemLimit(_ type: String) -> Int? {
        if textItems.contains(type) || type == "----" { return 4 * AudioCodecLimits.maximumTextBytes }
        switch type {
        case "trkn", "disk", "gnre": return 1_024
        case "covr": return maximumItemBytes
        default: return nil
        }
    }

    private struct DataAtom {
        let kind: Int
        let value: [UInt8]
    }

    /// Inner atoms of an item (data, mean, name), parsed in memory.
    private static func innerAtoms(_ payload: [UInt8]) -> [(type: String, body: [UInt8])] {
        var out: [(String, [UInt8])] = []
        var c = ByteCursor(payload)
        while c.remaining >= 8, out.count < 64 {
            guard let size32 = try? Int(c.u32be()), let type = try? c.bytes(4).copyBytes() else { break }
            var size = size32
            var header = 8
            if size32 == 1 {
                guard let large = try? c.u64be(), large <= UInt64(c.remaining + 16) else { break }
                size = Int(large)
                header = 16
            } else if size32 == 0 {
                size = c.remaining + 8
            }
            guard size >= header, let body = try? c.bytes(size - header) else { break }
            out.append((Bytes.fourCC(type, 0), body.copyBytes()))
        }
        return out
    }

    private static func dataAtoms(_ inner: [(type: String, body: [UInt8])]) -> [DataAtom] {
        inner.compactMap { atom in
            guard atom.type == "data", atom.body.count >= 8 else { return nil }
            let kind = Bytes.u32be(atom.body, 0) & 0x00FF_FFFF
            return DataAtom(kind: kind, value: Array(atom.body[8...]))
        }
    }

    private static func text(_ d: DataAtom) -> String? {
        switch d.kind {
        case 2: return Text.clean(Text.utf16(d.value, bigEndian: true))
        case 0, 1: return Text.clean(Text.utf8(d.value))
        default: return nil
        }
    }

    private static func handle(
        _ type: String, _ payload: [UInt8],
        tags t: inout AudioTags, keyed: inout KeyedTags, picker: inout ArtworkPicker, gnre: inout String?
    ) {
        let inner = innerAtoms(payload)
        let data = dataAtoms(inner)
        let texts = data.compactMap(text)
        switch type {
        case "©nam": if t.title == nil { t.title = Text.first(texts) }
        case "©ART": if t.artist == nil { t.artist = Text.joined(texts) }
        case "aART": if t.albumArtist == nil { t.albumArtist = Text.joined(texts) }
        case "©alb": if t.album == nil { t.album = Text.first(texts) }
        case "©gen": if t.genre == nil { t.genre = Text.joined(texts) }
        case "©day": if t.date == nil { t.date = Text.first(texts) }
        case "©lyr": if t.lyrics == nil { t.lyrics = Text.first(texts) }
        case "trkn", "disk":
            // value: reserved:16 number:16 total:16 [reserved:16]
            guard let d = data.first, d.value.count >= 4 else { return }
            let n = Int(d.value[2]) << 8 | Int(d.value[3])
            guard n > 0 else { return }
            if type == "trkn", t.trackNumber == nil { t.trackNumber = n }
            if type == "disk", t.discNumber == nil { t.discNumber = n }
        case "gnre":
            // ID3v1 genre index + 1.
            guard gnre == nil, let d = data.first, d.value.count >= 2 else { return }
            gnre = Genres.name((Int(d.value[0]) << 8 | Int(d.value[1])) - 1)
        case "covr":
            for d in data where !picker.hasFrontCover && picker.best == nil {
                picker.offer(type: nil, data: d.value)
            }
        case "----":
            // mean and name are full boxes: version/flags, then the string.
            guard let mean = inner.first(where: { $0.type == "mean" }), mean.body.count >= 4,
                  let name = inner.first(where: { $0.type == "name" }), name.body.count >= 4 else { return }
            guard Text.utf8(Array(mean.body[4...])).lowercased() == "com.apple.itunes" else { return }
            let key = Text.trim(Text.utf8(Array(name.body[4...])))
            guard !key.isEmpty else { return }
            for v in texts { keyed.add(key, v) }
        default:
            return
        }
    }
}
