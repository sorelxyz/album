import CoreImage
import Foundation
import RollCore
@testable import RollIngest
import XCTest

/// The tone sliders on the light of a photo (`LightTone`), and the edits from before them.
final class LightToneTests: XCTestCase {
    private let context = CIContext()

    private func recipe(_ edit: (inout EditRecipe) -> Void) -> EditRecipe {
        var recipe = EditRecipe()
        edit(&recipe)
        return recipe
    }

    /// The same sliders in an edit from before.
    private func older(_ recipe: EditRecipe) throws -> EditRecipe {
        var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(recipe)) as? [String: Any])
        fields["version"] = 1
        return try JSONDecoder().decode(EditRecipe.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    /// RGBA, sRGB with its curve, 0 to 1, the top row first.
    private func pixels(_ image: CIImage) -> [SIMD4<Float>] {
        let extent = image.extent.integral, width = Int(extent.width), height = Int(extent.height)
        var values = [SIMD4<Float>](repeating: .zero, count: width * height)
        values.withUnsafeMutableBytes {
            context.render(
                image, toBitmap: $0.baseAddress!, rowBytes: width * 16, bounds: extent, format: .RGBAf,
                colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
        return values
    }

    private func largestDifference(_ a: [SIMD4<Float>], _ b: [SIMD4<Float>]) -> Float {
        guard a.count == b.count else { return .infinity }
        var largest: Float = 0
        for (a, b) in zip(a, b) {
            let difference: SIMD4<Float> = a - b
            largest = max(largest, difference.max(), -difference.min())
        }
        return largest
    }

    private func luminance(_ p: SIMD4<Float>) -> Double { 0.2126 * Double(p.x) + 0.7152 * Double(p.y) + 0.0722 * Double(p.z) }

    private func spread(_ values: [Double]) -> Double {
        let mean = values.reduce(0, +) / Double(values.count)
        return (values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)).squareRoot()
    }

    /// How alike two series rise and fall: 1 is the same shape.
    private func likeness(_ a: [Double], _ b: [Double]) -> Double {
        let ma = a.reduce(0, +) / Double(a.count), mb = b.reduce(0, +) / Double(b.count)
        let shared = zip(a, b).reduce(0) { $0 + ($1.0 - ma) * ($1.1 - mb) } / Double(a.count)
        return shared / max(spread(a) * spread(b), 1e-9)
    }

    // MARK: RAW

    func testHighlightsBringBackWhatTheSensorRecorded() throws {
        let source = try EditRenderSource(url: try Fixtures.require(Fixtures.rw2))
        // The photo has no blown light of its own. Two stops brighter, a third of it is white in the decoder's picture,
        // and the photo as it was shot says what is in there.
        let bright = recipe { $0.light.exposure = 2 }
        let saved = recipe {
            $0.light.exposure = 2
            $0.light.highlights = -100
        }
        func look(_ recipe: EditRecipe) -> [SIMD4<Float>] { pixels(source.image(recipe: recipe, maxPixel: 1200)) }
        let truth = look(EditRecipe()), blown = look(bright), new = look(saved), old = look(try older(saved))
        let white = blown.indices.filter { max(blown[$0].x, blown[$0].y, blown[$0].z) > 0.985 }
        XCTAssertGreaterThan(white.count, blown.count / 5)

        let shape = white.map { luminance(truth[$0]) }
        let newShape = likeness(white.map { luminance(new[$0]) }, shape)
        let oldShape = likeness(white.map { luminance(old[$0]) }, shape)
        print(String(format: "LightTone highlights: likeness %.3f, older %.3f", newShape, oldShape))
        XCTAssertGreaterThan(newShape, 0.88)
        XCTAssertGreaterThan(newShape, oldShape + 0.1, "older \(oldShape)")
        // The colour comes back too: red against blue, as it was shot.
        func warmth(_ picture: [SIMD4<Float>]) -> Double {
            white.reduce(0) { $0 + Double(picture[$1].x - picture[$1].z) } / Double(white.count)
        }
        XCTAssertGreaterThan(warmth(new), warmth(blown) + 0.05)
        XCTAssertLessThan(warmth(new), warmth(truth) + 0.02)
        // Nearly nothing is still white.
        let left = white.filter { min(new[$0].x, new[$0].y, new[$0].z) > 0.985 }.count
        XCTAssertLessThan(Double(left), 0.02 * Double(white.count))
    }

    func testAnOlderEditLooksAsItDid() throws {
        let url = try Fixtures.require(Fixtures.rw2)
        let source = try EditRenderSource(url: url)
        let edit = try older(recipe {
            $0.light.contrast = 30
            $0.light.highlights = -60
            $0.light.shadows = 40
            $0.light.whites = 20
            $0.light.blacks = -20
            $0.color.vibrance = 20
        })
        // The decoder's picture with the filters that were always there, set by hand.
        let raw = try XCTUnwrap(CIRAWFilter(imageURL: url))
        raw.scaleFactor = 0.1
        let plain = try XCTUnwrap(raw.outputImage)
        let tones = CIFilter(name: "CIHighlightShadowAdjust", parameters: [
            kCIInputImageKey: plain.clampedToExtent(), "inputHighlightAmount": 0.4, "inputShadowAmount": 0.4, "inputRadius": 1,
        ])?.outputImage?.cropped(to: plain.extent)
        let curve = CIFilter(name: "CIToneCurve", parameters: [
            kCIInputImageKey: try XCTUnwrap(tones),
            "inputPoint0": CIVector(x: 0, y: -0.024), "inputPoint1": CIVector(x: 0.25, y: 0.218),
            "inputPoint2": CIVector(x: 0.5, y: 0.5), "inputPoint3": CIVector(x: 0.75, y: 0.782),
            "inputPoint4": CIVector(x: 1, y: 1.024),
        ])?.outputImage
        let expected = CIFilter(name: "CIVibrance", parameters: [
            kCIInputImageKey: try XCTUnwrap(curve), "inputAmount": 0.2,
        ])?.outputImage
        let before = pixels(try XCTUnwrap(expected)), now = pixels(source.image(recipe: edit, maxPixel: 600))
        XCTAssertEqual(before.count, now.count)
        XCTAssertLessThan(largestDifference(before, now), 0.004)

        var new = edit
        new.useCurrentTone()
        XCTAssertNotEqual(pixels(source.image(recipe: new, maxPixel: 600)), now)
    }

    func testTheToneIsTheSameAtEverySize() throws {
        // The preview, the thumbnail and the export show one picture.
        let source = try EditRenderSource(url: try Fixtures.require(Fixtures.rw2))
        for (name, edit) in [
            ("highlights", recipe { $0.light.exposure = 2; $0.light.highlights = -100 }),
            ("shadows", recipe { $0.light.exposure = -2; $0.light.shadows = 100 }),
            ("all", recipe {
                $0.light.highlights = -70
                $0.light.shadows = 70
                $0.light.whites = 40
                $0.light.blacks = -40
                $0.light.contrast = 40
            }),
        ] {
            // The decoder's own small picture differs a little from its large one; that much is allowed on top.
            let plain = try XCTUnwrap(ColorDifference.mean(
                ColorDifference.reduced(source.image(recipe: EditRecipe(), maxPixel: 4800), long: 512),
                ColorDifference.reduced(source.image(recipe: EditRecipe(), maxPixel: 1200), long: 512)))
            let edited = try XCTUnwrap(ColorDifference.mean(
                ColorDifference.reduced(source.image(recipe: edit, maxPixel: 4800), long: 512),
                ColorDifference.reduced(source.image(recipe: edit, maxPixel: 1200), long: 512)))
            print(String(format: "LightTone sizes, %@: unedited %.2f, edited %.2f", name, plain, edited))
            XCTAssertLessThan(edited, plain + 1, name)
        }
    }

    /// A small picture of a JPEG or an editing copy came out with black areas while the tone kernels shared one Metal
    /// library (see `CIColorKernel.compiled`).
    func testASmallPictureHasTheToneOfALargeOne() throws {
        let jpeg = try Fixtures.require(Fixtures.directory.appendingPathComponent("face-armstrong.jpg"))
        let raw = try makeTemporaryDirectory(self).appendingPathComponent("photo.RW2")
        try FileManager.default.copyItem(at: try Fixtures.require(Fixtures.rw2), to: raw)
        for (name, source) in [("JPEG", try EditRenderSource(url: jpeg)), ("copy", try TestPictures.editingCopy(of: raw))] {
            for edit in [EditRecipe.with { $0.light.shadows = 60 }, .with { $0.light.highlights = -80; $0.light.contrast = 40 }] {
                for size in [160, 320] {
                    func difference(_ recipe: EditRecipe) throws -> Double {
                        try XCTUnwrap(ColorDifference.mean(
                            ColorDifference.reduced(source.image(recipe: recipe, maxPixel: size), long: 160),
                            ColorDifference.reduced(source.image(recipe: recipe, maxPixel: 1280), long: 160)))
                    }
                    // What the smaller render itself costs, and a little for the tone.
                    XCTAssertLessThan(try difference(edit), try difference(EditRecipe()) + 0.5, "\(name) at \(size)")
                }
            }
        }
    }

    func testSlidersAtZeroChangeNothing() throws {
        XCTAssertNil(LightTone(EditRecipe.Light()))
        var hidden = EditRecipe.Light()
        hidden.highlights = -100
        hidden.enabled = false
        XCTAssertNil(LightTone(hidden))
        // The filter of the last recipe does not stay in the decoder.
        let source = try EditRenderSource(url: try Fixtures.require(Fixtures.rw2))
        let before = pixels(source.image(recipe: EditRecipe(), maxPixel: 300))
        XCTAssertNotEqual(pixels(source.image(recipe: recipe { $0.light.shadows = 100 }, maxPixel: 300)), before)
        XCTAssertEqual(pixels(source.image(recipe: EditRecipe(), maxPixel: 300)), before)
    }

    // MARK: The curves

    func testABrighterPlaceStaysTheBrighterOne() throws {
        // Every mix of sliders at their ends, on light from black to four stops above white.
        XCTAssertTrue(LightTone.isAvailable)
        let count = 512
        var ramp = [SIMD4<Float>]()
        for index in 0..<count { let l = Float(exp2(-10 + 14 * Double(index) / Double(count - 1))); ramp.append(SIMD4(l, l, l, 1)) }
        let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        let image = CIImage(
            bitmapData: ramp.withUnsafeBytes { Data($0) }, bytesPerRow: count * 16, size: CGSize(width: count, height: 1),
            format: .RGBAf, colorSpace: linear)
        let exact = CIContext(options: [.workingFormat: CIFormat.RGBAf])
        let ends = [-100.0, 0, 100]
        for mix in 0..<243 {
            var light = EditRecipe.Light()
            light.highlights = ends[mix % 3]
            light.shadows = ends[mix / 3 % 3]
            light.whites = ends[mix / 9 % 3]
            light.blacks = ends[mix / 27 % 3]
            light.contrast = ends[mix / 81 % 3]
            guard let tone = LightTone(light) else { continue }
            for kind in [LightTone.Light.scene, .finished] {
                var values = [SIMD4<Float>](repeating: .zero, count: count)
                let toned = try XCTUnwrap(tone.applyFlat(to: image, light: kind))
                values.withUnsafeMutableBytes {
                    exact.render(
                        toned, toBitmap: $0.baseAddress!, rowBytes: count * 16, bounds: image.extent, format: .RGBAf,
                        colorSpace: linear)
                }
                let falls = (1..<count).filter { values[$0].y < values[$0 - 1].y * 0.9999 }
                XCTAssertTrue(falls.isEmpty, "\(light), \(kind): falls at \(falls.count) places from \(falls.first ?? 0)")
            }
        }
    }

    func testNoRimOfLightAlongAnEdge() throws {
        // A dark wall against a bright sky, both even: with highlights down and shadows up each side stays even.
        let width = 1200, height = 400
        var values = [SIMD4<Float>]()
        for _ in 0..<height { for x in 0..<width { let l: Float = x < width / 2 ? 0.02 : 1.6; values.append(SIMD4(l, l, l, 1)) } }
        let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        let image = CIImage(
            bitmapData: values.withUnsafeBytes { Data($0) }, bytesPerRow: width * 16,
            size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: linear)
        var light = EditRecipe.Light()
        light.highlights = -100
        light.shadows = 100
        let toned = pixels(MaskLight.apply(try XCTUnwrap(LightTone(light)), [], to: image, light: .scene))
        let row = Array(toned[(height / 2 * width)..<(height / 2 * width + width)]).map { Double($0.y) }
        // Two pixels at the edge itself are left out.
        let wall = row[0..<(width / 2 - 2)], sky = row[(width / 2 + 2)...]
        XCTAssertLessThan(wall.max()! - wall.min()!, 0.04)
        XCTAssertLessThan(sky.max()! - sky.min()!, 0.04)
        XCTAssertGreaterThan(sky.min()!, wall.max()! + 0.2)
    }

    // MARK: Finished pictures

    func testHighlightsOfAFinishedPictureKeepWhiteLight() throws {
        // Fine texture just below white, next to plain white: grey is no detail.
        let width = 600, height = 300
        var values = [SIMD4<Float>]()
        for y in 0..<height {
            for x in 0..<width {
                let l: Float = x < width / 2 ? 1 : ((x / 3 + y / 3) % 2 == 0 ? 0.62 : 0.74)
                values.append(SIMD4(l, l, l, 1))
            }
        }
        let image = CIImage(
            bitmapData: values.withUnsafeBytes { Data($0) }, bytesPerRow: width * 16,
            size: CGSize(width: width, height: height), format: .RGBAf,
            colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!)
        let source = EditRenderSource(image: image)
        func parts(_ recipe: EditRecipe) -> (white: Double, texture: [Double]) {
            let all = pixels(source.image(recipe: recipe, maxPixel: nil))
            let row = Array(all[(150 * width)..<(151 * width)]).map { Double($0.y) }
            return (row[100], Array(row[400..<560]))
        }
        let down = recipe { $0.light.highlights = -100 }
        let before = parts(EditRecipe()), after = parts(down), old = parts(try older(down))
        XCTAssertGreaterThan(after.white, 0.93)
        XCTAssertLessThan(old.white, 0.9)
        XCTAssertLessThan(after.texture.max()!, before.texture.max()! - 0.05)
        XCTAssertGreaterThan(spread(after.texture), spread(before.texture) * 0.8)
    }

    // MARK: The enhanced decoder

    func testWhichDecoderAFileGets() {
        // The system prefers the newest one, unless it says another.
        func choose(_ names: [String], preferred: String? = nil) -> [String?] {
            let chosen = RAWVersion.choose(
                from: names.map(CIRAWDecoderVersion.init(rawValue:)),
                preferred: (preferred ?? names.last).map(CIRAWDecoderVersion.init(rawValue:)), enhanced: RAWVersion.enhanced)
            return [chosen.standard?.rawValue, chosen.enhanced?.rawValue]
        }
        XCTAssertEqual(choose(["7", "8"]), ["8", nil])
        XCTAssertEqual(choose(["7", "8", "9"]), ["8", "9"])
        XCTAssertEqual(choose(["8.dng", "9.dng"]), ["8.dng", "9.dng"])
        // A version nobody knows yet changes nothing.
        XCTAssertEqual(choose(["8", "9", "10"]), ["8", "9"])
        XCTAssertEqual(choose(["9"]), [nil, "9"])
        // As today, also where the system does not prefer its newest one.
        XCTAssertEqual(choose(["6", "7", "8"], preferred: "7"), ["7", nil])
        XCTAssertEqual(choose([]), [nil, nil])
    }

    func testEnhancedUsesTheOtherDecoderOnlyWhenAskedFor() throws {
        let url = try Fixtures.require(Fixtures.rw2)
        // Version 7 stands in: this system may not have version 9.
        let source = try EditRenderSource(url: url, enhancedVersion: 7)
        XCTAssertTrue(source.supportsEnhanced)
        func look(_ source: EditRenderSource, _ recipe: EditRecipe) -> [SIMD4<Float>] {
            pixels(source.image(recipe: recipe, maxPixel: 600))
        }
        let on = recipe { $0.detail.enhanced = true }
        let raw = try XCTUnwrap(CIRAWFilter(imageURL: url))
        raw.decoderVersion = try XCTUnwrap(raw.supportedDecoderVersions.first { $0.rawValue == "7" })
        raw.scaleFactor = 0.1
        let standard = look(source, EditRecipe()), enhanced = look(source, on)
        // The renderer sets the white balance the filter has already, which rounds a little.
        let itself = largestDifference(enhanced, pixels(try XCTUnwrap(raw.outputImage)))
        let other = largestDifference(enhanced, standard)
        print("Enhanced: to its own decoder \(itself), to the standard one \(other)")
        XCTAssertLessThan(itself, 0.004)
        XCTAssertGreaterThan(other, 0.02)
        XCTAssertEqual(look(source, EditRecipe()), standard)
        XCTAssertEqual(look(source, on.applying(sectionsVisible: [.light])), standard)
        // The other sliders work with it.
        XCTAssertNotEqual(look(source, recipe { $0.detail.enhanced = true; $0.light.shadows = 80 }), enhanced)

        // A system or a camera without it: the photo as it was.
        let without = try EditRenderSource(url: url, enhancedVersion: 6)
        XCTAssertFalse(without.supportsEnhanced)
        XCTAssertEqual(look(without, on), look(without, EditRecipe()))
    }
}
