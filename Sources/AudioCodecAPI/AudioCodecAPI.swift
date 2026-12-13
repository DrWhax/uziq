// The interface every audio decoder and tag reader in Uziq implements.
//
// Decoders run only inside the sandboxed audio worker (UziqAudioService). They
// parse untrusted files, so the rules of SignalCodecs apply: no Apple media
// frameworks, no Foundation, no unsafe pointers (strict memory safety), and
// every read bounded by the input and by explicit limits.

/// Random access to the bytes of one file.
///
/// The worker implements this over the file descriptor the app passed it;
/// tests use `ArrayByteSource`. Not `Sendable`: one decoder owns one source.
public protocol ByteSource: AnyObject {
    /// Total length of the file in bytes.
    var length: Int { get }
    /// Returns `count` bytes starting at `offset`, or fewer when the file ends
    /// first. Returns an empty array at or past the end.
    func read(at offset: Int, count: Int) throws(AudioCodecError) -> [UInt8]
}

public final class ArrayByteSource: ByteSource {
    private let bytes: [UInt8]

    public init(_ bytes: [UInt8]) {
        self.bytes = bytes
    }

    public var length: Int { bytes.count }

    public func read(at offset: Int, count: Int) throws(AudioCodecError) -> [UInt8] {
        guard offset >= 0, count >= 0 else { throw .io("negative offset or count") }
        guard offset < bytes.count, count > 0 else { return [] }
        let end = offset + min(count, bytes.count - offset)
        return Array(bytes[offset..<end])
    }
}

public enum AudioCodecError: Error, Sendable, Equatable {
    /// Not this format, or a feature of it that is not supported.
    case unsupported(String)
    /// The data breaks the format's rules.
    case malformed(String)
    /// The byte source failed.
    case io(String)
    /// A value is above a limit (`AudioCodecLimits`).
    case limit(String)
}

public enum AudioCodecLimits {
    public static let maximumChannels = 8
    public static let sampleRates: ClosedRange<Int> = 8_000...384_000
    /// Largest file a decoder may read into memory at once (MP3, AAC/MP4).
    public static let maximumInMemoryBytes = 512 * 1_024 * 1_024
    /// Largest embedded picture a tag reader returns.
    public static let maximumArtworkBytes = 20 * 1_024 * 1_024
    /// Largest single text tag a tag reader returns, in bytes.
    public static let maximumTextBytes = 1_024 * 1_024
}

public struct AudioStreamInfo: Sendable, Equatable {
    /// Short codec name for display: "FLAC", "MP3", "AAC", "PCM", …
    public var codec: String
    public var sampleRate: Int
    public var channels: Int
    /// Bits per sample of the source, for lossless and PCM formats.
    public var bitsPerSample: Int?
    /// Presentation length in frames (encoder delay and padding removed),
    /// or nil when the stream does not say and it would need a full scan.
    public var totalFrames: Int64?
    /// Average bit rate in bits per second, when known.
    public var bitrate: Int?

    public init(
        codec: String,
        sampleRate: Int,
        channels: Int,
        bitsPerSample: Int? = nil,
        totalFrames: Int64? = nil,
        bitrate: Int? = nil
    ) {
        self.codec = codec
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitsPerSample = bitsPerSample
        self.totalFrames = totalFrames
        self.bitrate = bitrate
    }
}

/// A decoder for one open stream.
public protocol AudioDecoder: AnyObject {
    var info: AudioStreamInfo { get }

    /// Decodes the next frames, starting at the current position.
    ///
    /// Returns one array per channel (`info.channels` arrays of equal length),
    /// samples as Float in [-1, 1]. Returns at most `maxFrames` frames and may
    /// return fewer; returns empty arrays (or no arrays) only at the end of
    /// the stream. A damaged frame should be skipped or concealed rather than
    /// end playback, when the format allows it.
    func read(maxFrames: Int) throws(AudioCodecError) -> [[Float]]

    /// Moves the position so that the next `read` returns presentation frame
    /// `frame` first (sample-accurate). Frames past the end clamp to the end.
    func seek(toFrame frame: Int64) throws(AudioCodecError)
}

/// One supported format: recognises its files and opens decoders for them.
public protocol AudioFormatDecoder {
    /// True when the first bytes of a file (up to 64) look like this format.
    static func matches(prefix: [UInt8]) -> Bool
    static func open(_ source: any ByteSource) throws(AudioCodecError) -> any AudioDecoder
}
