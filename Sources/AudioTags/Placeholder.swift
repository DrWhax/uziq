public import AudioCodecAPI

/// Tags read from an audio file. Every field is optional: a reader fills in
/// what the file has.
public struct AudioTags: Sendable, Equatable, Codable {
    public var title: String?
    public var artist: String?
    public var albumArtist: String?
    public var album: String?
    public var genre: String?
    /// As written in the file: "2004", "2004-05-17", …
    public var date: String?
    public var trackNumber: Int?
    public var discNumber: Int?
    public var lyrics: String?
    public var musicBrainzTrackID: String?
    public var musicBrainzAlbumID: String?
    public var replayGainTrackDB: Double?
    public var replayGainAlbumDB: Double?
    /// The front cover if the file marks one, otherwise the first picture.
    /// Raw image bytes (JPEG, PNG, …): only the artwork worker may decode them.
    public var artwork: [UInt8]?

    public init() {}
}

/// Placeholder; replaced by the tag reader implementation.
public enum AudioTagReader {
    public static func read(from source: any ByteSource) throws(AudioCodecError) -> AudioTags {
        AudioTags()
    }
}
