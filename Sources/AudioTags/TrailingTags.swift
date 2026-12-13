import AudioCodecAPI
import CodecCore

// Tags at the end of a file: ID3v1/1.1 (the last 128 bytes) and APEv2
// (a 32-byte "APETAGEX" footer at the end or just before ID3v1).

enum ID3v1 {
    /// Tags from the last 128 bytes, or nil when there is no "TAG" block.
    static func read(_ r: SourceReader) throws(AudioCodecError) -> AudioTags? {
        guard r.length >= 128 else { return nil }
        let b = try r.bytes(at: r.length - 128, count: 128)
        guard Bytes.matches(b, at: 0, "TAG") else { return nil }
        func field(_ start: Int, _ length: Int) -> String? {
            let raw = b[start..<(start + length)]
            let text = raw.split(separator: 0, maxSplits: 1, omittingEmptySubsequences: false).first ?? raw
            return Text.clean(Text.latin1(Array(text)))
        }
        var t = AudioTags()
        t.title = field(3, 30)
        t.artist = field(33, 30)
        t.album = field(63, 30)
        t.date = field(93, 4)
        if b[125] == 0, b[126] != 0 { t.trackNumber = Int(b[126]) }  // ID3v1.1
        t.genre = Genres.name(Int(b[127]))
        return t
    }
}

enum APEv2 {
    private static let maximumItems = 1_024
    private static let maximumTagBytes = AudioCodecLimits.maximumArtworkBytes + 8 * AudioCodecLimits.maximumTextBytes

    /// Tags from an APEv2 tag whose footer ends at `footerEnd`, or nil when
    /// there is none.
    static func read(_ r: SourceReader, footerEnd: Int) throws(AudioCodecError) -> AudioTags? {
        guard footerEnd >= 32, footerEnd <= r.length else { return nil }
        let footer = try r.bytes(at: footerEnd - 32, count: 32)
        guard Bytes.matches(footer, at: 0, "APETAGEX") else { return nil }
        let size = Bytes.u32le(footer, 12)
        let itemCount = Bytes.u32le(footer, 16)
        guard size >= 32, size <= footerEnd else { throw .malformed("APEv2 tag size") }
        let items = try r.bytes(at: footerEnd - size, count: size - 32, limit: maximumTagBytes)

        var keyed = KeyedTags()
        var picker = ArtworkPicker()
        var c = ByteCursor(items)
        for _ in 0..<min(itemCount, maximumItems) {
            guard let valueSize = try? Int(c.u32le()), let flags = try? c.u32le() else { break }
            var key: [UInt8] = []
            while let b = c.peekU8(), b != 0, key.count < 256 {
                key.append(b)
                _ = try? c.u8()
            }
            guard (try? c.u8()) == 0, let value = try? c.bytes(valueSize) else { break }
            let name = Text.latin1(key).uppercased()
            let kind = (flags >> 1) & 3
            if kind == 1 {
                if name.hasPrefix("COVER ART") {
                    // "filename\0" then the image.
                    let bytes = value.copyBytes()
                    if let nul = bytes.firstIndex(of: 0) {
                        picker.offer(type: name == "COVER ART (FRONT)" ? 3 : nil, data: Array(bytes[(nul + 1)...]))
                    }
                }
            } else if kind == 0, value.count <= AudioCodecLimits.maximumTextBytes {
                for v in Text.splitNul8(value.copyBytes()) { keyed.add(name, Text.utf8(v)) }
            }
        }
        var t = keyed.tags()
        t.artwork = picker.best
        return t
    }
}
