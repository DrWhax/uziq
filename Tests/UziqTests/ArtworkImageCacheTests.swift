import AppKit
import XCTest
@testable import Uziq
@testable import UziqArtworkService
import UziqArtworkProtocol

/// Runs the worker's code in-process, through the same protocol the app uses
/// over XPC.
@MainActor
final class ArtworkImageCacheTests: XCTestCase {
    private func makeCache() -> ArtworkImageCache {
        ArtworkImageCache(worker: ArtworkWorker(localService: ArtworkService()))
    }

    private func png(width: Int, height: Int, fill: CGColor? = nil) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        if let fill {
            context.setFillColor(fill)
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        let original = try XCTUnwrap(context.makeImage())
        return try XCTUnwrap(NSBitmapImageRep(cgImage: original).representation(using: .png, properties: [:]))
    }

    func testNonSquareArtworkRetainsEnoughPixelsForAspectFill() async throws {
        let cache = makeCache()
        for (width, height) in [(1024, 256), (256, 1024)] {
            let data = try png(width: width, height: height)
            let size = CGSize(width: 46, height: 46)
            let maximum = ArtworkImageCache.pixelSize(for: size, scale: 2)
            let image = await cache.image(for: data, maximumPixelSize: maximum, filling: size)
            let pixels = try XCTUnwrap(image?.cgImage(forProposedRect: nil, context: nil, hints: nil))
            XCTAssertGreaterThanOrEqual(min(pixels.width, pixels.height), 92)
            XCTAssertEqual(max(pixels.width, pixels.height), 384)
            let request = ArtworkImageCache.Request(data: data, maximumPixelSize: maximum, filling: size)
            XCTAssertTrue(image === cache.cachedImage(for: request))

            let matchingShape = CGSize(width: width, height: height)
            let uncropped = await cache.image(for: data, maximumPixelSize: maximum, filling: matchingShape)
            let uncroppedPixels = try XCTUnwrap(uncropped?.cgImage(forProposedRect: nil, context: nil, hints: nil))
            XCTAssertEqual(max(uncroppedPixels.width, uncroppedPixels.height), 96)
        }
    }

    func testRowThumbnailsUseSmallerAllocationsWithoutShrinkingLargeArtwork() async throws {
        let data = try png(width: 1024, height: 1024, fill: CGColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
        let cache = makeCache()
        let rowSize = ArtworkImageCache.pixelSize(for: CGSize(width: 46, height: 46), scale: 2)
        let row = await cache.image(for: data, maximumPixelSize: rowSize)
        let large = await cache.image(for: data, maximumPixelSize: 768)
        let rowPixels = try XCTUnwrap(row?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let largePixels = try XCTUnwrap(large?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        XCTAssertEqual(rowPixels.width, 96)
        XCTAssertEqual(largePixels.width, 768)
        XCTAssertLessThan(rowPixels.bytesPerRow * rowPixels.height, largePixels.bytesPerRow * largePixels.height / 32)
        let again = await cache.image(for: data, maximumPixelSize: rowSize)
        XCTAssertTrue(row === again)
        XCTAssertFalse(row === large)
        XCTAssertEqual(ArtworkImageCache.pixelSize(for: CGSize(width: 180, height: 180), scale: 2), 384)
    }

    func testDecodedPixelsKeepTheirColor() async throws {
        let data = try png(width: 64, height: 64, fill: CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        let decoded = await ArtworkWorker(localService: ArtworkService()).decode(data, maximumPixelSize: 32)
        let image = try XCTUnwrap(decoded)
        let pixels = try XCTUnwrap(image.dataProvider?.data as Data?)
        // BGRA in memory: blue, green, red, alpha.
        XCTAssertLessThan(pixels[0], 10)
        XCTAssertLessThan(pixels[1], 10)
        XCTAssertGreaterThan(pixels[2], 245)
        XCTAssertEqual(pixels[3], 255)
    }

    func testInvalidImageFailsOnceAndIsNotRetried() async throws {
        let counting = CountingService()
        let cache = ArtworkImageCache(worker: ArtworkWorker(localService: counting))
        let junk = Data(repeating: 0x42, count: 512)
        let first = await cache.image(for: junk, maximumPixelSize: 96)
        let second = await cache.image(for: junk, maximumPixelSize: 160)
        XCTAssertNil(first)
        XCTAssertNil(second)
        XCTAssertEqual(counting.decodeCount, 1)
    }

    func testRendererRejectsOversizedSourcesBeforeDecoding() throws {
        // A PNG header claiming 20000 x 20000 pixels (400 MP), far above the limit.
        var header = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52])
        header.append(contentsOf: [0x00, 0x00, 0x4E, 0x20, 0x00, 0x00, 0x4E, 0x20, 8, 6, 0, 0, 0])
        header.append(contentsOf: [0, 0, 0, 0])
        XCTAssertNil(ArtworkRenderer.decode(header, maximumPixelSize: 96, aspectRatio: 0))
        XCTAssertNil(ArtworkRenderer.decode(Data(), maximumPixelSize: 96, aspectRatio: 0))
    }

    func testJPEGReencodeLimitsSizeAndProducesJPEG() async throws {
        let data = try png(width: 3000, height: 1500, fill: CGColor(red: 0.1, green: 0.5, blue: 0.3, alpha: 1))
        let encoded = await ArtworkWorker(localService: ArtworkService()).jpeg(from: data, maximumPixelSize: 1_400)
        let jpeg = try XCTUnwrap(encoded)
        XCTAssertEqual(Array(jpeg.prefix(3)), [0xFF, 0xD8, 0xFF])
        let reopened = await ArtworkWorker(localService: ArtworkService()).decode(jpeg, maximumPixelSize: 2_048)
        let image = try XCTUnwrap(reopened)
        XCTAssertEqual(image.width, 1_400)
        XCTAssertEqual(image.height, 700)
    }

    func testAppRejectsInconsistentBitmapsFromTheWorker() {
        let pixels = Data(count: 16 * 16 * 4)
        XCTAssertNotNil(ArtworkWorker.image(width: 16, height: 16, bytesPerRow: 64, pixels: pixels))
        XCTAssertNil(ArtworkWorker.image(width: 16, height: 17, bytesPerRow: 64, pixels: pixels))
        XCTAssertNil(ArtworkWorker.image(width: 16, height: 16, bytesPerRow: 32, pixels: pixels))
        XCTAssertNil(ArtworkWorker.image(width: 0, height: 16, bytesPerRow: 64, pixels: pixels))
        XCTAssertNil(ArtworkWorker.image(width: 4_096, height: 1, bytesPerRow: 16_384, pixels: Data(count: 16_384)))
        XCTAssertNil(ArtworkWorker.image(width: 16, height: 16, bytesPerRow: 64, pixels: nil))
    }

    func testWorkerFetchRefusesNonHTTPURLs() async throws {
        let worker = ArtworkWorker(localService: ArtworkService())
        let result = await worker.fetch(try XCTUnwrap(URL(string: "file:///etc/hosts")))
        XCTAssertNil(result.data)
        XCTAssertEqual(result.statusCode, 0)
    }
}

private final class CountingService: NSObject, ArtworkServiceProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var decodes = 0
    private let real = ArtworkService()
    var decodeCount: Int { lock.withLock { decodes } }

    func fetch(_ url: URL, headers: [String: String], reply: @escaping (Data?, Int) -> Void) {
        real.fetch(url, headers: headers, reply: reply)
    }

    func decode(_ data: Data, maximumPixelSize: Int, aspectRatio: Double, reply: @escaping (Int, Int, Int, Data?) -> Void) {
        lock.withLock { decodes += 1 }
        real.decode(data, maximumPixelSize: maximumPixelSize, aspectRatio: aspectRatio, reply: reply)
    }

    func jpeg(from data: Data, maximumPixelSize: Int, reply: @escaping (Data?) -> Void) {
        real.jpeg(from: data, maximumPixelSize: maximumPixelSize, reply: reply)
    }
}
