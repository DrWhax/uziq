import CoreGraphics
import Foundation
import UziqArtworkProtocol

/// Talks to the sandboxed artwork worker (`ArtworkService.xpc`).
///
/// Uziq does not parse image files in its own process. Downloads of image
/// URLs, decoding and re-encoding all run in the worker; the app only builds
/// a `CGImage` from the worker's fixed-format bitmap, which involves no parser.
/// If the worker fails or crashes on an image, that image shows no artwork and
/// the next request starts a fresh worker.
final class ArtworkWorker: @unchecked Sendable {
    static let shared = ArtworkWorker()

    private let lock = NSLock()
    private var connection: NSXPCConnection?
    /// In-process service for tests; nil means use the XPC worker.
    private let localService: ArtworkServiceProtocol?
    private let timeout: TimeInterval

    init(localService: ArtworkServiceProtocol? = nil, timeout: TimeInterval = 60) {
        self.localService = localService
        self.timeout = timeout
    }

    struct FetchResult: Sendable {
        let data: Data?
        let statusCode: Int
    }

    func fetch(_ url: URL, headers: [String: String] = [:]) async -> FetchResult {
        await call(fallback: FetchResult(data: nil, statusCode: 0)) { service, finish in
            service.fetch(url, headers: headers) { data, status in
                finish(FetchResult(data: data, statusCode: status))
            }
        }
    }

    /// Fetches an image URL and returns the body only for a 2xx response.
    func imageData(from url: URL, headers: [String: String] = [:]) async -> Data? {
        let result = await fetch(url, headers: headers)
        guard (200..<300).contains(result.statusCode), let data = result.data, !data.isEmpty else { return nil }
        return data
    }

    func decode(_ data: Data, maximumPixelSize: Int, aspectRatio: Double = 0) async -> CGImage? {
        guard !data.isEmpty, data.count <= ArtworkServiceLimits.maximumInputBytes else { return nil }
        return await call(fallback: nil) { service, finish in
            service.decode(data, maximumPixelSize: maximumPixelSize, aspectRatio: aspectRatio) { width, height, bytesPerRow, pixels in
                finish(Self.image(width: width, height: height, bytesPerRow: bytesPerRow, pixels: pixels))
            }
        }
    }

    func jpeg(from data: Data, maximumPixelSize: Int) async -> Data? {
        guard !data.isEmpty, data.count <= ArtworkServiceLimits.maximumInputBytes else { return nil }
        return await call(fallback: nil) { service, finish in
            service.jpeg(from: data, maximumPixelSize: maximumPixelSize) { finish($0) }
        }
    }

    /// Builds an image from the worker's bitmap after checking that the
    /// dimensions and buffer agree, so a misbehaving worker cannot make the
    /// app read outside the buffer.
    static func image(width: Int, height: Int, bytesPerRow: Int, pixels: Data?) -> CGImage? {
        let maximum = ArtworkServiceLimits.maximumBitmapSide
        guard let pixels,
              (1...maximum).contains(width), (1...maximum).contains(height),
              bytesPerRow >= width * 4, bytesPerRow <= width * 4 + 64,
              pixels.count >= bytesPerRow * height,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(
            width: width, height: height,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
            space: space,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    // MARK: - Connection

    private func call<Result: Sendable>(
        fallback: Result,
        _ body: @escaping (ArtworkServiceProtocol, @escaping @Sendable (Result) -> Void) -> Void
    ) async -> Result {
        await withCheckedContinuation { continuation in
            let once = ResumeOnce(continuation)
            let finish: @Sendable (Result) -> Void = { once.resume($0) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { once.resume(fallback) }

            if let localService {
                body(localService, finish)
                return
            }
            guard let proxy = remoteProxy(onError: { error in
                DiagnosticsLog.shared.record("artwork", "Artwork worker error: \(error.localizedDescription)")
                once.resume(fallback)
            }) else {
                once.resume(fallback)
                return
            }
            body(proxy, finish)
        }
    }

    private func remoteProxy(onError: @escaping @Sendable (Error) -> Void) -> ArtworkServiceProtocol? {
        lock.lock()
        defer { lock.unlock() }
        if connection == nil {
            let newConnection = NSXPCConnection(serviceName: ArtworkServiceLimits.serviceName)
            newConnection.remoteObjectInterface = NSXPCInterface(with: ArtworkServiceProtocol.self)
            newConnection.invalidationHandler = { [weak self, weak newConnection] in
                guard let self else { return }
                self.lock.lock()
                if self.connection === newConnection { self.connection = nil }
                self.lock.unlock()
            }
            newConnection.resume()
            connection = newConnection
        }
        return connection?.remoteObjectProxyWithErrorHandler { onError($0) } as? ArtworkServiceProtocol
    }
}

/// Resumes a continuation exactly once: from the reply, the error handler or
/// the timeout, whichever comes first.
private final class ResumeOnce<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?

    init(_ continuation: CheckedContinuation<Value, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: Value) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}
