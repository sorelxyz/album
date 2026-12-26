import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
@testable import RollCore
@testable import RollIngest
import XCTest

/// Turn, straighten and crop in `EditRenderer`, on synthetic images (always run, no fixture).
final class CropRendererTests: XCTestCase {
    private let context = CIContext()
    private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    private let frame = CGSize(width: 6000, height: 4000)

    /// A 6000 × 4000 opaque image: a grey gradient with a red top-left quarter (Core Image's y is up).
    private func source(size: CGSize? = nil) -> EditRenderSource {
        let size = size ?? frame
        let gradient = CIFilter.linearGradient()
        gradient.point0 = .zero
        gradient.point1 = CGPoint(x: size.width, y: size.height)
        gradient.color0 = CIColor(red: 0.2, green: 0.2, blue: 0.2)
        gradient.color1 = CIColor(red: 0.8, green: 0.8, blue: 0.8)
        let red = CIImage(color: CIColor(red: 1, green: 0, blue: 0))
            .cropped(to: CGRect(x: 0, y: size.height / 2, width: size.width / 2, height: size.height / 2))
        let image = red.composited(over: gradient.outputImage!).cropped(to: CGRect(origin: .zero, size: size))
        return EditRenderSource(image: image)
    }

    /// RGBA8 pixels, rows from the top.
    private func pixels(_ image: CIImage) -> (width: Int, height: Int, data: [UInt8]) {
        let extent = image.extent.integral
        let width = Int(extent.width), height = Int(extent.height)
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        context.render(image, toBitmap: &buffer, rowBytes: width * 4, bounds: extent, format: .RGBA8, colorSpace: sRGB)
        return (width, height, buffer)
    }

    private func pixel(_ p: (width: Int, height: Int, data: [UInt8]), x: Int, yFromTop: Int) -> [UInt8] {
        // `render(toBitmap:)` writes the top row first.
        let index = (yFromTop * p.width + x) * 4
        return Array(p.data[index..<index + 4])
    }

    private func isRed(_ rgba: [UInt8]) -> Bool { rgba[0] > 200 && rgba[1] < 60 && rgba[2] < 60 }

    func testOneToOneCropGivesASquareOutput() {
        let source = source()
        var recipe = EditRecipe()
        recipe.crop.setAspect(.ratio(width: 1, height: 1), sourceSize: source.size)
        let full = source.image(recipe: recipe, maxPixel: nil)
        XCTAssertEqual(full.extent, CGRect(x: 0, y: 0, width: 4000, height: 4000))
        // The preview size limits the cropped long edge.
        let small = source.image(recipe: recipe, maxPixel: 300)
        XCTAssertEqual(small.extent, CGRect(x: 0, y: 0, width: 300, height: 300))
        XCTAssertEqual(source.outputSize(recipe: recipe), CGSize(width: 4000, height: 4000))
        XCTAssertEqual(source.outputSize(recipe: recipe, maxPixel: 300), CGSize(width: 300, height: 300))
    }

    func testQuarterTurnSwapsWidthAndHeight() {
        let source = source()
        var recipe = EditRecipe()
        recipe.crop.rotate(clockwise: true, sourceSize: source.size)
        let image = source.image(recipe: recipe, maxPixel: 600)
        XCTAssertEqual(image.extent, CGRect(x: 0, y: 0, width: 400, height: 600))
        // Rotate right: the red top-left quarter is now the top-right quarter.
        let p = pixels(image)
        XCTAssertTrue(isRed(pixel(p, x: 300, yFromTop: 100)), "\(pixel(p, x: 300, yFromTop: 100))")
        XCTAssertFalse(isRed(pixel(p, x: 100, yFromTop: 100)))
        XCTAssertFalse(isRed(pixel(p, x: 300, yFromTop: 500)))

        recipe.crop.rotate(clockwise: false, sourceSize: source.size)
        recipe.crop.rotate(clockwise: false, sourceSize: source.size)
        let left = pixels(source.image(recipe: recipe, maxPixel: 600))
        XCTAssertEqual(left.width, 400)
        // Rotate left: it is the bottom-left quarter.
        XCTAssertTrue(isRed(pixel(left, x: 100, yFromTop: 500)))
        XCTAssertFalse(isRed(pixel(left, x: 300, yFromTop: 100)))

        recipe.crop.rotate(clockwise: true, sourceSize: source.size)
        recipe.crop.rotate(clockwise: true, sourceSize: source.size)
        recipe.crop.rotate(clockwise: true, sourceSize: source.size)
        XCTAssertEqual(recipe.crop.quarterTurns, 2)
        let upsideDown = pixels(source.image(recipe: recipe, maxPixel: 600))
        XCTAssertEqual(upsideDown.width, 600)
        XCTAssertTrue(isRed(pixel(upsideDown, x: 500, yFromTop: 350)))
    }

    func testFlipMirrorsThePhotoAlsoWhenItIsTurned() {
        let source = source()
        var recipe = EditRecipe()
        recipe.crop.flip()
        let flipped = pixels(source.image(recipe: recipe, maxPixel: 600))
        XCTAssertEqual(flipped.width, 600)
        XCTAssertEqual(flipped.height, 400)
        // The red top-left quarter is now the top-right quarter.
        XCTAssertTrue(isRed(pixel(flipped, x: 450, yFromTop: 100)))
        XCTAssertFalse(isRed(pixel(flipped, x: 150, yFromTop: 100)))
        XCTAssertFalse(isRed(pixel(flipped, x: 450, yFromTop: 300)))

        // Turned right the red quarter is at the top right; mirrored on the screen it is at the top left.
        var turned = EditRecipe()
        turned.crop.rotate(clockwise: true, sourceSize: source.size)
        turned.crop.flip()
        let p = pixels(source.image(recipe: turned, maxPixel: 600))
        XCTAssertEqual(p.width, 400)
        XCTAssertTrue(isRed(pixel(p, x: 100, yFromTop: 100)))
        XCTAssertFalse(isRed(pixel(p, x: 300, yFromTop: 100)))
        XCTAssertFalse(isRed(pixel(p, x: 100, yFromTop: 500)))
    }

    func testStraightenNeverShowsEmptyCorners() {
        let source = source()
        for angle in [10.0, -10, 45] {
            var recipe = EditRecipe()
            recipe.crop.straighten(to: angle, base: .full, sourceSize: source.size)
            let fullSize = source.outputSize(recipe: recipe)
            XCTAssertLessThan(fullSize.width, 6000, "the crop shrinks inside the tilted photo")
            XCTAssertEqual(fullSize.width / fullSize.height, 1.5, accuracy: 0.001)
            let image = source.image(recipe: recipe, maxPixel: 400)
            let p = pixels(image)
            XCTAssertEqual(p.width, 400)
            XCTAssertEqual(Double(p.width) / Double(p.height), 1.5, accuracy: 0.02)
            for (x, y) in [(0, 0), (p.width - 1, 0), (0, p.height - 1), (p.width - 1, p.height - 1)] {
                XCTAssertEqual(pixel(p, x: x, yFromTop: y)[3], 255, "angle \(angle) corner \(x),\(y)")
            }
        }
    }

    /// The constrained crop and the rendered rotation agree: in the whole-frame render (transparent
    /// outside the tilted photo), every pixel just inside an off-centre crop is opaque.
    func testConstrainedCropMatchesTheRenderedRotation() {
        let source = source(size: CGSize(width: 600, height: 400))
        for angle in [12.0, -12] {
            var recipe = EditRecipe()
            recipe.crop.angle = angle
            recipe.crop.setPixelRect(CGRect(x: 0, y: 0, width: 300, height: 200), sourceSize: source.size)
            let rect = recipe.crop.pixelRect(sourceSize: source.size)
            XCTAssertLessThan(rect.minX, 150, "the crop stays near the top-left corner")
            let whole = pixels(source.image(recipe: recipe, maxPixel: nil, wholeFrame: true))
            XCTAssertEqual(whole.width, 600)
            XCTAssertEqual(whole.height, 400)
            // The frame corners are empty: the photo is tilted inside the frame.
            XCTAssertLessThan(pixel(whole, x: 0, yFromTop: 0)[3], 10)
            let inset = rect.insetBy(dx: 1.5, dy: 1.5)
            for (x, y) in [(inset.minX, inset.minY), (inset.maxX, inset.minY), (inset.minX, inset.maxY), (inset.maxX, inset.maxY)] {
                XCTAssertGreaterThan(pixel(whole, x: Int(x), yFromTop: Int(y))[3], 200, "angle \(angle) at \(x),\(y)")
            }
        }
    }

    func testDefaultsAndRevertGiveTheOriginalSize() {
        let source = source()
        XCTAssertEqual(source.image(recipe: EditRecipe(), maxPixel: nil).extent, CGRect(origin: .zero, size: frame))
        XCTAssertEqual(source.image(recipe: EditRecipe(), maxPixel: 600).extent, CGRect(x: 0, y: 0, width: 600, height: 400))

        var recipe = EditRecipe()
        recipe.crop.rotate(clockwise: true, sourceSize: frame)
        recipe.crop.straighten(to: 5, base: recipe.crop.rect, sourceSize: frame)
        recipe.crop.setAspect(.ratio(width: 16, height: 9), sourceSize: frame)
        XCTAssertNotEqual(source.image(recipe: recipe, maxPixel: 600).extent.size, CGSize(width: 600, height: 400))
        // Hidden (eye) or Before: the original size.
        XCTAssertEqual(source.image(recipe: recipe.applying(sectionsVisible: []), maxPixel: 600).extent.size, CGSize(width: 600, height: 400))
        recipe.reset(.crop)
        XCTAssertTrue(recipe.isIdentity)
        XCTAssertEqual(source.image(recipe: recipe, maxPixel: 600).extent.size, CGSize(width: 600, height: 400))
    }

    func testCroppedJPEGAndThumbnails() async throws {
        let directory = try makeTemporaryDirectory(self)
        let url = directory.appendingPathComponent("photo.jpg")
        let cg = try XCTUnwrap(context.createCGImage(source(size: CGSize(width: 600, height: 400)).image(recipe: EditRecipe(), maxPixel: nil), from: CGRect(x: 0, y: 0, width: 600, height: 400)))
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, cg, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        var recipe = EditRecipe()
        recipe.crop.setAspect(.ratio(width: 1, height: 1), sourceSize: CGSize(width: 600, height: 400))
        let full = try EditRenderer.render(url: url, recipe: recipe, maxPixel: nil)
        XCTAssertEqual(full.extent.size, CGSize(width: 400, height: 400))

        let thumbs = try await Thumbnailer.thumbnails(for: url, kind: .photo, tiers: [.small], recipe: recipe)
        let small = try XCTUnwrap(CIImage(data: try XCTUnwrap(thumbs[.small])))
        XCTAssertEqual(small.extent.size, CGSize(width: 256, height: 256))
    }

    /// The DC-S5M2X RW2 fixture (skipped when it is absent): square crop, quarter turn and a
    /// straighten without empty corners.
    func testRAWCropTurnAndStraighten() throws {
        let url = try Fixtures.require(Fixtures.rw2)
        let source = try EditRenderSource(url: url)
        var square = EditRecipe()
        square.crop.setAspect(.ratio(width: 1, height: 1), sourceSize: source.size)
        let squareImage = source.image(recipe: square, maxPixel: 500)
        XCTAssertEqual(squareImage.extent.size, CGSize(width: 500, height: 500))

        var turned = EditRecipe()
        turned.crop.rotate(clockwise: true, sourceSize: source.size)
        let plain = source.image(recipe: EditRecipe(), maxPixel: 600).extent.size
        let turnedSize = source.image(recipe: turned, maxPixel: 600).extent.size
        XCTAssertEqual(turnedSize.width, plain.height, accuracy: 1)
        XCTAssertEqual(turnedSize.height, plain.width, accuracy: 1)

        var tilted = EditRecipe()
        tilted.crop.straighten(to: 10, base: .full, sourceSize: source.size)
        let p = pixels(source.image(recipe: tilted, maxPixel: 600))
        for (x, y) in [(0, 0), (p.width - 1, 0), (0, p.height - 1), (p.width - 1, p.height - 1)] {
            XCTAssertEqual(pixel(p, x: x, yFromTop: y)[3], 255, "corner \(x),\(y)")
        }
    }
}
