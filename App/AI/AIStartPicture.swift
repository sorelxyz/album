import CoreImage
import Foundation
import ImageIO
import RollAI
import RollCore
import RollIngest

/// The picture that an AI edit starts from: what the photo page shows, at full size. The recipe and the crop are in it.
///
/// It keeps wide colours: Display P3 for a RAW file and for a photo with more colours than sRGB, else sRGB.
enum AIStartPicture {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// Throws `AIEditError.unreadablePicture` when the file is no picture.
    @concurrent
    static func load(url: URL, recipe: EditRecipe) async throws -> CGImage {
        guard let source = try? EditRenderSource(url: url) else { throw AIEditError.unreadablePicture }
        try Task.checkCancellation()
        let image = source.image(recipe: recipe, maxPixel: nil)
        guard !image.extent.isEmpty, !image.extent.isInfinite else { throw AIEditError.unreadablePicture }
        // Whole pixels, as in "Save as JPG": a RAW decoder can return fractional extents.
        let origin = CGPoint(x: image.extent.minX.rounded(.down), y: image.extent.minY.rounded(.down))
        let extent = CGRect(
            origin: origin, size: PhotoExporter.pixelSize(sourceSize: source.size, recipe: recipe, longEdge: nil))
        let name = source.isRAW || isWide(url) ? CGColorSpace.displayP3 : CGColorSpace.sRGB
        guard let picture = context.createCGImage(
            image.clampedToExtent(), from: extent, format: .RGBA8, colorSpace: CGColorSpace(name: name)!)
        else { throw AIEditError.unreadablePicture }
        return picture
    }

    /// The photo has more colours than sRGB. Only the header is read.
    private static func isWide(_ url: URL) -> Bool {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              let image = CGImageSourceCreateImageAtIndex(source, 0, options)
        else { return false }
        return image.colorSpace?.isWideGamutRGB == true
    }
}
