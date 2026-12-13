import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import UziqArtworkProtocol

/// All image parsing in Uziq happens here, inside the sandboxed worker.
enum ArtworkRenderer {
    struct Bitmap: Equatable {
        let width: Int
        let height: Int
        let bytesPerRow: Int
        let pixels: Data
    }

    static func decode(_ data: Data, maximumPixelSize: Int, aspectRatio: Double) -> Bitmap? {
        let maximum = min(max(1, maximumPixelSize), ArtworkServiceLimits.maximumBitmapSide)
        guard let (source, width, height) = checkedSource(for: data) else { return nil }
        var decodeSize = maximum
        if aspectRatio.isFinite, aspectRatio > 0 {
            // Keep enough pixels on the short edge to aspect-fill the frame,
            // without going over the 768-pixel quality ceiling.
            let targetWidth = Double(maximum) * min(1, aspectRatio)
            let targetHeight = Double(maximum) / max(1, aspectRatio)
            let fillScale = max(targetWidth / width, targetHeight / height)
            decodeSize = Int(min(Double(max(768, maximum)), ceil(max(width, height) * fillScale)))
            decodeSize = min(max(1, decodeSize), ArtworkServiceLimits.maximumBitmapSide)
        }
        guard let image = thumbnail(from: source, maximumPixelSize: decodeSize) else { return nil }
        return bitmap(from: image)
    }

    static func jpeg(from data: Data, maximumPixelSize: Int) -> Data? {
        let maximum = min(max(1, maximumPixelSize), ArtworkServiceLimits.maximumBitmapSide)
        guard let (source, _, _) = checkedSource(for: data),
              let image = thumbnail(from: source, maximumPixelSize: maximum),
              let bitmap = bitmap(from: image),
              let flattened = cgImage(from: bitmap) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, flattened, [
            kCGImageDestinationLossyCompressionQuality: 0.9
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    /// Opens the image and checks its size before any pixels are decoded.
    /// Returns the source and its displayed width and height (orientation applied).
    private static func checkedSource(for data: Data) -> (CGImageSource, Double, Double)? {
        guard !data.isEmpty, data.count <= ArtworkServiceLimits.maximumInputBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [
                kCGImageSourceShouldCache: false
              ] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let widthNumber = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let heightNumber = properties[kCGImagePropertyPixelHeight] as? NSNumber else { return nil }
        var width = widthNumber.doubleValue
        var height = heightNumber.doubleValue
        guard width >= 1, height >= 1,
              width * height <= Double(ArtworkServiceLimits.maximumSourcePixels) else { return nil }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        if (5...8).contains(orientation) { swap(&width, &height) }
        return (source, width, height)
    }

    private static func thumbnail(from source: CGImageSource, maximumPixelSize: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    /// Draws the image into a fixed-format sRGB bitmap.
    private static func bitmap(from image: CGImage) -> Bitmap? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0,
              width <= ArtworkServiceLimits.maximumBitmapSide,
              height <= ArtworkServiceLimits.maximumBitmapSide,
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bytesPerRow = width * 4
        var pixels = Data(count: bytesPerRow * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: space,
                bitmapInfo: bitmapInfo
            ) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        return Bitmap(width: width, height: height, bytesPerRow: bytesPerRow, pixels: pixels)
    }

    static func cgImage(from bitmap: Bitmap) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: bitmap.pixels as CFData) else { return nil }
        return CGImage(
            width: bitmap.width, height: bitmap.height,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bitmap.bytesPerRow,
            space: space, bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }
}
