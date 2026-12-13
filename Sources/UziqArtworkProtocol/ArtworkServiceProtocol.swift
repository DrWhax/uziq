import Foundation

/// The interface of the sandboxed artwork worker (`ArtworkService.xpc`).
///
/// The app never parses image files itself: untrusted image bytes go to the
/// worker, which runs in the App Sandbox with only outgoing network access.
/// What comes back is either raw bytes from a download (never parsed by the
/// app), a fixed-format bitmap, or a JPEG the worker encoded itself.
@objc public protocol ArtworkServiceProtocol {
    /// Downloads `url` (http or https only). Replies with the body and the
    /// HTTP status code, or nil and 0 when the request failed.
    func fetch(
        _ url: URL,
        headers: [String: String],
        reply: @escaping (Data?, Int) -> Void
    )

    /// Decodes an image into a 32-bit sRGB bitmap (premultiplied alpha first,
    /// little-endian, so BGRA in memory) whose longer side is at most
    /// `maximumPixelSize`. When `aspectRatio` is above 0, the bitmap keeps
    /// enough pixels to aspect-fill a frame of that width-to-height ratio.
    /// Replies with width, height, bytes per row and pixels, or nil.
    func decode(
        _ data: Data,
        maximumPixelSize: Int,
        aspectRatio: Double,
        reply: @escaping (Int, Int, Int, Data?) -> Void
    )

    /// Re-encodes an image as a JPEG whose longer side is at most
    /// `maximumPixelSize`, without any metadata from the original.
    func jpeg(
        from data: Data,
        maximumPixelSize: Int,
        reply: @escaping (Data?) -> Void
    )
}

public enum ArtworkServiceLimits {
    public static let serviceName = "com.crambledeggs.uziq.ArtworkService"
    /// Largest input the worker accepts, download or image bytes.
    public static let maximumInputBytes = 40 * 1_024 * 1_024
    /// Largest image, in source pixels, the worker agrees to decode.
    public static let maximumSourcePixels = 100_000_000
    /// Largest bitmap side the worker returns.
    public static let maximumBitmapSide = 2_048
}
