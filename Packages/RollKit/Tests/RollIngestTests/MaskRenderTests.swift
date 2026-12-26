import CoreImage
import Metal
import RollCore
@testable import RollIngest
import XCTest

/// Masks: where they are, what they change there, and that they change nothing else.
final class MaskRenderTests: XCTestCase {
    private func pixels(_ image: CIImage) -> ColorDifference.Pixels { ColorDifference.pixels(image) }

    private static func radial(_ x: Double, _ y: Double, _ radius: Double, softness: Double = 0.2) -> EditMask.Shape {
        .radial(RadialEdge(centre: CGPoint(x: x, y: y), radiusX: radius, radiusY: radius, softness: softness))
    }

    private static func mask(_ shapes: EditMask.Shape..., edit: (inout EditMask) -> Void) -> EditMask {
        var mask = EditMask(parts: shapes.map { .init($0) })
        edit(&mask)
        return mask
    }

    /// A mask with every tool in use.
    private static func everyTool(_ shapes: EditMask.Shape...) -> EditMask {
        var mask = EditMask(parts: shapes.map { .init($0) })
        mask.light.exposure = 1
        mask.light.contrast = 30
        mask.light.highlights = -40
        mask.light.shadows = 40
        mask.light.whites = 20
        mask.light.blacks = -20
        mask.color.temperature = 50
        mask.color.tint = -20
        mask.color.vibrance = 30
        mask.color.saturation = 20
        mask.detail.sharpness = 60
        mask.detail.noiseReduction = 30
        return mask
    }

    /// The numbers of an area, 0 to 1, as the picture has them (no curve in between).
    private func area(
        of mask: EditMask, _ source: EditRenderSource, recipe: EditRecipe = EditRecipe(), maxPixel: Int? = nil, wholeFrame: Bool = false
    ) -> ColorDifference.Pixels {
        let image = source.area(of: mask, recipe: recipe, maxPixel: maxPixel, wholeFrame: wholeFrame), extent = image.extent.integral
        let width = Int(extent.width), height = Int(extent.height)
        var values = [Float](repeating: 0, count: max(0, width * height * 4))
        if !values.isEmpty {
            values.withUnsafeMutableBytes {
                CIContext(options: [.cacheIntermediates: false]).render(
                    image, toBitmap: $0.baseAddress!, rowBytes: width * 16, bounds: extent, format: .RGBAf,
                    colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!)
            }
        }
        return .init(width: width, height: height, values: values)
    }

    /// A grey mask picture: white inside the circle.
    private static func disc(_ x: Double, _ y: Double, _ radius: Double, width: Int = 900, height: Int = 600) throws -> MaskPicture {
        let long = Double(max(width, height))
        return try XCTUnwrap(MaskPicture(TestPictures.cgImage(width: width, height: height) { px, py in
            let away = hypot(Double(px) + 0.5 - x * Double(width), Double(py) + 0.5 - y * Double(height)) / long
            return SIMD3(repeating: away < radius ? 1 : 0)
        }))
    }

    private let texture = TestPictures.image(width: 900, height: 600, colour: TestPictures.texture)

    // MARK: Nothing outside

    func testAMaskChangesNothingOutside() throws {
        let rw2 = try Fixtures.require(Fixtures.rw2)
        let sources: [(String, EditRenderSource)] = [
            ("picture", EditRenderSource(image: texture)), ("RW2", try EditRenderSource(url: rw2)),
            ("copy", try TestPictures.editingCopy(of: linked(rw2))),
        ]
        let shapes: [(String, EditMask.Shape)] = [
            ("radial", Self.radial(0.3, 0.4, 0.15)), ("picture", .picture(try Self.disc(0.3, 0.4, 0.15))),
            ("brush", .brush(BrushStroke(points: [CGPoint(x: 0.25, y: 0.4), CGPoint(x: 0.35, y: 0.4)], size: 0.2))),
        ]
        let edit = EditRecipe.with {
            $0.light.shadows = 20
            $0.color.vibrance = 10
            $0.detail.sharpness = 20
        }
        for (name, source) in sources {
            let before = pixels(source.image(recipe: edit, maxPixel: 900))
            let aspect = source.size.height / source.size.width
            func isOutside(_ place: CGPoint) -> Bool { hypot(place.x - 0.3, (place.y - 0.4) * aspect) > 0.16 }
            for (kind, shape) in shapes {
                var masked = edit
                masked.masks = [Self.everyTool(shape)]
                let after = pixels(source.image(recipe: masked, maxPixel: 900))
                let place = kind == "brush" ? { !(0.13...0.47).contains($0.x) || abs($0.y - 0.4) * aspect > 0.11 } : isOutside
                XCTAssertLessThan(after.largestDifference(to: before, where: place), 0.002, "\(name), \(kind)")
                XCTAssertGreaterThan(after.largestDifference(to: before), 0.1, "\(name), \(kind)")
            }
            // Tools at zero, hidden tools, or no area: no pixel moves.
            var none = edit
            none.masks = [EditMask(parts: [.init(Self.radial(0.3, 0.4, 0.15))]), Self.everyTool()]
            var hidden = Self.everyTool(Self.radial(0.3, 0.4, 0.15))
            (hidden.light.enabled, hidden.detail.enabled) = (false, false)
            hidden.color = .init()
            none.masks.append(hidden)
            XCTAssertEqual(pixels(source.image(recipe: none, maxPixel: 900)).values, before.values, name)
        }
    }

    /// The fixture under another name in a folder of the test, so its copy lies there and not beside the fixture.
    private func linked(_ url: URL) throws -> URL {
        let link = try makeTemporaryDirectory(self).appendingPathComponent(url.lastPathComponent)
        try FileManager.default.copyItem(at: url, to: link)
        return link
    }

    // MARK: Its place

    private func grey(orientation: Int) throws -> URL {
        // The pixels lie as the sensor has them.
        let picture = try TestPictures.cgImage(width: 900, height: 600) { _, _ in SIMD3(repeating: 0.4) }
        return try TestPictures.file(picture, orientation: orientation, type: .jpeg, self)
    }

    private func dng(orientation: UInt16) throws -> URL {
        let url = try makeTemporaryDirectory(self).appendingPathComponent("photo.dng")
        let light = 0.08 * SIMD3(SyntheticDNG.neutral[0], SyntheticDNG.neutral[1], SyntheticDNG.neutral[2])
        try SyntheticDNG.data(width: 900, height: 600, orientation: orientation) { _, _ in light }.write(to: url)
        return url
    }

    func testAMaskStaysOnItsPlace() throws {
        var sources: [(String, EditRenderSource)] = [("RW2", try EditRenderSource(url: try Fixtures.require(Fixtures.rw2)))]
        for orientation in [1, 6, 8, 3, 2, 5] {
            sources.append(("JPEG \(orientation)", try EditRenderSource(url: grey(orientation: orientation))))
            sources.append(("DNG \(orientation)", try EditRenderSource(url: dng(orientation: UInt16(orientation)))))
        }
        sources.append(("copy", try TestPictures.editingCopy(of: dng(orientation: 6))))
        XCTAssertTrue(sources.last!.1.isRAW)
        let place = CGPoint(x: 0.36, y: 0.42)
        func crop(_ edit: (inout EditRecipe.Crop) -> Void) -> EditRecipe.Crop {
            var crop = EditRecipe.Crop()
            edit(&crop)
            return crop
        }
        let part = CropRect(x: 0.15, y: 0.1, width: 0.7, height: 0.75)
        let crops: [(String, EditRecipe.Crop)] = [
            ("none", .init()), ("right", crop { $0.quarterTurns = 1 }), ("half", crop { $0.quarterTurns = 2 }),
            ("left", crop { $0.quarterTurns = 3 }), ("flip", crop { $0.flipped = true }), ("7°", crop { $0.angle = 7 }),
            ("crop", crop { $0.rect = part }),
            ("all", crop { $0.flipped = true; $0.quarterTurns = 1; $0.angle = -7; $0.vertical = 20; $0.rect = part }),
        ]
        let stroke = EditMask.Shape.brush(BrushStroke(points: [place], size: 0.1))
        for (name, source) in sources {
            let isTall = source.size.height > source.size.width
            let picture = EditMask.Shape.picture(try Self.disc(
                place.x, place.y, 0.05, width: isTall ? 600 : 900, height: isTall ? 900 : 600))
            let isMain = ["RW2", "JPEG 6", "DNG 8"].contains(name)
            let shapes: [(String, EditMask.Shape)] = [("radial", Self.radial(place.x, place.y, 0.05))]
                + (isMain ? [("brush", stroke), ("picture", picture)] : [])
            for (turn, crop) in crops where isMain || ["none", "all"].contains(turn) {
                for maxPixel in isMain ? [256, nil] : [256] {
                    var recipe = EditRecipe()
                    recipe.crop = crop
                    func look(_ image: CIImage) -> ColorDifference.Pixels { pixels(ColorDifference.reduced(image, long: 900)) }
                    let before = look(source.image(recipe: recipe, maxPixel: maxPixel))
                    let expected = crop.shownPlace(ofPhoto: place, sourceSize: source.size)
                    for (kind, shape) in shapes {
                        // The light goes through the decoder, the colour works after it: both have to be there.
                        for (tool, mask) in [
                            ("light", Self.mask(shape) { $0.light.exposure = 1.5 }),
                            ("colour", Self.mask(shape) { $0.color.temperature = 90 }),
                        ] where tool == "light" || kind == "radial" {
                            recipe.masks = [mask]
                            let title = "\(name), \(turn), \(kind), \(tool), \(maxPixel ?? 0)"
                            let after = look(source.image(recipe: recipe, maxPixel: maxPixel))
                            let centre = try XCTUnwrap(after.centreOfChange(from: before), title)
                            XCTAssertEqual(centre.x, expected.x, accuracy: 0.01, title)
                            XCTAssertEqual(centre.y, expected.y, accuracy: 0.01, title)
                        }
                    }
                }
            }
        }
    }

    func testTheAreaHasTheShapeOfThePicture() throws {
        let place = CGPoint(x: 0.6, y: 0.45)
        let mask = Self.mask(Self.radial(place.x, place.y, 0.06)) { $0.light.exposure = 1 }
        for source in [try EditRenderSource(url: try Fixtures.require(Fixtures.rw2)), try EditRenderSource(url: grey(orientation: 6)),
                       try EditRenderSource(url: dng(orientation: 8))] {
            for turns in 0..<4 {
                for wholeFrame in [false, true] {
                    var recipe = EditRecipe()
                    recipe.crop = .init(quarterTurns: turns, angle: 5, rect: CropRect(x: 0.2, y: 0.2, width: 0.65, height: 0.6))
                    let image = source.image(recipe: recipe, maxPixel: 500, wholeFrame: wholeFrame)
                    XCTAssertEqual(
                        source.area(of: mask, recipe: recipe, maxPixel: 500, wholeFrame: wholeFrame).extent.integral, image.extent.integral)
                    let shown = area(of: mask, source, recipe: recipe, maxPixel: 500, wholeFrame: wholeFrame)
                    let at = recipe.crop.shownPlace(ofPhoto: place, sourceSize: source.size, wholeFrame: wholeFrame)
                    XCTAssertEqual(shown.mean(at: at, radius: 1).x, 1, accuracy: 0.01)
                    XCTAssertEqual(shown.mean(at: CGPoint(x: 0.01, y: 0.01), radius: 1).x, 0, accuracy: 0.01)
                    XCTAssertTrue(stride(from: 3, to: shown.values.count, by: 4).allSatisfy { shown.values[$0] == 1 }, "Opaque")
                }
            }
        }
    }

    func testTheAreaIsTheSameAtEverySize() throws {
        let source = EditRenderSource(image: TestPictures.image(width: 2400, height: 1600) { _, _ in SIMD3(repeating: 0.4) })
        for shape in [Self.radial(0.4, 0.5, 0.2, softness: 0.6), .linear(LinearEdge(from: CGPoint(x: 0.2, y: 0.1), to: CGPoint(x: 0.7, y: 0.8))),
                      .brush(BrushStroke(points: [CGPoint(x: 0.2, y: 0.3), CGPoint(x: 0.6, y: 0.7)], size: 0.2)),
                      .picture(try Self.disc(0.5, 0.5, 0.2, width: 90, height: 60))] {
            let mask = EditMask(parts: [.init(shape)])
            let large = area(of: mask, source), small = area(of: mask, source, maxPixel: 300)
            XCTAssertEqual(large.width, 2400)
            XCTAssertEqual(small.width, 300)
            // One small pixel is eight by eight large ones.
            var furthest: Float = 0
            for y in stride(from: 0, to: 200, by: 3) {
                for x in stride(from: 0, to: 300, by: 3) {
                    var sum: Float = 0
                    for row in 0..<8 { for column in 0..<8 { sum += large[x * 8 + column, y * 8 + row].x } }
                    furthest = max(furthest, abs(sum / 64 - small[x, y].x))
                }
            }
            XCTAssertLessThan(furthest, 0.08, "\(shape)")
        }
    }

    // MARK: Light

    func testMaskLightBringsBackTheSky() throws {
        let url = try Fixtures.require(Fixtures.rw2)
        // The photo has no blown sky of its own: two stops brighter, parts of it are white.
        let bright = EditRecipe.with { $0.light.exposure = 2 }
        var saved = bright
        saved.masks = [Self.mask(.linear(LinearEdge(from: CGPoint(x: 0.5, y: 0.7), to: CGPoint(x: 0.5, y: 0.9)))) { $0.light.exposure = -2 }]
        for (name, source) in [("RW2", try EditRenderSource(url: url)), ("copy", try TestPictures.editingCopy(of: linked(url)))] {
            let blown = source.image(recipe: bright, maxPixel: 1200)
            let finished = blown.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: -2])
            let before = pixels(blown), late = pixels(finished), new = pixels(source.image(recipe: saved, maxPixel: 1200))
            let shot = pixels(source.image(recipe: EditRecipe(), maxPixel: 1200))
            var places: [(Int, Int)] = []
            for y in 0..<(before.height * 6 / 10) {
                for x in 0..<before.width where before[x, y].min() > 0.97 { places.append((x, y)) }
            }
            XCTAssertGreaterThan(places.count, 500)
            func spread(_ p: ColorDifference.Pixels) -> Float {
                let values = places.map { ColorDifference.Pixels.brightness(p[$0.0, $0.1]) }
                let mean = values.reduce(0, +) / Float(values.count)
                return (values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Float(values.count)).squareRoot()
            }
            XCTAssertGreaterThan(spread(new), spread(late) * 3, name)
            XCTAssertGreaterThan(spread(new), spread(shot) * 0.8, name)
        }
    }

    func testEveryLightSliderWorksInAnArea() throws {
        let rw2 = try EditRenderSource(url: try Fixtures.require(Fixtures.rw2))
        for source in [rw2, EditRenderSource(image: texture)] {
            let before = pixels(source.image(recipe: EditRecipe(), maxPixel: 500))
            let edits: [(String, (inout EditMask) -> Void)] = [
                ("exposure", { $0.light.exposure = 1 }), ("contrast", { $0.light.contrast = 80 }),
                ("highlights", { $0.light.highlights = -80 }), ("shadows", { $0.light.shadows = 80 }),
                ("whites", { $0.light.whites = 80 }), ("blacks", { $0.light.blacks = 80 }),
                ("temperature", { $0.color.temperature = 60 }), ("tint", { $0.color.tint = 60 }),
                ("vibrance", { $0.color.vibrance = 80 }), ("saturation", { $0.color.saturation = -80 }),
                ("sharpness", { $0.detail.sharpness = 90 }), ("noise", { $0.detail.noiseReduction = 90 }),
            ]
            for (name, edit) in edits {
                let after = pixels(source.image(
                    recipe: .with { $0.masks = [Self.mask(Self.radial(0.5, 0.5, 0.25), edit: edit)] }, maxPixel: 500))
                XCTAssertGreaterThan(after.largestDifference(to: before), 0.02, name)
                XCTAssertLessThan(after.largestDifference(to: before) { hypot($0.x - 0.5, ($0.y - 0.5) / 1.5) > 0.27 }, 0.002, name)
            }
            // Warmer is more red and less blue; more tint is more magenta.
            func centre(_ edit: @escaping (inout EditMask) -> Void) -> SIMD3<Float> {
                pixels(source.image(recipe: .with { $0.masks = [Self.mask(Self.radial(0.5, 0.5, 0.3), edit: edit)] }, maxPixel: 500))
                    .mean(at: CGPoint(x: 0.5, y: 0.5), radius: 20)
            }
            let plain = centre { _ in }, warm = centre { $0.color.temperature = 60 }, magenta = centre { $0.color.tint = 60 }
            XCTAssertGreaterThan(warm.x - warm.z, plain.x - plain.z + 0.05)
            XCTAssertLessThan(magenta.y - magenta.x, plain.y - plain.x - 0.02)
        }
    }

    func testAMaskOnAnOlderEditKeepsItsOlderTone() throws {
        let text = #"{"version":1,"light":{"highlights":-70,"shadows":40,"contrast":20}}"#
        let older = try JSONDecoder().decode(EditRecipe.self, from: Data(text.utf8))
        let source = try EditRenderSource(url: try Fixtures.require(Fixtures.rw2))
        var masked = older
        masked.masks = [Self.mask(Self.radial(0.3, 0.4, 0.15)) { $0.light.exposure = 1 }]
        XCTAssertTrue(masked.usesOlderTone)
        let before = pixels(source.image(recipe: older, maxPixel: 600)), after = pixels(source.image(recipe: masked, maxPixel: 600))
        // The older tone looks at the pixels around each one, a few pixels far.
        XCTAssertLessThan(after.largestDifference(to: before) { hypot($0.x - 0.3, ($0.y - 0.4) / 1.5) > 0.2 }, 0.004)
        XCTAssertGreaterThan(after.largestDifference(to: before), 0.1)
    }

    // MARK: The area

    func testEveryPartAndInverted() throws {
        let source = EditRenderSource(image: texture)
        func values(_ mask: EditMask, _ places: [(Double, Double)]) -> [Float] {
            let area = area(of: mask, source)
            return places.map { area.mean(at: CGPoint(x: $0.0, y: $0.1), radius: 0).x }
        }
        func check(_ parts: [EditMask.Part], _ expected: [((Double, Double), Float)], line: UInt = #line) {
            var mask = EditMask(parts: parts)
            for (got, (place, wanted)) in zip(values(mask, expected.map(\.0)), expected) {
                XCTAssertEqual(got, wanted, accuracy: 0.03, "\(place)", line: line)
            }
            mask.isInverted = true
            for (got, (place, wanted)) in zip(values(mask, expected.map(\.0)), expected) {
                XCTAssertEqual(got, 1 - wanted, accuracy: 0.03, "\(place), inverted", line: line)
            }
        }
        // 900 × 600: a distance of 0.1 of the long edge is 0.1 across and 0.15 down.
        check([.init(.linear(LinearEdge(from: CGPoint(x: 0.2, y: 0.5), to: CGPoint(x: 0.6, y: 0.5))))],
              [((0.05, 0.1), 1), ((0.2, 0.9), 1), ((0.4, 0.5), 0.5), ((0.3, 0.2), 0.844), ((0.6, 0.5), 0), ((0.9, 0.5), 0)])
        let ellipse = RadialEdge(centre: CGPoint(x: 0.5, y: 0.5), radiusX: 0.3, radiusY: 0.1, softness: 0.5)
        check([.init(.radial(ellipse))],
              [((0.5, 0.5), 1), ((0.6, 0.5), 1), ((0.725, 0.5), 0.5), ((0.5, 0.6125), 0.5), ((0.5, 0.68), 0), ((0.85, 0.5), 0)])
        // A quarter turn clockwise: long down, short across.
        check([.init(.radial(RadialEdge(centre: ellipse.centre, radiusX: 0.3, radiusY: 0.1, angle: 90, softness: 0.5)))],
              [((0.575, 0.5), 0.5), ((0.5, 0.8375), 0.5), ((0.62, 0.5), 0)])
        // And a part of it, to see that it goes clockwise: from the top left to the bottom right.
        check([.init(.radial(RadialEdge(centre: ellipse.centre, radiusX: 0.3, radiusY: 0.05, angle: 45, softness: 0)))],
              [((0.6, 0.65), 1), ((0.4, 0.35), 1), ((0.6, 0.35), 0), ((0.4, 0.65), 0)])
        // The brush: full up to 65 % of its radius.
        let stroke = BrushStroke(points: [CGPoint(x: 0.3, y: 0.5), CGPoint(x: 0.7, y: 0.5)], size: 0.2)
        check([.init(.brush(stroke))],
              [((0.5, 0.5), 1), ((0.5, 0.5 + 0.06 * 1.5), 1), ((0.5, 0.5 + 0.0825 * 1.5), 0.5), ((0.5, 0.5 + 0.105 * 1.5), 0),
               ((0.22, 0.5), 0.63), ((0.19, 0.5), 0)])
        // Parts in their order: what is taken away can come back.
        let circle = Self.radial(0.5, 0.5, 0.2, softness: 0), left = EditMask.Shape.linear(
            LinearEdge(from: CGPoint(x: 0.499, y: 0.5), to: CGPoint(x: 0.501, y: 0.5)))
        let dot = EditMask.Shape.brush(BrushStroke(points: [CGPoint(x: 0.4, y: 0.5)], size: 0.06))
        let picture = EditMask.Shape.picture(try Self.disc(0.6, 0.5, 0.03))
        let places = [(0.4, 0.5), (0.45, 0.65), (0.6, 0.5), (0.55, 0.65), (0.9, 0.5)]
        func plain(_ wanted: Float...) -> [((Double, Double), Float)] { Array(zip(places, wanted)) }
        check([.init(circle)], plain(1, 1, 1, 1, 0))
        check([.init(circle), .init(left, adds: false)], plain(0, 0, 1, 1, 0))
        check([.init(circle), .init(left, adds: false), .init(dot)], plain(1, 0, 1, 1, 0))
        check([.init(circle), .init(left, adds: false), .init(dot), .init(picture, adds: false)], plain(1, 0, 0, 1, 0))
        check([.init(picture), .init(dot), .init(picture, adds: false), .init(circle), .init(dot, adds: false)], plain(0, 1, 1, 1, 0))
        check([.init(dot, adds: false)], plain(0, 0, 0, 0, 0))
        check([], plain(0, 0, 0, 0, 0))
    }

    /// The filters work only inside the bounds: a place outside them would keep nothing of its mask.
    func testNothingOfAnAreaIsOutsideItsBounds() throws {
        let radial = EditMask.Shape.radial(RadialEdge(centre: CGPoint(x: 0.6, y: 0.3), radiusX: 0.15, radiusY: 0.04, angle: 35, softness: 0))
        let linear = EditMask.Shape.linear(LinearEdge(from: CGPoint(x: 0.2, y: 0.5), to: CGPoint(x: 0.6, y: 0.5)))
        func brush(_ size: Double, _ points: CGPoint...) -> EditMask.Shape { .brush(BrushStroke(points: points, size: size)) }
        let disc = EditMask.Shape.picture(try Self.disc(0.4, 0.6, 0.1)), small = EditMask.Shape.picture(try Self.disc(0.7, 0.4, 0.05, width: 90, height: 60))
        let masks: [(String, [EditMask.Part], small: Bool)] = [
            ("radial", [.init(radial)], true), ("thin stroke", [.init(brush(0.01, CGPoint(x: 0.3, y: 0.3), CGPoint(x: 0.5, y: 0.4)))], true),
            ("wide stroke", [.init(brush(0.3, CGPoint(x: 0.7, y: 0.5)))], true), ("over the border", [.init(brush(0.2, CGPoint(x: 1, y: 0)))], true),
            ("picture", [.init(disc)], true), ("small picture", [.init(small)], true),
            ("several", [.init(disc), .init(radial, adds: false), .init(small), .init(linear, adds: false)], true),
            ("linear", [.init(linear)], false), ("only taken away", [.init(disc, adds: false)], true), ("none", [], true),
        ]
        let areas = MaskAreas(size: CGSize(width: 6000, height: 4000))
        for (name, parts, isSmall) in masks {
            for width in [90, 700, 2000] {
                let size = CGSize(width: width, height: width * 2 / 3), mask = EditMask(parts: parts)
                let bounds = areas.bounds(of: mask, size: size)
                XCTAssertEqual(bounds.width * bounds.height < 0.5 * size.width * size.height, isSmall, name)
                let shown = pixels(areas.image(of: mask, size: size))
                var outside: Float = 0
                for y in 0..<shown.height {
                    for x in 0..<shown.width where !bounds.contains(CGPoint(x: Double(x) + 0.5, y: Double(shown.height - y) - 0.5)) {
                        outside = max(outside, shown.values[(y * shown.width + x) * 4])
                    }
                }
                XCTAssertEqual(outside, 0, "\(name) at \(width)")
            }
        }
        var inverted = EditMask(parts: [.init(disc)])
        inverted.isInverted = true
        XCTAssertEqual(areas.bounds(of: inverted, size: CGSize(width: 300, height: 200)), CGRect(x: 0, y: 0, width: 300, height: 200))
    }

    func testAPictureThatCannotBeReadIsEmpty() throws {
        let source = EditRenderSource(image: texture)
        let huge = try XCTUnwrap(CGContext(
            data: nil, width: 9000, height: 60, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue)?.makeImage())
        let file = try Data(contentsOf: TestPictures.file(huge, self))
        for png in [Data(), Data("no picture".utf8), try Self.disc(0.5, 0.5, 0.2).png.prefix(60), file] {
            XCTAssertNil(MaskPicture(png: png).image())
            let mask = EditMask(parts: [.init(.picture(MaskPicture(png: png)))])
            XCTAssertEqual(area(of: mask, source).mean(at: CGPoint(x: 0.5, y: 0.5)).x, 0)
        }
        // Nor does a stroke that is nowhere near the photo.
        let far = BrushStroke(points: [CGPoint(x: 1e300, y: -1e300), CGPoint(x: -1e300, y: 0.5)], size: 0.1)
        XCTAssertEqual(area(of: EditMask(parts: [.init(.brush(far))]), source).mean(at: CGPoint(x: 0.5, y: 0.9)).x, 0)
        // It takes nothing away either.
        let mask = EditMask(parts: [.init(Self.radial(0.5, 0.5, 0.2)), .init(.picture(MaskPicture(png: Data())), adds: false)])
        XCTAssertEqual(area(of: mask, source).mean(at: CGPoint(x: 0.5, y: 0.5)).x, 1, accuracy: 0.01)
    }

    func testAMaskPictureKeepsItsNumbers() throws {
        // The numbers count, whatever colour space the grey picture says it has.
        for name in [CGColorSpace.linearGray, CGColorSpace.genericGrayGamma2_2] {
            let context = try XCTUnwrap(CGContext(
                data: nil, width: 2000, height: 1000, bitsPerComponent: 8, bytesPerRow: 2000,
                space: try XCTUnwrap(CGColorSpace(name: name)), bitmapInfo: CGImageAlphaInfo.none.rawValue))
            let bytes = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            for i in 0..<(2000 * 1000) { bytes[i] = i % 2000 < 1000 ? 100 : 200 }
            let picture = try XCTUnwrap(MaskPicture(try XCTUnwrap(context.makeImage())))
            let image = try XCTUnwrap(picture.image())
            XCTAssertEqual([image.width, image.height], [MaskPicture.longEdge, MaskPicture.longEdge / 2])
            let mask = EditMask(parts: [.init(.picture(picture))])
            let area = area(of: mask, EditRenderSource(image: TestPictures.image(width: 400, height: 200) { _, _ in SIMD3() }))
            XCTAssertEqual(area[100, 100].x, 100.0 / 255, accuracy: 0.003)
            XCTAssertEqual(area[300, 100].x, 200.0 / 255, accuracy: 0.003)
        }
        // A small one stays small.
        let small = try XCTUnwrap(try Self.disc(0.5, 0.5, 0.2, width: 90, height: 60).image())
        XCTAssertEqual([small.width, small.height], [90, 60])
    }

    func testSeveralMasksAddUp() {
        let source = EditRenderSource(image: TestPictures.image(width: 600, height: 400) { _, _ in SIMD3(repeating: 0.3) })
        let one = Self.mask(Self.radial(0.4, 0.5, 0.15)) { $0.light.exposure = 1 }
        let two = Self.mask(Self.radial(0.6, 0.5, 0.15)) { $0.light.exposure = 1 }
        let after = pixels(source.image(recipe: .with { $0.masks = [one, two] }, maxPixel: nil))
        func light(_ x: Double) -> Double { ColorDifference.lab(after.mean(at: CGPoint(x: x, y: 0.5))).x }
        XCTAssertEqual(light(0.35), light(0.65), accuracy: 0.2)
        XCTAssertGreaterThan(light(0.5), light(0.35) + 8)
        XCTAssertGreaterThan(light(0.35), light(0.05) + 8)
    }

    // MARK: One context for everything

    /// Core Image keeps its programs with the context. With several kernels in one Metal library it took the program of one
    /// for another, and the second mask gave a black picture (see `CIColorKernel.compiled`).
    func testEveryMaskAndLookInOneContext() throws {
        let source = EditRenderSource(image: texture), middle = CGPoint(x: 0.5, y: 0.5)
        let radial = Self.radial(0.5, 0.5, 0.25), brush = EditMask.Shape.brush(BrushStroke(points: [middle], size: 0.4))
        let linear = EditMask.Shape.linear(LinearEdge(from: CGPoint(x: 0.4, y: 0.7), to: CGPoint(x: 0.7, y: 0.9)))
        func light(_ shapes: EditMask.Shape...) -> EditMask { var m = EditMask(parts: shapes.map { .init($0) }); m.light.exposure = -1; return m }
        func tone(_ shape: EditMask.Shape) -> EditMask { Self.mask(shape) { $0.light.shadows = 40 } }
        var inverted = light(radial)
        inverted.isInverted = true
        let recipes: [(String, EditRecipe)] = [
            ("radial", light(radial)), ("linear", light(linear)), ("brush", light(brush)), ("radial and linear", light(radial, linear)),
            ("linear and radial", light(linear, radial)), ("radial and brush", light(radial, brush)), ("inverted", inverted),
            ("radial tone", tone(radial)), ("linear tone", tone(linear)),
        ].map { mask in (mask.0, EditRecipe.with { $0.masks = [mask.1] }) } + [
            ("tone", .with { $0.light.shadows = 40 }), ("mixer", .with { $0.mixer[.orange].saturation = -80 }),
            ("dehaze", .look { $0.dehaze = 50 }), ("toning", .look { $0.toning.all = .init(hue: 200, saturation: 80) }),
            ("clarity", .look { $0.clarity = 50 }), ("vignette", .look { $0.vignette = -80 }), ("grain", .look { $0.grain = 80 }),
        ]
        func colour(_ recipe: EditRecipe, _ context: CIContext) -> SIMD4<Float> {
            var value = SIMD4<Float>()
            context.render(
                source.image(recipe: recipe, maxPixel: nil), toBitmap: &value, rowBytes: 16, bounds: CGRect(x: 380, y: 260, width: 1, height: 1),
                format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
            return value
        }
        func context() -> CIContext { CIContext(options: [.cacheIntermediates: false]) }
        let alone = recipes.map { colour($0.1, context()) }
        XCTAssertTrue(alone.allSatisfy { $0.w == 1 })
        for (first, before) in recipes.enumerated() {
            for (second, after) in recipes.enumerated() where first != second {
                let both = context()
                _ = colour(before.1, both)
                let away = colour(after.1, both) - alone[second]
                XCTAssertLessThan(max(away.max(), -away.min()), 0.001, "\(after.0) after \(before.0)")
            }
        }
    }

    // MARK: Speed

    /// The areas of the tone sliders come from one small picture. When every mask looked for them on the full-size picture of
    /// the masks before it, each mask more took twice as long, and 20 never ended.
    func testTwentyMasksWithToneAtFullSize() async throws {
        let url = try Fixtures.require(Fixtures.rw2)
        let recipe = EditRecipe.with {
            $0.masks = (0..<20).map { index in
                let side = index % 2 == 0 ? 1.0 : -1.0
                return Self.mask(Self.radial(0.1 + 0.04 * Double(index), 0.5 + 0.3 * side, 0.2)) {
                    $0.light.shadows = 40 * side
                    $0.light.highlights = -40 * side
                    $0.light.contrast = 20
                }
            }
        }
        let exporter = try PhotoExporter(url: url), start = ContinuousClock.now
        let file = try await exporter.jpeg(recipe: recipe, longEdge: nil, keepsLocation: false)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(15))
        // And it is the picture that the screen shows.
        let source = try EditRenderSource(url: url), full = try XCTUnwrap(CIImage(data: file))
        XCTAssertEqual(full.extent.width, source.size.width)
        func screen(_ recipe: EditRecipe) -> CIImage { ColorDifference.reduced(source.image(recipe: recipe, maxPixel: 1500), long: 512) }
        let plain = try XCTUnwrap(ColorDifference.mean(
            ColorDifference.reduced(source.image(recipe: EditRecipe(), maxPixel: nil), long: 512), screen(EditRecipe())))
        let difference = try XCTUnwrap(ColorDifference.mean(ColorDifference.reduced(full, long: 512), screen(recipe)))
        XCTAssertLessThan(difference, plain + 0.5)
    }

    func testAnUndoneStrokeIsThereAtOnce() {
        _ = EditKernels.shared
        let areas = MaskAreas(size: CGSize(width: 1500, height: 1000)), size = CGSize(width: 300, height: 200)
        let strokes = (0..<15).map { row in
            EditMask.Part(.brush(BrushStroke(
                points: (0..<300).map { CGPoint(x: 0.1 + Double($0) / 400, y: 0.1 + Double(row) * 0.05 + 0.02 * sin(Double($0) / 9)) },
                size: 0.03)))
        }
        func time(_ parts: [EditMask.Part]) -> Duration {
            let start = ContinuousClock.now
            _ = areas.image(of: EditMask(parts: parts), size: size)
            return ContinuousClock.now - start
        }
        let all = (1...15).map { time(Array(strokes.prefix($0))) }.reduce(.zero, +)
        // The user draws one more, point by point, and takes strokes back.
        for count in stride(from: 5, through: 300, by: 5) {
            let growing = BrushStroke(points: (0..<count).map { CGPoint(x: 0.1 + Double($0) / 400, y: 0.9) }, size: 0.03)
            _ = time(strokes + [.init(.brush(growing))])
        }
        let undone = (5...15).reversed().map { time(Array(strokes.prefix($0))) }.reduce(.zero, +)
        XCTAssertLessThan(undone, all / 5)
    }

    func testALongWideStrokeIsQuickAndSoft() throws {
        let size = CGSize(width: 1536, height: 1024), source = EditRenderSource(image: TestPictures.image(width: 1536, height: 1024) { _, _ in SIMD3() })
        // The kernels compile here, not in the first stroke.
        _ = EditKernels.shared
        for (count, width) in [(600, 0.2), (1200, 0.4), (1200, 0.05)] {
            let points = (0..<count).map { CGPoint(x: 0.1 + 0.8 * Double($0) / Double(count), y: 0.5 + 0.03 * sin(Double($0) / 9)) }
            let mask = EditMask(parts: [.init(.brush(BrushStroke(points: points, size: width)))])
            let start = ContinuousClock.now
            _ = MaskAreas(size: size).image(of: mask, size: size)
            let time = ContinuousClock.now - start
            print("Picture engine, a stroke of \(count) points at size \(width): \(time)")
            // The goal is 0.15 s in a release build.
            XCTAssertLessThan(time, .milliseconds(700))
            // Each place against its distance to the whole line.
            let shown = area(of: mask, source), radius = width / 2 * size.width
            var furthest = 0.0
            for index in 0..<400 {
                let x = Double(index * 97 % 1536) + 0.5, y = Double(200 + index * 61 % 600) + 0.5
                var nearest = Double.infinity
                for k in 1..<count {
                    let ax = points[k - 1].x * size.width, ay = points[k - 1].y * size.height
                    let dx = points[k].x * size.width - ax, dy = points[k].y * size.height - ay
                    let t = min(max(((x - ax) * dx + (y - ay) * dy) / (dx * dx + dy * dy), 0), 1)
                    nearest = min(nearest, hypot(x - ax - t * dx, y - ay - t * dy))
                }
                let t = min(max((nearest / radius - 0.65) / 0.35, 0), 1)
                furthest = max(furthest, abs(Double(shown[Int(x), Int(y)].x) - (1 - t * t * (3 - 2 * t))))
            }
            XCTAssertLessThan(furthest, 0.06, "\(count) points at size \(width)")
        }
        // Every width has the same soft edge: full up to 65 % of the radius, then a smoothstep to 0. Also at the border.
        for size in [0.02, 0.05, 0.1, 0.2, 0.4] {
            let line = BrushStroke(points: [CGPoint(x: -0.2, y: 0.5), CGPoint(x: 1.2, y: 0.5)], size: size)
            let shown = area(of: EditMask(parts: [.init(.brush(line))]), source), radius = size / 2 * 1536
            for x in [0, 700, 1535] {
                for y in 0..<512 {
                    let t = min(max((abs(Double(y) + 0.5 - 512) / radius - 0.65) / 0.35, 0), 1)
                    let wanted = Float(1 - t * t * (3 - 2 * t))
                    XCTAssertEqual(shown[x, y].x, wanted, accuracy: size < 0.05 ? 0.12 : 0.03, "size \(size), \(x), \(y)")
                }
            }
        }
    }

    func testMaskAndLookTimings() throws {
        // Not a pass/fail gate: prints the times the report quotes (2400 px long edge, Metal context).
        let url = try Fixtures.require(Fixtures.rw2)
        let context = CIContext(mtlDevice: try XCTUnwrap(MTLCreateSystemDefaultDevice()), options: [.cacheIntermediates: true])
        var start = ContinuousClock.now
        func render(_ image: CIImage) {
            _ = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
        render(EditRenderer.warmUpImage())
        let warmUp = ContinuousClock.now - start
        let source = try EditRenderSource(url: url)
        var look = EditRecipe.look {
            $0.curve = [.init(x: 0, y: 0.05), .init(x: 0.5, y: 0.55), .init(x: 1, y: 0.97)]
            $0.toning.shadows = .init(hue: 220, saturation: 20)
            $0.dehaze = 20
            $0.clarity = 20
            $0.vignette = -20
            $0.grain = 20
        }
        look.mixer[.green].saturation = -30
        let masks = [
            Self.everyTool(.picture(try Self.disc(0.3, 0.4, 0.2, width: 1536, height: 1024))),
            Self.everyTool(.linear(LinearEdge(from: CGPoint(x: 0.5, y: 0), to: CGPoint(x: 0.5, y: 0.5))),
                           .brush(BrushStroke(points: (0..<200).map { CGPoint(x: Double($0) / 250, y: 0.6) }, size: 0.1))),
        ]
        let light = [Self.mask(masks[0].parts[0].shape) { $0.light = masks[0].light; $0.color = masks[0].color },
                     Self.mask(masks[1].parts[0].shape) { $0.light = masks[1].light }]
        var both = look
        both.masks = light
        var all = look
        all.masks = masks
        for (name, recipe) in [("plain", EditRecipe()), ("mixer and look", look), ("and two masks", both), ("and two masks with detail", all)] {
            var frames: [Duration] = []
            for step in 0..<16 {
                var recipe = recipe
                recipe.light.exposure = Double(step) * 0.02
                recipe.light.shadows = Double(step)
                start = .now
                render(source.image(recipe: recipe, maxPixel: 2400))
                frames.append(ContinuousClock.now - start)
            }
            let sorted = frames.dropFirst().sorted()
            print("Picture engine, \(name): first \(frames[0]), median \(sorted[sorted.count / 2]), p90 \(sorted[sorted.count * 9 / 10])")
        }
        print("Picture engine, warm-up: \(warmUp)")
    }
}
