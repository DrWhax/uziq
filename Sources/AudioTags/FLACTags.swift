import AudioCodecAPI

// FLAC: "fLaC" then metadata blocks (header: last:1 type:7 length:24be).
// Reads VORBIS_COMMENT (4) whole and only the header of each PICTURE (6)
// block; the chosen picture's data is read at the end. Stops at the last
// metadata block, so audio frames are never touched.

enum FLACTags {
    private static let maximumBlocks = 1_024

    private struct PictureRef {
        let type: Int
        let offset: Int
        let length: Int
    }

    /// Reads the tags of the FLAC stream starting at `start` (after any ID3v2
    /// tag). Damaged metadata ends the walk; what was read before is kept.
    static func read(_ r: SourceReader, at start: Int) throws(AudioCodecError) -> AudioTags {
        var comments: VorbisComment.Parsed?
        var pictures: [PictureRef] = []
        try attempt { () throws(AudioCodecError) in
            var c = SourceCursor(r, from: start, to: r.length)
            guard Bytes.matches(try c.bytes(4), at: 0, "fLaC") else { throw .unsupported("not FLAC") }
            for _ in 0..<maximumBlocks {
                let header = try c.bytes(4)
                let isLast = header[0] & 0x80 != 0
                let type = header[0] & 0x7F
                let length = Int(header[1]) << 16 | Int(header[2]) << 8 | Int(header[3])
                guard type != 127, length <= c.remaining else { throw .malformed("FLAC metadata block") }
                let blockStart = c.position
                if type == 4, comments == nil {
                    comments = VorbisComment.parse(try c.bytes(length))
                } else if type == 6, let ref = pictureRef(r, at: blockStart, length: length) {
                    pictures.append(ref)
                }
                try c.seek(to: blockStart + length)
                if isLast { break }
            }
        }

        var picker = ArtworkPicker()
        let usable = pictures.filter { $0.length > 0 && $0.length <= AudioCodecLimits.maximumArtworkBytes }
        if let chosen = usable.first(where: { $0.type == 3 }) ?? usable.first {
            try attempt { () throws(AudioCodecError) in
                picker.offer(type: chosen.type, data: try r.bytes(at: chosen.offset, count: chosen.length))
            }
        }
        var tags = AudioTags()
        if let comments {
            tags = VorbisComment.tags(comments, picker: &picker)
        }
        tags.artwork = picker.best
        return tags
    }

    /// Reads a PICTURE block's header to find its type and data region.
    private static func pictureRef(_ r: SourceReader, at start: Int, length: Int) -> PictureRef? {
        var p = SourceCursor(r, from: start, to: start + length)
        do throws(AudioCodecError) {
            let type = try p.u32be()
            try p.skip(try p.u32be())
            try p.skip(try p.u32be())
            try p.skip(16)
            let dataLength = try p.u32be()
            guard dataLength <= p.remaining else { return nil }
            return PictureRef(type: type, offset: p.position, length: dataLength)
        } catch {
            return nil
        }
    }
}
