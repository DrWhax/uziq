public import AudioCodecAPI

/// Reads tags from an audio file. The format is recognised from its first
/// bytes, never from a file name:
///
/// - FLAC: VORBIS_COMMENT and PICTURE blocks (a leading ID3v2 tag is skipped
///   and only fills fields the Vorbis comments lack).
/// - Ogg Vorbis, Opus, Speex and FLAC: the comment header.
/// - MP3/AAC with ID3v2.2–2.4 at the start; APEv2 and then ID3v1 at the end
///   fill fields the ID3v2 tag lacks.
/// - WAV (RIFF/RF64): an "id3 " chunk, with LIST/INFO for missing fields.
/// - AIFF/AIFC: an "ID3 " chunk, with NAME/AUTH for missing fields.
/// - MP4/M4A/M4B: moov/udta/meta/ilst.
///
/// Only headers and tag regions are read; every size from the file is
/// bounded by the file length and `AudioCodecLimits`. Damaged tags give the
/// fields read before the damage.
public enum AudioTagReader {
    /// Throws `.unsupported` for an empty or unrecognised file (unless it
    /// ends with an ID3v1/APEv2 tag) and `.io` when the source fails.
    public static func read(from source: any ByteSource) throws(AudioCodecError) -> AudioTags {
        let r = SourceReader(source)
        guard r.length > 0 else { throw .unsupported("empty file") }
        let prefix = try r.prefix(at: 0, count: 64)

        if Bytes.matches(prefix, at: 0, "fLaC") { return try FLACTags.read(r, at: 0) }
        if Bytes.matches(prefix, at: 0, "OggS") { return try OggTags.read(r) }
        if Bytes.matches(prefix, at: 0, "RIFF") || Bytes.matches(prefix, at: 0, "RF64"), Bytes.matches(prefix, at: 8, "WAVE") {
            return try ChunkTags.readRIFF(r)
        }
        if Bytes.matches(prefix, at: 0, "FORM"), Bytes.matches(prefix, at: 8, "AIFF") || Bytes.matches(prefix, at: 8, "AIFC") {
            return try ChunkTags.readAIFF(r)
        }
        if MP4Tags.matches(prefix) { return try MP4Tags.read(r) }
        if ID3v2.header(prefix) != nil { return try readAfterLeadingID3(r) }
        if prefix.count >= 2, prefix[0] == 0xFF, prefix[1] & 0xE0 == 0xE0 {
            // MPEG audio or ADTS without a leading tag.
            return try readTrailing(r) ?? AudioTags()
        }
        if let trailing = try readTrailing(r) { return trailing }
        throw .unsupported("unrecognised audio format")
    }

    private static let maximumLeadingTags = 4

    /// One or more ID3v2 tags at the start, then FLAC or MPEG/ADTS audio.
    private static func readAfterLeadingID3(_ r: SourceReader) throws(AudioCodecError) -> AudioTags {
        var id3 = AudioTags()
        var pos = 0
        for _ in 0..<maximumLeadingTags {
            guard let h = ID3v2.header(try r.prefix(at: pos, count: 10)) else { break }
            var tag = AudioTags()
            try attempt { () throws(AudioCodecError) in tag = try ID3v2.read(r, at: pos, end: r.length) }
            id3.fillMissing(from: tag)  // the first tag wins
            guard h.totalSize <= r.length - pos else { pos = r.length; break }
            pos += h.totalSize
        }
        if Bytes.matches(try r.prefix(at: pos, count: 4), at: 0, "fLaC") {
            var flac = try FLACTags.read(r, at: pos)
            flac.fillMissing(from: id3)
            return flac
        }
        if let trailing = try readTrailing(r) { id3.fillMissing(from: trailing) }
        return id3
    }

    /// APEv2 (preferred) and ID3v1 at the end of the file.
    private static func readTrailing(_ r: SourceReader) throws(AudioCodecError) -> AudioTags? {
        var v1: AudioTags?
        var ape: AudioTags?
        try attempt { () throws(AudioCodecError) in v1 = try ID3v1.read(r) }
        try attempt { () throws(AudioCodecError) in
            ape = try APEv2.read(r, footerEnd: r.length)
            if ape == nil, v1 != nil { ape = try APEv2.read(r, footerEnd: r.length - 128) }
        }
        guard ape != nil || v1 != nil else { return nil }
        var tags = ape ?? AudioTags()
        if let v1 { tags.fillMissing(from: v1) }
        return tags
    }
}
