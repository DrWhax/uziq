import Foundation
import UziqArtworkProtocol

/// The worker's exported object. Each request runs off the connection's
/// queue, so one slow image does not hold up the others.
final class ArtworkService: NSObject, ArtworkServiceProtocol, @unchecked Sendable {
    private let session: URLSession
    private let queue = DispatchQueue(label: "com.crambledeggs.uziq.ArtworkService.decode", attributes: .concurrent)
    /// Limits parallel decodes, so a grid of thumbnails cannot fill memory.
    private let decodeSlots = DispatchSemaphore(value: 4)

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.httpCookieStorage = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            configuration.httpMaximumConnectionsPerHost = 6
            configuration.timeoutIntervalForRequest = 30
            configuration.timeoutIntervalForResource = 60
            self.session = URLSession(configuration: configuration)
        }
    }

    func fetch(_ url: URL, headers: [String: String], reply: @escaping (Data?, Int) -> Void) {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            reply(nil, 0)
            return
        }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        session.dataTask(with: request) { data, response, _ in
            guard let response = response as? HTTPURLResponse else {
                reply(nil, 0)
                return
            }
            guard let data, data.count <= ArtworkServiceLimits.maximumInputBytes else {
                reply(nil, response.statusCode)
                return
            }
            reply(data, response.statusCode)
        }.resume()
    }

    func decode(
        _ data: Data,
        maximumPixelSize: Int,
        aspectRatio: Double,
        reply: @escaping (Int, Int, Int, Data?) -> Void
    ) {
        queue.async { [decodeSlots] in
            decodeSlots.wait()
            defer { decodeSlots.signal() }
            guard let bitmap = autoreleasepool(invoking: {
                ArtworkRenderer.decode(data, maximumPixelSize: maximumPixelSize, aspectRatio: aspectRatio)
            }) else {
                reply(0, 0, 0, nil)
                return
            }
            reply(bitmap.width, bitmap.height, bitmap.bytesPerRow, bitmap.pixels)
        }
    }

    func jpeg(from data: Data, maximumPixelSize: Int, reply: @escaping (Data?) -> Void) {
        queue.async { [decodeSlots] in
            decodeSlots.wait()
            defer { decodeSlots.signal() }
            reply(autoreleasepool { ArtworkRenderer.jpeg(from: data, maximumPixelSize: maximumPixelSize) })
        }
    }
}

final class ArtworkServiceDelegate: NSObject, NSXPCListenerDelegate {
    private let service = ArtworkService()

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = NSXPCInterface(with: ArtworkServiceProtocol.self)
        connection.exportedObject = service
        connection.resume()
        return true
    }
}

@main
enum ArtworkServiceMain {
    static func main() {
        let delegate = ArtworkServiceDelegate()
        let listener = NSXPCListener.service()
        listener.delegate = delegate
        listener.resume()
        // `resume()` on the service listener does not return.
    }
}
