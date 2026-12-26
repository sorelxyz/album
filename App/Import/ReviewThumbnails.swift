import CoreGraphics
import ImageIO
import RollEngine
import SwiftUI
import Synchronization

/// Card thumbnails from the engine (`reviewThumbnail`), decoded off the main thread and kept
/// in memory, with the image properties (EXIF) that the details panel shows. After an edit
/// (`itemWasEdited`) the engine makes the item's thumbnails from the edit, so they load again.
final class ReviewThumbnails: @unchecked Sendable {
    struct Properties: Sendable {
        var cameraModel: String?
        var lensModel: String?
        var focalLength: Double?
        var aperture: Double?
        var shutterSeconds: Double?
        var iso: Int?
        var pixelWidth: Int?
        var pixelHeight: Int?
    }

    private let engine: any RollEngineAPI
    private let cardID: String
    private let cache = NSCache<NSString, CGImage>()
    private let properties = NSCache<NSString, PropertiesBox>()
    /// How often each item was edited; part of the cache key.
    private let edits = Mutex<[String: Int]>([:])
    /// The same counts for SwiftUI.
    @MainActor let revisions = ReviewThumbnailRevisions()

    @MainActor
    init(engine: any RollEngineAPI, cardID: String) {
        self.engine = engine
        self.cardID = cardID
        cache.totalCostLimit = 384 * 1024 * 1024
    }

    func cachedImage(itemID: String, maxPixel: Int) -> CGImage? {
        for size in [maxPixel, 512, 2048] where size >= maxPixel {
            if let image = cache.object(forKey: key(itemID, size)) { return image }
        }
        return nil
    }

    @MainActor
    func itemWasEdited(_ itemID: String) {
        edits.withLock { $0[itemID, default: 0] += 1 }
        revisions.counts[itemID, default: 0] += 1
    }

    func image(itemID: String, maxPixel: Int) async -> CGImage? {
        if let cached = cachedImage(itemID: itemID, maxPixel: maxPixel) { return cached }
        // Read before the request: an edit during it must not cache the old picture as the new one.
        let key = key(itemID, maxPixel)
        guard let data = try? await engine.reviewThumbnail(cardID: cardID, itemID: itemID, maxPixel: maxPixel) else {
            return nil
        }
        let decoded = await Task.detached(priority: .userInitiated) { () -> (CGImage?, Properties) in
            Self.decode(data)
        }.value
        properties.setObject(PropertiesBox(decoded.1), forKey: itemID as NSString)
        guard let image = decoded.0 else { return nil }
        cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }

    /// The properties of the last decoded thumbnail of the item, if any.
    func properties(itemID: String) -> Properties? {
        properties.object(forKey: itemID as NSString)?.value
    }

    private func key(_ itemID: String, _ size: Int) -> NSString {
        "\(itemID)-\(edits.withLock { $0[itemID] ?? 0 })-\(size)" as NSString
    }

    private static func decode(_ data: Data) -> (CGImage?, Properties) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return (nil, Properties()) }
        let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        let all = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let exif = all[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = all[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let isos = exif[kCGImagePropertyExifISOSpeedRatings] as? [Int]
        let properties = Properties(
            cameraModel: tiff[kCGImagePropertyTIFFModel] as? String,
            lensModel: exif[kCGImagePropertyExifLensModel] as? String,
            focalLength: exif[kCGImagePropertyExifFocalLength] as? Double,
            aperture: exif[kCGImagePropertyExifFNumber] as? Double,
            shutterSeconds: exif[kCGImagePropertyExifExposureTime] as? Double,
            iso: isos?.first,
            pixelWidth: exif[kCGImagePropertyExifPixelXDimension] as? Int,
            pixelHeight: exif[kCGImagePropertyExifPixelYDimension] as? Int)
        return (image, properties)
    }

    private final class PropertiesBox {
        let value: Properties
        init(_ value: Properties) { self.value = value }
    }
}

/// Counts the edits of each card item, so its thumbnails on screen load again.
@MainActor
@Observable
final class ReviewThumbnailRevisions {
    var counts: [String: Int] = [:]
}

/// A card thumbnail that fills its frame (aspect fill), on a flat fill while it loads.
struct ReviewThumbnail: View {
    var itemID: String
    var maxPixel: Int
    var thumbnails: ReviewThumbnails

    @State private var image: CGImage?
    @State private var shownID: String?

    private struct LoadKey: Equatable {
        var itemID: String
        var revision: Int
    }

    var body: some View {
        Rectangle()
            .fill(Color.rollFill)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                }
            }
            .clipped()
            .task(id: LoadKey(itemID: itemID, revision: thumbnails.revisions.counts[itemID] ?? 0)) {
                let cached = thumbnails.cachedImage(itemID: itemID, maxPixel: maxPixel)
                // After an edit the old picture stays until the new one is there.
                if cached != nil || shownID != itemID { image = cached }
                shownID = itemID
                if cached == nil {
                    let loaded = await thumbnails.image(itemID: itemID, maxPixel: maxPixel)
                    if !Task.isCancelled, let loaded { image = loaded }
                }
            }
    }
}
