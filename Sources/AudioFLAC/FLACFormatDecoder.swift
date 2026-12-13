public import AudioCodecAPI

/// FLAC (RFC 9639): recognises FLAC files and opens decoders for them.
///
/// The decoder streams the file through a bounded window, decodes every
/// subframe type (CONSTANT, VERBATIM, FIXED, LPC up to order 32, wasted bits,
/// Rice and Rice2 residuals with escapes) for 4–32-bit audio with up to 8
/// channels, outputs Float samples scaled by 1 / 2^(bitsPerSample − 1), seeks
/// sample-accurately (seek table, else bisection on frame headers), and
/// conceals damaged frames with silence.
public enum FLACFormatDecoder: AudioFormatDecoder {
    /// True for "fLaC", or an ID3v2 tag followed by "fLaC" within the prefix.
    /// (A longer ID3v2 tag hides the marker from a 64-byte prefix; use
    /// `matches(source:)`, which looks past it, when the file is at hand.)
    public static func matches(prefix: [UInt8]) -> Bool {
        var offset = 0
        for _ in 0...FLACPreamble.maximumID3Tags {
            guard prefix.count - offset >= 4 else { return false }
            if Array(prefix[offset..<(offset + 4)]) == FLACPreamble.marker { return true }
            let head = Array(prefix[offset..<min(prefix.count, offset + 10)])
            guard let size = FLACPreamble.id3v2TagSize(head), size < prefix.count - offset else { return false }
            offset += size
        }
        return false
    }

    /// True when the file starts with "fLaC", after any ID3v2 tags.
    public static func matches(source: any ByteSource) -> Bool {
        var window = ByteWindow(source: source, readSize: 64)
        return (try? FLACPreamble.markerOffset(&window)) != nil
    }

    public static func open(_ source: any ByteSource) throws(AudioCodecError) -> any AudioDecoder {
        try FLACDecoder(source: source)
    }
}
