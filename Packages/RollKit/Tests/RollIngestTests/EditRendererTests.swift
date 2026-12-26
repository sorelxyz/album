import CoreImage
import Foundation
import ImageIO
import Metal
import RollCore
@testable import RollIngest
import UniformTypeIdentifiers
import XCTest

final class EditRendererTests: XCTestCase {
    private let context = CIContext()
    private let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

    /// RGBA8 sRGB pixels of `image`.
    private func pixels(_ image: CIImage) -> [UInt8] {
        let extent = image.extent.integral
        let width = Int(extent.width), height = Int(extent.height)
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        context.render(image, toBitmap: &buffer, rowBytes: width * 4, bounds: extent, format: .RGBA8, colorSpace: sRGB)
        return buffer
    }

    /// The mean absolute difference of two images of the same size, from 0 to 1.
    private func meanDifference(_ a: CIImage, _ b: CIImage) throws -> Double {
        XCTAssertEqual(a.extent.integral.size, b.extent.integral.size)
        let pa = pixels(a), pb = pixels(b)
        guard pa.count == pb.count else { throw XCTSkip("sizes differ") }
        var sum = 0.0
        for index in pa.indices where index % 4 != 3 {
            sum += abs(Double(pa[index]) - Double(pb[index]))
        }
        return sum / Double(pa.count / 4 * 3) / 255
    }

    /// Mean Rec. 709 luminance from 0 to 255.
    private func meanLuminance(_ image: CIImage) -> Double {
        let p = pixels(image)
        var sum = 0.0
        for index in stride(from: 0, to: p.count, by: 4) {
            sum += 0.2126 * Double(p[index]) + 0.7152 * Double(p[index + 1]) + 0.0722 * Double(p[index + 2])
        }
        return sum / Double(p.count / 4)
    }

    /// A 400 × 300 JPEG with a grey gradient and a red block.
    private func makeJPEG() throws -> URL {
        let directory = try makeTemporaryDirectory(self)
        let url = directory.appendingPathComponent("photo.jpg")
        let width = 400, height = 300
        let cg = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: sRGB,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        for x in 0..<width {
            let shade = 0.1 + 0.6 * Double(x) / Double(width)
            cg.setFillColor(CGColor(srgbRed: shade, green: shade, blue: shade, alpha: 1))
            cg.fill(CGRect(x: x, y: 0, width: 1, height: height))
        }
        cg.setFillColor(CGColor(srgbRed: 0.7, green: 0.2, blue: 0.2, alpha: 1))
        cg.fill(CGRect(x: 40, y: 40, width: 120, height: 80))
        let image = try XCTUnwrap(cg.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    func testIdentityMatchesUneditedRender() throws {
        let url = try Fixtures.require(Fixtures.rw2)
        let rendered = try EditRenderer.render(url: url, recipe: EditRecipe(), maxPixel: 600)
        let raw = try XCTUnwrap(CIRAWFilter(imageURL: url))
        raw.scaleFactor = Float(600.0 / Double(max(raw.nativeSize.width, raw.nativeSize.height)))
        let unedited = try XCTUnwrap(raw.outputImage)
        XCTAssertEqual(max(rendered.extent.width, rendered.extent.height), 600, accuracy: 1)
        XCTAssertLessThan(try meanDifference(rendered, unedited), 0.01)
    }

    func testExposurePlusOneBrightens() throws {
        let url = try Fixtures.require(Fixtures.rw2)
        var recipe = EditRecipe()
        let before = meanLuminance(try EditRenderer.render(url: url, recipe: recipe, maxPixel: 400))
        recipe.light.exposure = 1
        let after = meanLuminance(try EditRenderer.render(url: url, recipe: recipe, maxPixel: 400))
        XCTAssertGreaterThanOrEqual(after, before * 1.2, "before \(before), after \(after)")
    }

    func testEverySliderChangesTheRender() throws {
        let url = try Fixtures.require(Fixtures.rw2)
        let source = try EditRenderSource(url: url)
        let identity = source.image(recipe: EditRecipe(), maxPixel: 300)
        let edits: [(String, (inout EditRecipe) -> Void)] = [
            ("exposure", { $0.light.exposure = -1 }),
            ("contrast", { $0.light.contrast = 80 }),
            ("highlights", { $0.light.highlights = -100 }),
            ("shadows", { $0.light.shadows = 100 }),
            ("whites", { $0.light.whites = 80 }),
            ("blacks", { $0.light.blacks = -80 }),
            ("temperature", { $0.color.temperature = 9000 }),
            ("tint", { $0.color.tint = 60 }),
            ("vibrance", { $0.color.vibrance = 100 }),
            ("saturation", { $0.color.saturation = -100 }),
            ("sharpness", { $0.detail.sharpness = 100 }),
            ("noise reduction", { $0.detail.noiseReduction = 100 }),
            ("lens correction", { $0.optics.lensCorrection = false }),
        ]
        for (name, edit) in edits {
            var recipe = EditRecipe()
            edit(&recipe)
            let image = source.image(recipe: recipe, maxPixel: 300)
            XCTAssertGreaterThan(try meanDifference(image, identity), 0.001, name)
        }
        // Warmer: more red than blue.
        func redBlue(_ image: CIImage) -> Double {
            let p = pixels(image)
            var red = 0.0, blue = 0.0
            for index in stride(from: 0, to: p.count, by: 4) {
                red += Double(p[index])
                blue += Double(p[index + 2])
            }
            return red / max(blue, 1)
        }
        var warm = EditRecipe()
        warm.color.temperature = 9000
        var cool = EditRecipe()
        cool.color.temperature = 3000
        XCTAssertGreaterThan(redBlue(source.image(recipe: warm, maxPixel: 300)), redBlue(source.image(recipe: cool, maxPixel: 300)))
        XCTAssertNotNil(source.asShotTemperature)
    }

    func testDisabledSectionHasNoEffect() throws {
        let url = try Fixtures.require(Fixtures.rw2)
        let source = try EditRenderSource(url: url)
        let identity = source.image(recipe: EditRecipe(), maxPixel: 300)
        var recipe = EditRecipe()
        recipe.light.exposure = 2
        recipe.light.contrast = 60
        recipe.color.saturation = -100
        recipe.color.temperature = 3000
        recipe.detail.sharpness = 80
        recipe.optics.lensCorrection = false

        XCTAssertGreaterThan(try meanDifference(source.image(recipe: recipe, maxPixel: 300), identity), 0.02)
        XCTAssertLessThan(
            try meanDifference(source.image(recipe: recipe.applying(sectionsVisible: []), maxPixel: 300), identity), 0.0005)

        // Only Light hidden: the result equals the recipe without its Light edits.
        var noLight = recipe
        noLight.reset(.light)
        let hidden = source.image(recipe: recipe.applying(sectionsVisible: [.color, .detail, .optics]), maxPixel: 300)
        XCTAssertLessThan(try meanDifference(hidden, source.image(recipe: noLight, maxPixel: 300)), 0.0005)
    }

    func testRendererHandlesJPEGAndMissingFile() throws {
        let jpeg = try makeJPEG()
        let identity = try EditRenderer.render(url: jpeg, recipe: EditRecipe(), maxPixel: nil)
        XCTAssertEqual(identity.extent.size, CGSize(width: 400, height: 300))
        let plain = try XCTUnwrap(CIImage(contentsOf: jpeg))
        XCTAssertLessThan(try meanDifference(identity, plain), 0.002)

        var recipe = EditRecipe()
        recipe.light.exposure = 1
        recipe.color.temperature = 4000
        recipe.detail.sharpness = 50
        recipe.detail.noiseReduction = 50
        let edited = try EditRenderer.render(url: jpeg, recipe: recipe, maxPixel: 200)
        XCTAssertEqual(edited.extent.integral.size, CGSize(width: 200, height: 150))
        let smallIdentity = try EditRenderer.render(url: jpeg, recipe: EditRecipe(), maxPixel: 200)
        XCTAssertGreaterThan(meanLuminance(edited), meanLuminance(smallIdentity) * 1.2)

        let missing = jpeg.deletingLastPathComponent().appendingPathComponent("gone.RW2")
        XCTAssertThrowsError(try EditRenderer.render(url: missing, recipe: recipe, maxPixel: 200)) { error in
            XCTAssertEqual(error as? EditRendererError, .unreadableImage(path: missing.path))
        }
        let text = jpeg.deletingLastPathComponent().appendingPathComponent("notes.jpg")
        try Data("not an image".utf8).write(to: text)
        XCTAssertThrowsError(try EditRenderer.render(url: text, recipe: recipe, maxPixel: 200))
    }

    func testWarmUpImageRunsTheWholeChain() throws {
        let image = EditRenderer.warmUpImage()
        XCTAssertEqual(image.extent, CGRect(x: 0, y: 0, width: 64, height: 64))
        XCTAssertGreaterThan(meanLuminance(image), 0)
    }

    func testThumbnailsFollowTheRecipe() async throws {
        let url = try Fixtures.require(Fixtures.rw2)
        let plain = try await Thumbnailer.thumbnails(for: url, kind: .photo, tiers: [.small, .medium])
        // An identity recipe keeps the M1 path (the embedded preview), byte for byte.
        let identity = try await Thumbnailer.thumbnails(for: url, kind: .photo, tiers: [.small, .medium], recipe: EditRecipe())
        XCTAssertEqual(identity, plain)

        var recipe = EditRecipe()
        recipe.light.exposure = 1
        let edited = try await Thumbnailer.thumbnails(for: url, kind: .photo, tiers: [.small, .medium], recipe: recipe)
        XCTAssertEqual(Set(edited.keys), [.small, .medium])
        let editedSmall = try XCTUnwrap(edited[.small])
        XCTAssertNotEqual(editedSmall, plain[.small])
        let image = try XCTUnwrap(CIImage(data: editedSmall))
        XCTAssertEqual(max(image.extent.width, image.extent.height), 256)
        let before = meanLuminance(try XCTUnwrap(CIImage(data: plain[.small]!)))
        XCTAssertGreaterThan(meanLuminance(image), before * 1.15)
    }

    func testRenderTimings() throws {
        // Not a pass/fail gate: prints the times the report quotes (2400 px long edge, Metal context).
        let url = try Fixtures.require(Fixtures.rw2)
        let context = CIContext(mtlDevice: try XCTUnwrap(MTLCreateSystemDefaultDevice()))
        var start = ContinuousClock.now
        let source = try EditRenderSource(url: url)
        let load = ContinuousClock.now - start
        func frame(_ recipe: EditRecipe, draft: Bool) -> Duration {
            let begin = ContinuousClock.now
            let image = source.image(recipe: recipe, maxPixel: 2400, draft: draft)
            _ = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: sRGB)
            return ContinuousClock.now - begin
        }
        start = ContinuousClock.now
        let first = frame(EditRecipe(), draft: false)
        for draft in [false, true] {
            var recipe = EditRecipe()
            var frames: [Duration] = []
            for step in 0..<16 {
                recipe.light.exposure = Double(step) * 0.1
                recipe.light.shadows = Double(step) * 5
                recipe.color.vibrance = Double(step) * 3
                frames.append(frame(recipe, draft: draft))
            }
            let sorted = frames.dropFirst().sorted()
            print("EditRenderer timings (draft \(draft)): load \(load), first \(first), live median \(sorted[sorted.count / 2]), live p90 \(sorted[sorted.count * 9 / 10]), live max \(sorted.last!)")
        }
    }
}
