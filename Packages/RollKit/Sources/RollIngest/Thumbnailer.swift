import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import RollCore
import UniformTypeIdentifiers

/// Thumbnail sizes. The raw value is the maximum pixel size of the long edge.
public enum ThumbTier: Int, CaseIterable, Sendable {
    case small = 256
    case medium = 512
    case large = 1024
    case preview = 2560
}

public enum ThumbnailerError: Error, Sendable, Equatable {
    case unreadableImage(path: String)
    case encodingFailed
}

/// Makes JPEG thumbnails. Unedited RAW files use the embedded preview and are never fully decoded
/// (edited photos are rendered through their recipe);
/// videos use a poster frame at min(1 s, 10 % of the duration).
public enum Thumbnailer {
    public static let jpegQuality = 0.8

    /// `recipe`: a photo with a non-identity edit recipe is rendered through `EditRenderer`; nil or an
    /// identity recipe keeps the unedited path above (the RAW's embedded preview).
    public static func thumbnails(
        for url: URL, kind: MediaKind, tiers: [ThumbTier], recipe: EditRecipe? = nil
    ) async throws -> [ThumbTier: Data] {
        guard let largest = tiers.max(by: { $0.rawValue < $1.rawValue }) else { return [:] }
        let base: CGImage
        switch kind {
        case .photo:
            if let recipe, !recipe.isIdentity {
                base = try editedImage(url, recipe: recipe, maxPixelSize: largest.rawValue)
            } else {
                base = try photoImage(url, maxPixelSize: largest.rawValue)
            }
        case .video: base = try await posterFrame(url, maxPixelSize: largest.rawValue)
        }
        var result: [ThumbTier: Data] = [:]
        for tier in Set(tiers) {
            let image = try scaled(base, maxPixelSize: tier.rawValue)
            result[tier] = try jpegData(image)
        }
        return result
    }

    // MARK: - Sources

    /// RAW: the embedded preview only (`FromImageIfAbsent=false`), then `true` as the last resort.
    /// Other formats: decoded with subsampling, because their embedded EXIF thumbnail is tiny.
    static func photoImage(_ url: URL, maxPixelSize: Int) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { throw ThumbnailerError.unreadableImage(path: url.path) }
        let isRaw = (CGImageSourceGetType(source) as String?)
            .flatMap(UTType.init)?.conforms(to: .rawImage) ?? false

        func thumbnail(fromImageIfAbsent: Bool, always: Bool) -> CGImage? {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: fromImageIfAbsent,
                kCGImageSourceCreateThumbnailFromImageAlways: always,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
            ]
            return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        }

        let image = isRaw
            ? thumbnail(fromImageIfAbsent: false, always: false) ?? thumbnail(fromImageIfAbsent: true, always: false)
            : thumbnail(fromImageIfAbsent: true, always: true)
        guard let image else { throw ThumbnailerError.unreadableImage(path: url.path) }
        return image
    }

    /// The photo rendered with `recipe` (see `EditRenderer`), in sRGB.
    static func editedImage(_ url: URL, recipe: EditRecipe, maxPixelSize: Int) throws -> CGImage {
        let image = try EditRenderer.render(url: url, recipe: recipe, maxPixel: maxPixelSize)
        let extent = image.extent.integral
        guard !extent.isEmpty, !extent.isInfinite,
              let cgImage = renderContext.createCGImage(
                image, from: extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        else { throw ThumbnailerError.unreadableImage(path: url.path) }
        return cgImage
    }

    /// Shared by every edited thumbnail (a `CIContext` is thread-safe and costly to make).
    static let renderContext = CIContext(options: [.cacheIntermediates: false])

    static func posterFrame(_ url: URL, maxPixelSize: Int) async throws -> CGImage {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let seconds = duration.isNumeric ? duration.seconds : 0
        let at = CMTime(seconds: min(1, seconds * 0.1), preferredTimescale: 600)

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        return try await generator.image(at: at).image
    }

    // MARK: - Scaling and encoding

    /// Returns `image` when it already fits, otherwise a high-quality downscale.
    static func scaled(_ image: CGImage, maxPixelSize: Int) throws -> CGImage {
        let longEdge = max(image.width, image.height)
        guard longEdge > maxPixelSize else { return image }
        let scale = Double(maxPixelSize) / Double(longEdge)
        let width = max(1, min(maxPixelSize, Int((Double(image.width) * scale).rounded())))
        let height = max(1, min(maxPixelSize, Int((Double(image.height) * scale).rounded())))

        func makeContext(_ space: CGColorSpace) -> CGContext? {
            CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        }
        // Keep the source colour space (for example Display P3) when an 8-bit RGB context supports it.
        let native = image.colorSpace.flatMap { $0.model == .rgb ? makeContext($0) : nil }
        guard let context = native ?? makeContext(CGColorSpace(name: CGColorSpace.sRGB)!)
        else { throw ThumbnailerError.encodingFailed }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let result = context.makeImage() else { throw ThumbnailerError.encodingFailed }
        return result
    }

    static func jpegData(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw ThumbnailerError.encodingFailed }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: jpegQuality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ThumbnailerError.encodingFailed }
        return data as Data
    }
}
