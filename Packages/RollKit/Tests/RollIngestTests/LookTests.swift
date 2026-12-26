import CoreImage
import RollCore
@testable import RollIngest
import XCTest

/// What only a preset does: curves, toning, black and white, dehaze, clarity, vignette and grain.
final class LookTests: XCTestCase {
    private func pixels(_ source: EditRenderSource, _ recipe: EditRecipe, _ maxPixel: Int? = nil) -> ColorDifference.Pixels {
        ColorDifference.pixels(source.image(recipe: recipe, maxPixel: maxPixel))
    }

    /// Grey from black to white, `width` steps.
    private func ramp(_ width: Int = 256) -> EditRenderSource {
        EditRenderSource(image: TestPictures.image(width: width, height: 4) { x, _ in SIMD3(repeating: Float(x) / Float(width - 1)) })
    }

    private func points(_ values: [(Double, Double)]) -> [PhotoLook.CurvePoint] { values.map { .init(x: $0.0, y: $0.1) } }

    // MARK: Curves

    func testAStraightCurveChangesNothing() throws {
        let source = EditRenderSource(image: TestPictures.image(width: 300, height: 200, colour: TestPictures.texture))
        let before = pixels(source, EditRecipe())
        for straight in [[(0.0, 0.0), (1.0, 1.0)], [(0, 0), (0.3, 0.3), (0.8, 0.8), (1, 1)], [(0.5, 0.9)], []] {
            let after = pixels(source, .look { $0.curve = self.points(straight); $0.blueCurve = self.points(straight) })
            XCTAssertEqual(after.values, before.values, "\(straight)")
        }
    }

    func testACurveGoesThroughItsPoints() {
        let curve = [(0.0, 0.1), (0.25, 0.2), (0.5, 0.6), (0.75, 0.8), (1.0, 0.95)]
        let after = pixels(ramp(), .look { $0.curve = self.points(curve) })
        for (x, y) in curve {
            XCTAssertEqual(Double(after[Int((x * 255).rounded()), 1].y), y, accuracy: 0.01)
        }
        let row = (0..<256).map { after[$0, 1].y }
        XCTAssertTrue(zip(row, row.dropFirst()).allSatisfy { $1 >= $0 - 0.001 }, "It never falls")
        // Outside of its points it stays level, as in Lightroom.
        let short = pixels(ramp(), .look { $0.curve = self.points([(0.2, 0.3), (0.8, 0.7)]) })
        XCTAssertEqual(short[10, 1].y, 0.3, accuracy: 0.01)
        XCTAssertEqual(short[250, 1].y, 0.7, accuracy: 0.01)
    }

    func testTheCurveOfOneColourComesAfterTheOneOfAll() {
        let after = pixels(ramp(), .look {
            $0.curve = self.points([(0, 0), (0.5, 0.8), (1, 1)])
            $0.redCurve = self.points([(0, 0), (0.8, 0.4), (1, 1)])
        })
        let middle = after[128, 1]
        XCTAssertEqual(middle.x, 0.4, accuracy: 0.02)
        XCTAssertEqual(middle.y, 0.8, accuracy: 0.02)
        XCTAssertEqual(middle.z, 0.8, accuracy: 0.02)
    }

    // MARK: Black and white, toning

    func testBlackAndWhiteHasNoColourAlsoUnderAWarmMask() throws {
        let photo = try Fixtures.require(Fixtures.rw2)
        var mask = EditMask(parts: [.init(.radial(RadialEdge(centre: CGPoint(x: 0.5, y: 0.5), radiusX: 0.3, radiusY: 0.3)))])
        mask.color.temperature = 80
        mask.color.saturation = 60
        for source in [try EditRenderSource(url: photo), EditRenderSource(image: TestPictures.image(
            width: 300, height: 200, colour: TestPictures.texture))] {
            var recipe = EditRecipe.look { $0.blackAndWhite = .init(bands: [40, 0, -30, 0, 0, 20, 0, 0]) }
            recipe.masks = [mask]
            recipe.mixer[.green].saturation = 50
            let after = pixels(source, recipe, 300)
            var most: Float = 0
            for y in 0..<after.height { for x in 0..<after.width { most = max(most, after[x, y].max() - after[x, y].min()) } }
            XCTAssertLessThan(most, 0.002)
            // Half of it leaves half of the colour.
            let half = pixels(source, .look { $0.blackAndWhite = .init(strength: 0.5) }, 300), plain = pixels(source, EditRecipe(), 300)
            func colour(_ p: ColorDifference.Pixels) -> Float {
                (0..<p.width).reduce(0) { $0 + p[$1, 50].max() - p[$1, 50].min() }
            }
            XCTAssertEqual(colour(half) / colour(plain), 0.5, accuracy: 0.05)
        }
    }

    func testTheMixSaysHowBrightAColourGets() {
        let source = EditRenderSource(image: TestPictures.image(width: 80, height: 4) { x, _ in
            TestPictures.colour(degrees: x < 40 ? 0 : 214)
        })
        func greys(_ bands: [Double]) -> (red: Float, blue: Float) {
            let p = pixels(source, .look { $0.blackAndWhite = .init(bands: bands) })
            return (p[20, 1].y, p[60, 1].y)
        }
        let even = greys([]), red = greys([80]), blue = greys([0, 0, 0, 0, 0, -80])
        XCTAssertGreaterThan(red.red, even.red * 1.4)
        XCTAssertEqual(red.blue, even.blue, accuracy: 0.003)
        XCTAssertLessThan(blue.blue, even.blue * 0.6)
        XCTAssertEqual(blue.red, even.red, accuracy: 0.003)
    }

    func testToningColoursItsOwnTones() {
        func blueness(_ recipe: EditRecipe) -> (dark: Float, middle: Float, bright: Float) {
            let p = pixels(ramp(), recipe)
            func at(_ x: Int) -> Float { p[x, 1].z - p[x, 1].x }
            return (at(30), at(128), at(225))
        }
        let blue = PhotoLook.Tint(hue: 220, saturation: 60)
        let shadows = blueness(.look { $0.toning.shadows = blue })
        XCTAssertGreaterThan(shadows.dark, 0.08)
        XCTAssertLessThan(shadows.bright, 0.005)
        let highlights = blueness(.look { $0.toning.highlights = blue })
        XCTAssertGreaterThan(highlights.bright, 0.08)
        XCTAssertLessThan(highlights.dark, 0.005)
        let middle = blueness(.look { $0.toning.midtones = blue })
        XCTAssertGreaterThan(middle.middle, middle.dark + 0.05)
        XCTAssertGreaterThan(middle.middle, middle.bright + 0.05)
        let all = blueness(.look { $0.toning.all = blue })
        XCTAssertEqual(all.dark, all.middle, accuracy: 0.03)
        // The balance moves the border: at -100 the shadows reach far up, at 100 the highlights far down.
        XCTAssertGreaterThan(blueness(.look { $0.toning.shadows = blue; $0.toning.balance = -100 }).middle, shadows.middle + 0.03)
        XCTAssertGreaterThan(blueness(.look { $0.toning.highlights = blue; $0.toning.balance = 100 }).middle, highlights.middle + 0.03)
        // Light without colour.
        let lifted = pixels(ramp(), .look { $0.toning.shadows.luminance = 50 })
        XCTAssertGreaterThan(lifted[20, 1].y, 20.0 / 255 + 0.05)
        XCTAssertEqual(lifted[250, 1].y, 250.0 / 255, accuracy: 0.004)
    }

    // MARK: Dehaze and clarity

    func testDehazeTakesTheVeilAway() {
        let haze = EditRenderSource(image: TestPictures.image(width: 200, height: 100) { x, y in
            SIMD3(repeating: 0.45) + 0.4 * TestPictures.texture(x, y)
        })
        func span(_ dehaze: Double) -> Float {
            let p = pixels(haze, .look { $0.dehaze = dehaze })
            let row = (0..<200).map { p.brightness(at: CGPoint(x: (Double($0) + 0.5) / 200, y: 0.5), radius: 0) }
            return row.max()! - row.min()!
        }
        XCTAssertGreaterThan(span(80), span(0) * 1.08)
        XCTAssertLessThan(span(-80), span(0) * 0.85)
    }

    func testClarityIsInTheTextureNotInTheTones() {
        let size = 1200
        let source = EditRenderSource(image: TestPictures.image(width: size, height: 300) { x, _ in
            x < size / 2 ? SIMD3(repeating: 0.5) : SIMD3(repeating: (x / 6) % 2 == 0 ? 0.42 : 0.58)
        })
        func row(_ clarity: Double) -> [Float] {
            let p = pixels(source, .look { $0.clarity = clarity })
            return (0..<size).map { p[$0, 150].y }
        }
        func contrast(_ row: [Float]) -> Float { row[800..<1000].max()! - row[800..<1000].min()! }
        let none = row(0), more = row(60), less = row(-60)
        XCTAssertGreaterThan(contrast(more), contrast(none) * 1.3)
        XCTAssertLessThan(contrast(less), contrast(none) * 0.7)
        XCTAssertEqual(more[200], none[200], accuracy: 0.003)
        XCTAssertEqual(more[800..<1000].reduce(0, +) / 200, none[800..<1000].reduce(0, +) / 200, accuracy: 0.01)
    }

    // MARK: Vignette and grain

    func testTheVignetteFollowsTheCrop() {
        let source = EditRenderSource(image: TestPictures.image(width: 600, height: 400) { _, _ in SIMD3(repeating: 0.5) })
        for crop in [CropRect.full, CropRect(x: 0.5, y: 0.1, width: 0.4, height: 0.4)] {
            var recipe = EditRecipe.look { $0.vignette = -70 }
            recipe.crop.rect = crop
            let dark = pixels(source, recipe)
            let corners = [(0.01, 0.01), (0.99, 0.01), (0.01, 0.99), (0.99, 0.99)].map {
                dark.brightness(at: CGPoint(x: $0.0, y: $0.1), radius: 1)
            }
            XCTAssertLessThan(corners.max()!, 0.35)
            XCTAssertEqual(corners.max()!, corners.min()!, accuracy: 0.01, "The same in every corner")
            XCTAssertEqual(dark.brightness(at: CGPoint(x: 0.5, y: 0.5)), 0.5, accuracy: 0.003)
        }
        let bright = pixels(source, .look { $0.vignette = 70 })
        XCTAssertGreaterThan(bright.brightness(at: CGPoint(x: 0.01, y: 0.01), radius: 1), 0.65)
        // Crop mode shows the whole frame, and its edge is not that of the picture.
        let whole = ColorDifference.pixels(source.image(recipe: .look { $0.vignette = -70 }, maxPixel: nil, wholeFrame: true))
        XCTAssertEqual(whole.brightness(at: CGPoint(x: 0.01, y: 0.01), radius: 1), 0.5, accuracy: 0.003)
    }

    func testGrainAndVignetteAreTheSameAtEverySize() throws {
        // The preview, the thumbnail and the export show one picture.
        let source = try EditRenderSource(url: try Fixtures.require(Fixtures.rw2))
        for (name, look) in [("grain", EditRecipe.look { $0.grain = 100 }), ("vignette", .look { $0.vignette = -100 })] {
            func reduced(_ recipe: EditRecipe, _ maxPixel: Int) -> CIImage {
                ColorDifference.reduced(source.image(recipe: recipe, maxPixel: maxPixel), long: 512)
            }
            let plain = try XCTUnwrap(ColorDifference.mean(reduced(EditRecipe(), 4800), reduced(EditRecipe(), 1200)))
            let edited = try XCTUnwrap(ColorDifference.mean(reduced(look, 4800), reduced(look, 1200)))
            let change = try XCTUnwrap(ColorDifference.mean(reduced(look, 1200), reduced(EditRecipe(), 1200)))
            XCTAssertLessThan(edited, plain + 0.5, name)
            XCTAssertGreaterThan(change, 1, name)
        }
        // The same grain every time, and no colour in it.
        let grey = EditRenderSource(image: TestPictures.image(width: 400, height: 300) { _, _ in SIMD3(repeating: 0.5) })
        let one = pixels(grey, .look { $0.grain = 60 }), two = pixels(grey, .look { $0.grain = 60 })
        XCTAssertEqual(one.values, two.values)
        XCTAssertTrue((0..<400).allSatisfy { one[$0, 100].max() - one[$0, 100].min() < 0.002 })
        XCTAssertGreaterThan((0..<400).map { one[$0, 100].x }.max()!, 0.53)
        XCTAssertEqual((0..<400).reduce(Float(0)) { $0 + one[$1, 100].x } / 400, 0.5, accuracy: 0.02)
    }

    // MARK: Nothing to do

    func testALookAtZeroChangesNothing() throws {
        let source = EditRenderSource(image: TestPictures.image(width: 100, height: 60) { x, y in
            1.4 * TestPictures.texture(x, y)
        })
        XCTAssertEqual(pixels(source, .look { _ in }).values, pixels(source, EditRecipe()).values)
        // Small values are small steps, also for light above white.
        for look in [EditRecipe.look { $0.dehaze = 1 }, .look { $0.clarity = 1 }, .look { $0.vignette = 1 }, .look { $0.grain = 1 },
                     .look { $0.blackAndWhite = .init(strength: 0.01) }, .look { $0.toning.all.saturation = 1 }] {
            XCTAssertLessThan(pixels(source, look).largestDifference(to: pixels(source, EditRecipe())), 0.015)
        }
    }
}
