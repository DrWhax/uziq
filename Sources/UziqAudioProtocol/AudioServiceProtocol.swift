import Foundation

/// The interface of the sandboxed audio worker (`AudioService.xpc`).
///
/// The app never parses audio files itself. It opens a file it may read and
/// passes the open file handle; the worker, which runs in the App Sandbox
/// without network or file access, decodes it and returns raw PCM, tags or a
/// waveform.
@objc public protocol AudioServiceProtocol {
    /// Opens a decoding session for `file`. Replies with a session number and
    /// a JSON-encoded `AudioStreamDescription`, or an error message.
    /// `fileExtension` is only a hint for the fallback decoder.
    func open(
        _ file: FileHandle,
        fileExtension: String,
        reply: @escaping (_ session: Int, _ description: Data?, _ error: String?) -> Void
    )

    /// Decodes up to `maxFrames` frames starting at `fromFrame`. Replies with
    /// planar Float32 samples (all frames of channel 0, then channel 1, …),
    /// the frame count, whether the stream ended, or an error message.
    func read(
        session: Int,
        fromFrame: Int64,
        maxFrames: Int,
        reply: @escaping (_ pcm: Data?, _ frames: Int, _ endOfStream: Bool, _ error: String?) -> Void
    )

    func close(session: Int)

    /// Reads tags, embedded artwork and stream details. Replies with a
    /// JSON-encoded `AudioFileMetadata`, or an error message.
    func metadata(
        _ file: FileHandle,
        fileExtension: String,
        reply: @escaping (_ metadata: Data?, _ error: String?) -> Void
    )

    /// Decodes the whole file and replies with `buckets` peak levels in
    /// [0, 1] as Float32 values, or nil.
    func waveform(
        _ file: FileHandle,
        fileExtension: String,
        buckets: Int,
        reply: @escaping (_ peaks: Data?) -> Void
    )
}

public enum AudioServiceLimits {
    public static let serviceName = "com.crambledeggs.uziq.AudioService"
    public static let maximumChannels = 8
    public static let maximumFramesPerRead = 262_144
    public static let maximumWaveformBuckets = 4_096
    public static let maximumOpenSessions = 8
}

public struct AudioStreamDescription: Codable, Sendable, Equatable {
    public var codec: String
    public var sampleRate: Double
    public var channels: Int
    public var bitsPerSample: Int?
    /// Presentation length in frames, when known.
    public var totalFrames: Int64?
    public var bitrate: Int?
    /// Which decoder handles the file: "uziq" (memory-safe Swift) or "apple".
    public var decoder: String

    public init(
        codec: String,
        sampleRate: Double,
        channels: Int,
        bitsPerSample: Int?,
        totalFrames: Int64?,
        bitrate: Int?,
        decoder: String
    ) {
        self.codec = codec
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitsPerSample = bitsPerSample
        self.totalFrames = totalFrames
        self.bitrate = bitrate
        self.decoder = decoder
    }
}

public struct AudioFileMetadata: Codable, Sendable, Equatable {
    public var stream: AudioStreamDescription?
    public var title: String?
    public var artist: String?
    public var albumArtist: String?
    public var album: String?
    public var genre: String?
    public var date: String?
    public var trackNumber: Int?
    public var discNumber: Int?
    public var lyrics: String?
    public var musicBrainzTrackID: String?
    public var musicBrainzAlbumID: String?
    public var replayGainTrackDB: Double?
    public var replayGainAlbumDB: Double?
    /// Raw embedded picture bytes; only the artwork worker decodes them.
    public var artwork: Data?

    public init() {}
}
