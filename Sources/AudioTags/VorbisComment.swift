import AudioCodecAPI
import CodecCore

// Vorbis comments (FLAC, Ogg Vorbis/Opus/FLAC/Speex) and FLAC picture blocks.
//
//   comment := vendor_length:32le vendor count:32le { length:32le "KEY=value" }*count
//   picture := type:32be mime_length:32be mime desc_length:32be desc
//              width:32be height:32be depth:32be colors:32be data_length:32be data

/// Collects the best picture: the first front cover (type 3), otherwise the
/// first picture. Pictures above the artwork limit are ignored.
struct ArtworkPicker {
    private(set) var best: [UInt8]?
    private(set) var hasFrontCover = false

    mutating func offer(type: Int?, data: [UInt8]) {
        guard !hasFrontCover, !data.isEmpty, data.count <= AudioCodecLimits.maximumArtworkBytes else { return }
        if type == 3 {
            best = data
            hasFrontCover = true
        } else if best == nil {
            best = data
        }
    }
}

enum VorbisComment {
    struct Parsed {
        var keyed = KeyedTags()
        /// Raw (base64) METADATA_BLOCK_PICTURE values, decoded only if needed.
        var encodedPictures: [ByteSlice] = []
        /// Raw (base64) COVERART values: legacy, plain image bytes.
        var encodedCoverArt: [ByteSlice] = []
    }

    /// Longest base64 picture accepted (artwork limit plus picture header).
    static let maximumEncodedPicture = (AudioCodecLimits.maximumArtworkBytes + 65_536) / 3 * 4 + 4

    /// Parses a comment block. A truncated block yields the comments before
    /// the damage.
    static func parse(_ bytes: [UInt8]) -> Parsed {
        var out = Parsed()
        var c = ByteCursor(bytes)
        do throws(ParseFailure) {
            let vendorLength = Int(try c.u32le("vendor_length"))
            try c.skip(vendorLength, "vendor")
            let count = Int(try c.u32le("comment_count"))
            // Each comment needs at least its 4-byte length.
            return parseComments(&c, count: min(count, c.remaining / 4), into: &out)
        } catch {
            return out
        }
    }

    private static func parseComments(_ c: inout ByteCursor, count: Int, into out: inout Parsed) -> Parsed {
        for _ in 0..<count {
            guard let length = try? c.u32le("comment_length"), let field = try? c.bytes(Int(length), "comment") else { break }
            add(field, to: &out)
        }
        return out
    }

    private static func add(_ field: ByteSlice, to out: inout Parsed) {
        var c = field.cursor()
        var key: [UInt8] = []
        // Keys are short ASCII; give up on a field without '=' in the first 256 bytes.
        while let b = c.peekU8(), b != UInt8(ascii: "="), key.count < 256 {
            key.append(b)
            _ = try? c.u8()
        }
        guard c.peekU8() == UInt8(ascii: "="), !key.isEmpty else { return }
        _ = try? c.u8()
        let value = c.rest()
        let name = Text.latin1(key).uppercased()
        switch name {
        case "METADATA_BLOCK_PICTURE":
            if value.count <= maximumEncodedPicture { out.encodedPictures.append(value) }
        case "COVERART":
            if value.count <= maximumEncodedPicture { out.encodedCoverArt.append(value) }
        default:
            guard value.count <= AudioCodecLimits.maximumTextBytes else { return }
            out.keyed.add(name, Text.utf8(value.copyBytes()))
        }
    }

    /// Tags from a parsed block, with artwork from METADATA_BLOCK_PICTURE
    /// (or legacy COVERART) offered to `picker`.
    static func tags(_ parsed: Parsed, picker: inout ArtworkPicker) -> AudioTags {
        for encoded in parsed.encodedPictures where !picker.hasFrontCover {
            if let block = Base64.decode(encoded), let picture = FLACPicture.parse(block) {
                picker.offer(type: picture.type, data: picture.data)
            }
        }
        if picker.best == nil {
            for encoded in parsed.encodedCoverArt where picker.best == nil {
                if let data = Base64.decode(encoded) { picker.offer(type: nil, data: data) }
            }
        }
        return parsed.keyed.tags()
    }
}

enum FLACPicture {
    /// Parses a whole picture block held in memory.
    static func parse(_ bytes: [UInt8]) -> (type: Int, data: [UInt8])? {
        var c = ByteCursor(bytes)
        do throws(ParseFailure) {
            let type = Int(try c.u32be("picture_type"))
            try c.skip(Int(try c.u32be("mime_length")), "mime")
            try c.skip(Int(try c.u32be("description_length")), "description")
            try c.skip(16, "dimensions")
            let length = Int(try c.u32be("data_length"))
            guard length <= AudioCodecLimits.maximumArtworkBytes else { return nil }
            return (type, try c.bytes(length, "data").copyBytes())
        } catch {
            return nil
        }
    }
}

enum Base64 {
    private static let table: [UInt8] = {
        var t = [UInt8](repeating: 0xFF, count: 256)
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
        for (i, ch) in alphabet.enumerated() { t[Int(ch)] = UInt8(i) }
        // URL-safe variants, seen in the wild.
        t[Int(UInt8(ascii: "-"))] = 62
        t[Int(UInt8(ascii: "_"))] = 63
        return t
    }()

    /// Decodes base64, skipping whitespace; stops at '='. Nil on any other
    /// character outside the alphabet.
    static func decode(_ slice: ByteSlice) -> [UInt8]? {
        var out: [UInt8] = []
        out.reserveCapacity(slice.count / 4 * 3 + 3)
        var acc: UInt32 = 0
        var bits = 0
        var bad = false
        var ended = false
        slice.forEachByte { ch in
            if bad || ended { return }
            if ch == UInt8(ascii: "=") { ended = true; return }
            if ch == 0x20 || ch == 0x0A || ch == 0x0D || ch == 0x09 { return }
            let v = table[Int(ch)]
            if v == 0xFF { bad = true; return }
            acc = (acc << 6 | UInt32(v)) & 0xFFFFFF
            bits += 6
            if bits >= 8 {
                bits -= 8
                out.append(UInt8(truncatingIfNeeded: acc >> UInt32(bits)))
            }
        }
        return bad ? nil : out
    }
}
