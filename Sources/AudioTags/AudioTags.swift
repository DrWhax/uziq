/// Tags read from an audio file. Every field is optional: a reader fills in
/// what the file has.
///
/// Text fields are trimmed of surrounding whitespace and NULs; an empty value
/// is nil. A text value longer than `AudioCodecLimits.maximumTextBytes` (UTF-8)
/// is dropped rather than truncated.
public struct AudioTags: Sendable, Equatable, Codable {
    public var title: String?
    /// Several artists in one tag (ID3v2.4 NUL-separated values, repeated
    /// Vorbis/APE fields) are joined with "; ".
    public var artist: String?
    /// Joined with "; " like `artist`.
    public var albumArtist: String?
    public var album: String?
    /// ID3v1 genre references ("(17)", "17", MP4 `gnre`) are resolved to
    /// names; several genres are joined with "; ".
    public var genre: String?
    /// As written in the file: "2004", "2004-05-17", …
    public var date: String?
    /// The number before any "/total"; 0 and unparsable values are nil.
    public var trackNumber: Int?
    public var discNumber: Int?
    public var lyrics: String?
    /// The MusicBrainz recording ID (what Picard writes as
    /// MUSICBRAINZ_TRACKID, the ID3 UFID "http://musicbrainz.org" and the MP4
    /// "MusicBrainz Track Id").
    public var musicBrainzTrackID: String?
    /// The MusicBrainz release ID.
    public var musicBrainzAlbumID: String?
    /// ReplayGain in dB ("-6.53 dB" → -6.53), clamped to ±30 like the app.
    public var replayGainTrackDB: Double?
    public var replayGainAlbumDB: Double?
    /// The front cover if the file marks one, otherwise the first picture.
    /// Raw image bytes (JPEG, PNG, …): only the artwork worker may decode them.
    public var artwork: [UInt8]?

    public init() {}

    /// True when no field is set.
    public var isEmpty: Bool { self == AudioTags() }

    /// Fills every field that is nil here with the value from `fallback`.
    public mutating func fillMissing(from fallback: AudioTags) {
        if title == nil { title = fallback.title }
        if artist == nil { artist = fallback.artist }
        if albumArtist == nil { albumArtist = fallback.albumArtist }
        if album == nil { album = fallback.album }
        if genre == nil { genre = fallback.genre }
        if date == nil { date = fallback.date }
        if trackNumber == nil { trackNumber = fallback.trackNumber }
        if discNumber == nil { discNumber = fallback.discNumber }
        if lyrics == nil { lyrics = fallback.lyrics }
        if musicBrainzTrackID == nil { musicBrainzTrackID = fallback.musicBrainzTrackID }
        if musicBrainzAlbumID == nil { musicBrainzAlbumID = fallback.musicBrainzAlbumID }
        if replayGainTrackDB == nil { replayGainTrackDB = fallback.replayGainTrackDB }
        if replayGainAlbumDB == nil { replayGainAlbumDB = fallback.replayGainAlbumDB }
        if artwork == nil { artwork = fallback.artwork }
    }
}
