import CoreGraphics
import CoreImage
import Foundation
import RollCore

extension Thumbnailer {
    public struct CopyThumbnails: Sendable {
        public var images: [ThumbTier: Data]
        /// False for an unedited RAW photo: its thumbnails come from the preview that the camera put in the original, and
        /// this is the decoder's picture instead. False too when the crop leaves fewer pixels of the copy than the
        /// largest thumbnail has. The original makes them again when it is there.
        public var isLikeOriginal: Bool

        public init(images: [ThumbTier: Data], isLikeOriginal: Bool) {
            self.images = images
            self.isLikeOriginal = isLikeOriginal
        }
    }

    /// The thumbnails of a photo from its editing copy. Nil when only the original shows this recipe as it is
    /// (`EditRenderSource.needsOriginal(for:)`).
    public static func thumbnails(
        editingCopy url: URL, tiers: [ThumbTier], recipe: EditRecipe? = nil
    ) throws -> CopyThumbnails? {
        let source = try EditRenderSource(editingCopy: url)
        let recipe = recipe ?? EditRecipe()
        guard !source.needsOriginal(for: recipe) else { return nil }
        guard let largest = tiers.max(by: { $0.rawValue < $1.rawValue }) else {
            return CopyThumbnails(images: [:], isLikeOriginal: true)
        }
        let image = source.image(recipe: recipe, maxPixel: largest.rawValue)
        let extent = image.extent.integral
        guard !extent.isEmpty, !extent.isInfinite,
              let base = renderContext.createCGImage(
                  image, from: extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        else { throw ThumbnailerError.unreadableImage(path: url.path) }
        var images: [ThumbTier: Data] = [:]
        for tier in Set(tiers) { images[tier] = try jpegData(scaled(base, maxPixelSize: tier.rawValue)) }
        let whole = recipe.outputSize(sourceSize: source.size)
        let wanted = min(CGFloat(largest.rawValue), max(whole.width, whole.height))
        // A few percent are not to be seen.
        let isSharp = max(extent.width, extent.height) * 1.05 >= wanted
        return CopyThumbnails(images: images, isLikeOriginal: isSharp && (!source.isRAW || !recipe.isIdentity))
    }
}
