import CoreImage
import RollCore
@testable import RollIngest
import XCTest

final class PhotoReadingTests: XCTestCase {
    private let context = CIContext()

    private func rendered(_ source: EditRenderSource, _ recipe: EditRecipe, _ maxPixel: Int = 512) throws -> CGImage {
        let image = source.image(recipe: recipe, maxPixel: maxPixel)
        return try XCTUnwrap(context.createCGImage(
            image, from: image.extent.integral, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!))
    }

    // MARK: Histogram

    func testHistogramOfAGreyRamp() throws {
        let ramp = try TestPictures.cgImage(width: 1024, height: 200) { x, _ in SIMD3(repeating: Float(x) / 1023) }
        let histogram = try XCTUnwrap(Histogram(ramp))
        XCTAssertEqual(histogram.bins.count, Histogram.binCount)
        XCTAssertTrue(histogram.bins.allSatisfy { (0...1).contains($0) })
        // As much of every brightness.
        XCTAssertGreaterThan(histogram.bins[4..<60].min()!, 0.8)
        XCTAssertLessThan(histogram.lostInBlack, 0.03)
        XCTAssertLessThan(histogram.lostInWhite, 0.03)
    }

    func testHistogramShowsWhereTheTonesAreAndWhatIsLost() throws {
        // A third plain black, a sixth plain white, the rest around the middle.
        let picture = try TestPictures.cgImage(width: 600, height: 100) { x, y in
            x < 200 ? SIMD3() : x < 300 ? SIMD3(repeating: 1) : SIMD3(repeating: 0.45 + 0.1 * Float(y) / 100)
        }
        let histogram = try XCTUnwrap(Histogram(picture))
        XCTAssertEqual(histogram.lostInBlack, 1.0 / 3, accuracy: 0.02)
        XCTAssertEqual(histogram.lostInWhite, 1.0 / 6, accuracy: 0.02)
        XCTAssertGreaterThan(histogram.bins[32], 0.5)
        XCTAssertLessThan(histogram.bins[16], 0.05)
        XCTAssertLessThan(histogram.bins[48], 0.05)
    }

    // MARK: Auto

    private func brightness(_ image: CGImage) -> Double {
        let p = ColorDifference.pixels(CIImage(cgImage: image))
        return stride(from: 0, to: p.values.count, by: 4).reduce(0.0) {
            $0 + Double(ColorDifference.Pixels.brightness(SIMD3(p.values[$1], p.values[$1 + 1], p.values[$1 + 2])))
        } / Double(p.width * p.height)
    }

    func testAutoBrightensADarkPhotoAndLeavesAGoodOne() throws {
        let source = try EditRenderSource(url: try Fixtures.require(Fixtures.rw2))
        func auto(_ exposure: Double) throws -> (before: Double, after: Double, light: EditRecipe.Light) {
            let shot = EditRecipe.with { $0.light.exposure = exposure }
            let before = try rendered(source, shot)
            var edit = shot
            edit.light = AutoEdit.light(for: before)
            let light = edit.light
            edit.light.exposure += exposure
            return (brightness(before), brightness(try rendered(source, edit)), light)
        }
        let good = try auto(0), dark = try auto(-2), bright = try auto(1.5)
        XCTAssertGreaterThan(dark.light.exposure, 1)
        XCTAssertGreaterThan(dark.after, dark.before + 0.15)
        XCTAssertLessThan(abs(dark.after - good.after), 0.12)
        XCTAssertLessThan(abs(good.light.exposure), 0.35)
        XCTAssertLessThan(abs(good.after - good.before), 0.05)
        XCTAssertLessThan(bright.light.exposure, -0.3)
        // Every value is one that its slider can have, also for a black picture.
        let black = AutoEdit.light(for: try TestPictures.cgImage(width: 60, height: 40) { _, _ in SIMD3() })
        XCTAssertTrue(EditRecipe.exposureRange.contains(black.exposure))
        XCTAssertGreaterThan(black.exposure, 1)
    }

    func testAutoTakesAColourCastAway() throws {
        /// Greys under light of one colour, with some colour of their own.
        func scene(_ cast: SIMD3<Float>, own: Float = 0.05) -> EditRenderSource {
            EditRenderSource(image: TestPictures.image(width: 300, height: 200) { x, y in
                let grey = SIMD3<Float>(repeating: 0.15 + 0.7 * Float(x) / 300)
                return (grey + (y < 60 ? SIMD3(own, 0, -own) : SIMD3())) * cast
            })
        }
        func balance(_ source: EditRenderSource, _ recipe: EditRecipe) throws -> SIMD3<Float> {
            ColorDifference.pixels(source.image(recipe: recipe, maxPixel: nil)).mean(at: CGPoint(x: 0.9, y: 0.8))
        }
        for cast in [SIMD3<Float>(1, 0.86, 0.62), SIMD3(0.75, 0.9, 1), SIMD3(0.9, 1, 0.88)] {
            let source = scene(cast)
            let colour = AutoEdit.colour(for: try rendered(source, EditRecipe()), asShotTemperature: 6500, asShotTint: 0)
            var recipe = EditRecipe()
            recipe.color = colour
            recipe.color.vibrance = 0
            let before = try balance(source, EditRecipe()), after = try balance(source, recipe)
            XCTAssertLessThan(after.max() - after.min(), (before.max() - before.min()) * 0.65, "\(cast): \(before) to \(after)")
        }
        let neutral = AutoEdit.colour(for: try rendered(scene(SIMD3(1, 1, 1), own: 0), EditRecipe()), asShotTemperature: 5200, asShotTint: 8)
        XCTAssertEqual(neutral.temperature ?? 5200, 5200, accuracy: 60)
        XCTAssertEqual(neutral.tint ?? 8, 8, accuracy: 2)
        XCTAssertGreaterThan(neutral.vibrance, 0)
    }

    // MARK: The white balance picker

    func testThePickedPlaceIsGrey() throws {
        let rw2 = try Fixtures.require(Fixtures.rw2)
        let picture = try TestPictures.cgImage(width: 900, height: 600) { x, y in
            y < 300 ? SIMD3(0.75, 0.62, 0.45) : x < 450 ? SIMD3(0.42, 0.5, 0.66) : SIMD3(0.3, 0.36, 0.28)
        }
        let jpeg = try TestPictures.file(picture, type: .jpeg, self)
        let copy = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoReadingTests-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: copy) }
        try EditingCopy.write(from: rw2, contentHash: contentHash(of: rw2), to: copy)
        let sources: [(String, EditRenderSource, [CGPoint])] = [
            ("RW2", try EditRenderSource(url: rw2), [CGPoint(x: 0.3, y: 0.3), CGPoint(x: 0.62, y: 0.71), CGPoint(x: 0.9, y: 0.1)]),
            ("JPEG", try EditRenderSource(url: jpeg), [CGPoint(x: 0.5, y: 0.2), CGPoint(x: 0.2, y: 0.8), CGPoint(x: 0.8, y: 0.8)]),
            ("copy", try EditRenderSource(editingCopy: copy), [CGPoint(x: 0.3, y: 0.3), CGPoint(x: 0.62, y: 0.71)]),
        ]
        // With other tools in use, and a crop: the place is one of the whole photo.
        let used = EditRecipe.with {
            $0.light.exposure = 0.4
            $0.light.contrast = 20
            $0.color.temperature = 4300
            $0.color.vibrance = 15
            $0.crop.rect = CropRect(x: 0.5, y: 0.5, width: 0.4, height: 0.4)
            $0.crop.quarterTurns = 1
        }
        for (name, source, places) in sources {
            for recipe in [EditRecipe(), used] {
                for place in places {
                    let found = try XCTUnwrap(
                        source.whiteBalance(greyAt: place, recipe: recipe, context: context), "\(name) \(place)")
                    var after = recipe
                    (after.color.temperature, after.color.tint) = (found.temperature, found.tint)
                    after.reset(.crop)
                    let pixels = ColorDifference.pixels(source.image(recipe: after, maxPixel: 1024))
                    let colour = pixels.mean(at: place, radius: 3)
                    XCTAssertLessThan(abs(colour.x - colour.y), 0.02, "\(name) \(place)")
                    XCTAssertLessThan(abs(colour.z - colour.y), 0.02, "\(name) \(place)")
                }
            }
        }
    }

    func testWhereNoWhiteBalanceMakesGrey() throws {
        // Strong colours, plain black, and a place that is not in the photo.
        let source = EditRenderSource(image: TestPictures.image(width: 300, height: 100) { x, _ in
            x < 100 ? SIMD3(0.05, 0.9, 0.05) : x < 200 ? SIMD3(0.95, 0.02, 0.02) : SIMD3()
        })
        for place in [CGPoint(x: 0.15, y: 0.5), CGPoint(x: 0.5, y: 0.5), CGPoint(x: 0.85, y: 0.5), CGPoint(x: 1.5, y: 0.5)] {
            XCTAssertNil(source.whiteBalance(greyAt: place, recipe: EditRecipe(), context: context), "\(place)")
        }
    }
}
