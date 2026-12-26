import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import Metal
import RollCore
@testable import RollIngest
import UniformTypeIdentifiers
import XCTest

/// The small copy that stands in for an original: it looks like it with every kind of recipe, it is small, and a cut or
/// changed file is never taken for a good one.
final class EditingCopyTests: XCTestCase {
    private let context = CIContext(options: [.cacheIntermediates: false])

    // MARK: Material

    private static let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("EditingCopyTests-\(UUID().uuidString)", isDirectory: true)

    /// The copy of the RW2 fixture, made once for all tests.
    private static let fixtureCopy = Result {
        let url = folder.appendingPathComponent("fixture.heic")
        try EditingCopy.write(from: Fixtures.rw2, contentHash: contentHash(of: Fixtures.rw2), to: url)
        return url
    }

    override class func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    private func rw2() throws -> (original: EditRenderSource, copy: EditRenderSource) {
        let url = try Fixtures.require(Fixtures.rw2)
        return (try EditRenderSource(url: url), try EditRenderSource(editingCopy: Self.fixtureCopy.get()))
    }

    private func made(from original: URL) throws -> (original: EditRenderSource, copy: EditRenderSource, file: URL) {
        let file = original.deletingPathExtension().appendingPathExtension("copy")
        let hash = try contentHash(of: original)
        try EditingCopy.write(from: original, contentHash: hash, to: file)
        XCTAssertTrue(EditingCopy.check(file, contentHash: hash))
        return (try EditRenderSource(url: original), try EditRenderSource(editingCopy: file), file)
    }

    /// A picture with soft tones, strong colours, fine lines and some grain.
    private func picture(width: Int, height: Int, space: CFString = CGColorSpace.sRGB, alpha: Bool = false) throws -> CGImage {
        let cg = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: try XCTUnwrap(CGColorSpace(name: space)),
            bitmapInfo: (alpha ? CGImageAlphaInfo.premultipliedLast : .noneSkipLast).rawValue))
        let w = Double(width), h = Double(height)
        func fill(_ r: Double, _ g: Double, _ b: Double, _ rect: CGRect) {
            cg.setFillColor(CGColor(colorSpace: cg.colorSpace!, components: [r, g, b, 1])!)
            cg.fill(rect)
        }
        let columns = 160
        for x in 0..<columns {
            let shade = Double(x) / Double(columns - 1)
            fill(shade, shade, shade, CGRect(x: w * Double(x) / 160, y: h * 0.6, width: w / 160 + 1, height: h * 0.4))
            fill(0.9 * shade, 0.3 + 0.3 * shade, 0.8 - 0.7 * shade,
                 CGRect(x: w * Double(x) / 160, y: h * 0.3, width: w / 160 + 1, height: h * 0.3))
        }
        let strong = [[1, 0, 0], [0, 1, 0], [0, 0, 1], [1, 0.8, 0], [0.8, 0.55, 0.4], [0.1, 0.1, 0.12]]
        for (index, c) in strong.enumerated() {
            fill(c[0], c[1], c[2], CGRect(x: w * Double(index) / 6, y: 0, width: w / 6 + 1, height: h * 0.3))
        }
        for line in 0..<40 {
            fill(0.2, 0.25, 0.2, CGRect(x: w * 0.1 + Double(line * 9), y: h * 0.4, width: 3, height: h * 0.4))
        }
        if alpha { cg.clear(CGRect(x: 0, y: 0, width: w / 2, height: h / 2)) }
        return try XCTUnwrap(cg.makeImage())
    }

    private func write(_ image: CGImage, _ type: UTType, _ name: String, orientation: Int = 1) throws -> URL {
        let url = try makeTemporaryDirectory(self).appendingPathComponent(name)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [
            kCGImageDestinationLossyCompressionQuality: 0.95, kCGImagePropertyOrientation: orientation,
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func dng(width: Int = 3600, height: Int = 2400, orientation: UInt16 = 1) throws -> URL {
        let url = try makeTemporaryDirectory(self).appendingPathComponent("photo.dng")
        try SyntheticDNG.scene(width: width, height: height, orientation: orientation).write(to: url)
        return url
    }

    private func recipe(_ edit: (inout EditRecipe) -> Void) -> EditRecipe {
        var recipe = EditRecipe()
        edit(&recipe)
        return recipe
    }

    // MARK: It looks like the original

    /// Every kind of edit, with the largest mean difference it may show.
    private func edits(asShot: Double) -> [(name: String, limit: Double, recipe: EditRecipe)] {
        [
            ("no edit", 1.5, EditRecipe()),
            ("exposure +2", 3, recipe { $0.light.exposure = 2 }),
            ("exposure -2", 3, recipe { $0.light.exposure = -2 }),
            ("normal mix", 3, recipe {
                $0.light.exposure = 0.5
                $0.light.contrast = 15
                $0.light.highlights = -40
                $0.light.shadows = 25
                $0.color.temperature = asShot + 300
                $0.color.vibrance = 15
            }),
            ("warmer 800 K", 4, recipe { $0.color.temperature = asShot + 800 }),
            ("cooler 800 K", 4, recipe { $0.color.temperature = asShot - 800 }),
            ("highlights -100", 4, recipe { $0.light.highlights = -100 }),
            ("highlights +100", 4, recipe { $0.light.highlights = 100 }),
            ("shadows -100", 4, recipe { $0.light.shadows = -100 }),
            ("shadows +100", 4, recipe { $0.light.shadows = 100 }),
            ("sharpness 50", 3, recipe { $0.detail.sharpness = 50 }),
            ("noise reduction 50", 3, recipe { $0.detail.noiseReduction = 50 }),
            ("both 50", 3, recipe {
                $0.detail.sharpness = 50
                $0.detail.noiseReduction = 50
            }),
        ]
    }

    /// Two ways to look: both files asked for 512 px at once ("direct"), and both rendered at fit size (2560 px) and made
    /// smaller in the same way ("fit"). `direct` holds other limits for the first way, by name.
    private func assertLooksAlike(
        _ original: EditRenderSource, _ copy: EditRenderSource, _ title: String, direct other: [String: Double] = [:],
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let asShot = try XCTUnwrap(original.asShotTemperature)
        for (name, limit, recipe) in edits(asShot: asShot) {
            let direct = try XCTUnwrap(ColorDifference.mean(
                original.image(recipe: recipe, maxPixel: 512), copy.image(recipe: recipe, maxPixel: 512)),
                "\(title), \(name): other sizes", file: file, line: line)
            let fit = try XCTUnwrap(ColorDifference.mean(
                ColorDifference.reduced(original.image(recipe: recipe, maxPixel: 2560), long: 512),
                ColorDifference.reduced(copy.image(recipe: recipe, maxPixel: 2560), long: 512)),
                "\(title), \(name): other sizes", file: file, line: line)
            print(String(format: "EditingCopy %@, %@: direct %.2f, fit %.2f, limit %.1f", title, name, direct, fit, limit))
            XCTAssertLessThanOrEqual(fit, limit, "\(title), \(name), fit", file: file, line: line)
            XCTAssertLessThanOrEqual(direct, other[name] ?? limit, "\(title), \(name), direct", file: file, line: line)
        }
    }

    func testRAWCopyLooksLikeTheOriginal() throws {
        let (original, copy) = try rw2()
        // The limit for "no edit" is 1.5. Direct, this photo gives 1.76: it is grass from edge to edge, and the decoder's
        // own small picture has another grain in it than any reduction of a larger one. The exact scene light, never
        // stored in a file, already gives 1.65. At fit size the copy keeps the limit (0.8).
        try assertLooksAlike(original, copy, "RW2", direct: ["no edit": 2])
    }

    func testRAWCopyFollowsStrongWhiteBalance() throws {
        // Where the decoder's gains rise steeply (warm light with a green tint), and at the ends of the sliders.
        let (original, copy) = try rw2()
        for (temperature, tint) in [(2350.0, 25.0), (2000, 0), (50000, 0), (9000, -60), (4600, 100)] {
            let edit = recipe {
                $0.color.temperature = temperature
                $0.color.tint = tint
            }
            let difference = try XCTUnwrap(ColorDifference.mean(
                original.image(recipe: edit, maxPixel: 512), copy.image(recipe: edit, maxPixel: 512)))
            XCTAssertLessThanOrEqual(difference, 4, "\(temperature) K, tint \(tint)")
        }
    }

    func testDNGCopyWithBlownHighlightsLooksLikeTheOriginal() throws {
        let (original, copy, _) = try made(from: dng())
        XCTAssertTrue(original.isRAW)
        XCTAssertTrue(copy.isRAW)
        try assertLooksAlike(original, copy, "DNG")
    }

    func testTurnedCameraLooksLikeTheOriginal() throws {
        let (original, copy, _) = try made(from: dng(width: 1800, height: 1200, orientation: 6))
        XCTAssertEqual(original.size, CGSize(width: 1200, height: 1800))
        XCTAssertEqual(copy.size, original.size)
        // Every pixel is in the copy: nothing is left for the original to add.
        XCTAssertNil(copy.pixelLimit)
        try assertLooksAlike(original, copy, "turned DNG")
    }

    func testJPEGAndHEICCopiesLookLikeTheOriginal() throws {
        let jpeg = try write(picture(width: 3600, height: 2400), .jpeg, "photo.jpg")
        let (original, copy, _) = try made(from: jpeg)
        XCTAssertFalse(copy.isRAW)
        XCTAssertEqual(copy.asShotTemperature, original.asShotTemperature)
        XCTAssertEqual(copy.asShotTint, original.asShotTint)
        try assertLooksAlike(original, copy, "JPEG")

        let heic = try write(picture(width: 3000, height: 2000, space: CGColorSpace.displayP3), .heic, "photo.heic", orientation: 8)
        let (turned, turnedCopy, _) = try made(from: heic)
        XCTAssertEqual(turned.size, CGSize(width: 2000, height: 3000))
        XCTAssertEqual(turnedCopy.size, turned.size)
        try assertLooksAlike(turned, turnedCopy, "HEIC")
    }

    func testCopyKeepsColoursOutsideSRGB() throws {
        let heic = try write(picture(width: 1200, height: 800, space: CGColorSpace.displayP3), .heic, "wide.heic")
        let (original, copy, _) = try made(from: heic)
        // The red field: more than sRGB can hold, so its sRGB numbers are above 1 and below 0.
        func red(_ source: EditRenderSource) -> [Float] {
            var pixel = [Float](repeating: 0, count: 4)
            context.render(
                source.image(recipe: EditRecipe(), maxPixel: nil), toBitmap: &pixel, rowBytes: 16,
                bounds: CGRect(x: 100, y: 100, width: 1, height: 1), format: .RGBAf,
                colorSpace: CGColorSpace(name: CGColorSpace.extendedSRGB))
            return pixel
        }
        XCTAssertGreaterThan(red(original)[0], 1.05)
        for channel in 0..<3 { XCTAssertEqual(red(copy)[channel], red(original)[channel], accuracy: 0.03) }
    }

    func testCropStraightenAndPerspectiveLineUp() throws {
        let (original, copy) = try rw2()
        assertLinesUp(original, copy)
        // The same photo as a JPEG: a copy of a finished picture goes another way, and grass is texture everywhere.
        let grass = original.image(recipe: EditRecipe(), maxPixel: 4200)
        let picture = try XCTUnwrap(context.createCGImage(grass, from: grass.extent))
        let (jpeg, jpegCopy, _) = try made(from: write(picture, .jpeg, "grass.jpg"))
        assertLinesUp(jpeg, jpegCopy)
    }

    private func assertLinesUp(_ original: EditRenderSource, _ copy: EditRenderSource, line: UInt = #line) {
        let recipes = [
            recipe {
                $0.crop.angle = 4
                $0.crop.rect = CropRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6)
            },
            recipe {
                $0.crop.vertical = 25
                $0.crop.horizontal = -15
                $0.crop.angle = -2
                $0.crop.rect = CropRect(x: 0.2, y: 0.25, width: 0.55, height: 0.5)
            },
            recipe {
                $0.crop.quarterTurns = 1
                $0.crop.flipped = true
                $0.crop.rect = CropRect(x: 0.5, y: 0.1, width: 0.3, height: 0.3)
            },
        ]
        for recipe in recipes {
            // The original at the same scale: all that the copy has.
            let ours = ColorDifference.pixels(copy.image(recipe: recipe, maxPixel: 2560))
            let theirs = ColorDifference.pixels(original.image(recipe: recipe, maxPixel: max(ours.width, ours.height)))
            XCTAssertEqual(ours.width, theirs.width, line: line)
            XCTAssertEqual(ours.height, theirs.height, line: line)
            for (x, y) in [(0.04, 0.04), (0.96, 0.04), (0.5, 0.5), (0.04, 0.96), (0.96, 0.96)] {
                let shift = shift(ours, theirs, x: x, y: y)
                XCTAssertLessThanOrEqual(abs(shift.x), 1, "\(recipe.crop)", line: line)
                XCTAssertLessThanOrEqual(abs(shift.y), 1, "\(recipe.crop)", line: line)
            }
        }
    }

    /// How far a part of 96 px in `b` has to move to fit `a` best, in whole pixels up to 3.
    private func shift(_ a: ColorDifference.Pixels, _ b: ColorDifference.Pixels, x: Double, y: Double) -> (x: Int, y: Int) {
        let side = 96, margin = 4
        let left = margin + Int(x * Double(a.width - side - 2 * margin))
        let top = margin + Int(y * Double(a.height - side - 2 * margin))
        var best = (x: 9, y: 9), least = Float.infinity
        for dy in -3...3 {
            for dx in -3...3 {
                var sum: Float = 0
                for row in stride(from: 0, to: side, by: 2) {
                    for column in stride(from: 0, to: side, by: 2) {
                        let p = a.values[((top + row) * a.width + left + column) * 4 + 1]
                        let q = b.values[((top + row + dy) * b.width + left + column + dx) * 4 + 1]
                        sum += (p - q) * (p - q)
                    }
                }
                if sum < least { (least, best) = (sum, (dx, dy)) }
            }
        }
        return best
    }

    // MARK: What it says about itself

    func testCopyHasThePropertiesOfItsOriginal() throws {
        let (original, copy) = try rw2()
        XCTAssertFalse(original.isEditingCopy)
        XCTAssertNil(original.pixelLimit)
        XCTAssertFalse(original.needsOriginal(for: recipe { $0.optics.lensCorrection = false }))

        XCTAssertTrue(copy.isEditingCopy)
        XCTAssertEqual(copy.pixelLimit, 2560)
        XCTAssertEqual(copy.isRAW, original.isRAW)
        XCTAssertEqual(copy.size, original.size)
        XCTAssertEqual(copy.asShotTemperature, original.asShotTemperature)
        XCTAssertEqual(copy.asShotTint, original.asShotTint)
    }

    func testLensSwitchIsHonestOnACopy() throws {
        let (original, copy) = try rw2()
        XCTAssertTrue(original.supportsLensCorrection)
        // The profile is in the picture, so the switch is not offered, does nothing, and asks for the original.
        XCTAssertFalse(copy.supportsLensCorrection)
        let off = recipe { $0.optics.lensCorrection = false }
        XCTAssertEqual(
            ColorDifference.pixels(copy.image(recipe: off, maxPixel: 300)).values,
            ColorDifference.pixels(copy.image(recipe: EditRecipe(), maxPixel: 300)).values)
        XCTAssertTrue(copy.needsOriginal(for: off))
        XCTAssertFalse(copy.needsOriginal(for: EditRecipe()))
        XCTAssertFalse(copy.needsOriginal(for: off.applying(sectionsVisible: [])))
        // Without a profile there is nothing to miss.
        XCTAssertFalse(try made(from: dng(width: 600, height: 400)).copy.needsOriginal(for: off))
    }

    func testThumbnailsOfASmallCropAreNotLikeTheOriginal() throws {
        let copy = try Self.fixtureCopy.get()
        // The copy has 2560 of the 6000 pixels, so half of the photo has 1280. The largest thumbnail has 2560.
        let small: [ThumbTier] = [.small, .medium, .large]
        for (side, tiers, isLike) in [(0.98, ThumbTier.allCases, true), (0.5, ThumbTier.allCases, false), (0.5, small, true)] {
            let edit = recipe { $0.crop.rect = CropRect(x: 0.01, y: 0.01, width: side, height: side) }
            let made = try XCTUnwrap(Thumbnailer.thumbnails(editingCopy: copy, tiers: tiers, recipe: edit))
            XCTAssertEqual(made.isLikeOriginal, isLike, "\(side)")
        }
    }

    func testImageNeverGoesPastThePixelsOfTheCopy() throws {
        let (_, copy) = try rw2()
        let crop = recipe { $0.crop.rect = CropRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5) }
        for (recipe, maxPixel, width) in [(EditRecipe(), nil, 2560.0), (EditRecipe(), 6000, 2560), (EditRecipe(), 800, 800),
                                          (crop, nil, 1280), (crop, 2560, 1280), (crop, 640, 640)] as [(EditRecipe, Int?, Double)] {
            XCTAssertEqual(copy.image(recipe: recipe, maxPixel: maxPixel).extent.width, width, accuracy: 1)
            XCTAssertEqual(copy.outputSize(recipe: recipe, maxPixel: maxPixel).width, width, accuracy: 1)
        }
        XCTAssertEqual(copy.scale(forMaxPixel: nil), 2560.0 / 6000, accuracy: 1e-9)

        // A photo that is smaller than a copy may be keeps its size.
        let small = try made(from: write(picture(width: 640, height: 480), .jpeg, "small.jpg")).copy
        XCTAssertNil(small.pixelLimit)
        XCTAssertEqual(small.image(recipe: EditRecipe(), maxPixel: nil).extent, CGRect(x: 0, y: 0, width: 640, height: 480))
    }

    // MARK: The file

    func testFileIsASmallOpaqueTenBitHEIC() throws {
        _ = try Fixtures.require(Fixtures.rw2)
        let url = try Self.fixtureCopy.get()
        let size = try XCTUnwrap(url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        print("EditingCopy RW2: \(size) bytes")
        XCTAssertLessThanOrEqual(size, 2_500_000)

        // Another program can open it, and there is no second picture for the transparency.
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.heic.identifier)
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(properties[kCGImagePropertyDepth] as? Int, 10)
        XCTAssertNotEqual(properties[kCGImagePropertyHasAlpha] as? Bool, true)
        XCTAssertNil(try Data(contentsOf: url).range(of: Data("auxC".utf8)))
    }

    func testVeryNoisyPictureStillFits() throws {
        let width = 2560, height = 1920
        var random = SystemRandomNumberGenerator()
        let bytes = (0..<(width * height / 2)).flatMap { _ in withUnsafeBytes(of: random.next()) { Array($0) } }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(bytes) as CFData))
        let noise = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
        let file = try made(from: write(noise, .jpeg, "noise.jpg")).file
        XCTAssertLessThanOrEqual(try XCTUnwrap(file.resourceValues(forKeys: [.fileSizeKey]).fileSize), 2_500_000)
    }

    func testCopySaysNothingAboutPlaceAndCamera() throws {
        let original = try makeTemporaryDirectory(self).appendingPathComponent("photo.jpg")
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithURL(original as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try picture(width: 640, height: 480), [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 59.437, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 24.7536, kCGImagePropertyGPSLongitudeRef: "E",
            ],
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "Maker Name", kCGImagePropertyTIFFModel: "Camera Name",
                kCGImagePropertyTIFFArtist: "Some Person",
            ],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifBodySerialNumber: "SERIAL-4711", kCGImagePropertyExifLensModel: "Lens Name",
                kCGImagePropertyExifDateTimeOriginal: "2026:12:24 18:00:00",
            ],
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        XCTAssertNotNil(try Data(contentsOf: original).range(of: Data("SERIAL-4711".utf8)))
        let jpegCopy = try made(from: original).file

        _ = try Fixtures.require(Fixtures.rw2)
        for file in [jpegCopy, try Self.fixtureCopy.get()] {
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(file as CFURL, nil))
            let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
            XCTAssertNil(properties[kCGImagePropertyMakerAppleDictionary])
            // What is left tells how to draw the picture: its size, and that it is upright.
            let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
            XCTAssertEqual(Set(exif.keys).subtracting([
                kCGImagePropertyExifPixelXDimension, kCGImagePropertyExifPixelYDimension, kCGImagePropertyExifColorSpace,
            ]), [])
            let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
            XCTAssertEqual(Set(tiff.keys).subtracting([
                kCGImagePropertyTIFFOrientation, kCGImagePropertyTIFFTileWidth, kCGImagePropertyTIFFTileLength,
                kCGImagePropertyTIFFXResolution, kCGImagePropertyTIFFYResolution, kCGImagePropertyTIFFResolutionUnit,
            ]), [])
            XCTAssertEqual(properties[kCGImagePropertyOrientation] as? Int ?? 1, 1)
            let data = try Data(contentsOf: file)
            for word in ["SERIAL-4711", "Maker Name", "Camera Name", "Lens Name", "Some Person", "2026:12:24", "Panasonic", "DC-S5"] {
                XCTAssertNil(data.range(of: Data(word.utf8)), word)
            }
        }
    }

    func testReaderTakesNoHugeFile() throws {
        let (_, _, file) = try made(from: write(picture(width: 640, height: 480), .jpeg, "photo.jpg"))
        let info = try EditingCopyFile(url: file).info
        // The seal is right in both files; only the size tells the second one.
        let seal = try EditingCopyFile.data(heic: Data(), info: info).count
        for (size, isTaken) in [(EditingCopyFile.byteLimit, true), (EditingCopyFile.byteLimit + 1, false)] {
            try EditingCopyFile.data(heic: Data(count: size - seal), info: info).write(to: file)
            XCTAssertEqual((try? EditingCopyFile(url: file)) != nil, isTaken, "\(size) bytes")
        }
        XCTAssertFalse(EditingCopy.check(file, contentHash: info.contentHash))

        // 50 MB of zeros need 50 KB when they are packed.
        let packed = try (Data(count: 50_000_000) as NSData).compressed(using: .zlib) as Data
        XCTAssertLessThan(packed.count, 100_000)
        XCTAssertNil(EditingCopyFile.unpacked(packed))
        XCTAssertNil(EditingCopyFile.unpacked(Data()))
        XCTAssertNil(EditingCopyFile.unpacked(Data("no deflate".utf8)))
        let good = try (Data(count: EditingCopyFile.infoLimit) as NSData).compressed(using: .zlib) as Data
        XCTAssertEqual(EditingCopyFile.unpacked(good)?.count, EditingCopyFile.infoLimit)
    }

    func testCheckNoticesEveryDamage() throws {
        let (_, _, file) = try made(from: write(picture(width: 640, height: 480), .jpeg, "photo.jpg"))
        let good = try Data(contentsOf: file), hash = try EditingCopyFile(url: file).info.contentHash
        XCTAssertFalse(EditingCopy.check(file, contentHash: "other"))

        func assertDamaged(_ data: Data, _ what: String) throws {
            try data.write(to: file)
            XCTAssertFalse(EditingCopy.check(file, contentHash: hash), what)
            XCTAssertThrowsError(try EditRenderSource(editingCopy: file), what) {
                XCTAssertEqual($0 as? EditingCopyError, .damaged(path: file.path), what)
            }
        }
        for count in [0, 3, 40, good.count / 2, good.count - 1] { try assertDamaged(good.prefix(count), "cut to \(count)") }
        try assertDamaged(good + Data([0]), "one byte more")
        for place in [0, 100, good.count / 2, good.count - 200, good.count - 20, good.count - 1] {
            var changed = good
            changed[place] ^= 0x10
            try assertDamaged(changed, "byte \(place) changed")
        }
        try FileManager.default.removeItem(at: file)
        XCTAssertFalse(EditingCopy.check(file, contentHash: hash), "missing")
        let plain = try write(picture(width: 640, height: 480), .heic, "plain.heic")
        XCTAssertFalse(EditingCopy.check(plain, contentHash: hash), "a HEIC that is no copy")

        try good.write(to: file)
        XCTAssertTrue(EditingCopy.check(file, contentHash: hash))
    }

    func testCopyFromANewerAppIsNotRead() throws {
        let (_, _, file) = try made(from: write(picture(width: 640, height: 480), .jpeg, "photo.jpg"))
        let data = try Data(contentsOf: file)
        var info = try EditingCopyFile(url: file).info
        XCTAssertEqual(info.version, EditingCopy.version)
        info.version = EditingCopy.version + 1
        let size = Int(data.suffix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        try EditingCopyFile.data(heic: data.prefix(data.count - size), info: info).write(to: file)
        XCTAssertFalse(EditingCopy.check(file, contentHash: info.contentHash))
        XCTAssertThrowsError(try EditRenderSource(editingCopy: file)) {
            XCTAssertEqual($0 as? EditingCopyError, .newerVersion(EditingCopy.version + 1))
        }
    }

    // MARK: Writing

    func testWriteReplacesAnOlderFileAndLeavesNothingElse() throws {
        let folder = try makeTemporaryDirectory(self).appendingPathComponent("new", isDirectory: true)
        let file = folder.appendingPathComponent("1.edit")
        for width in [640, 600] {
            let original = try write(picture(width: width, height: 480), .jpeg, "photo.jpg")
            let hash = try contentHash(of: original)
            try EditingCopy.write(from: original, contentHash: hash, to: file)
            XCTAssertTrue(EditingCopy.check(file, contentHash: hash))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["1.edit"])
    }

    func testPhotoThatCannotHaveACopyThrows() throws {
        let folder = try makeTemporaryDirectory(self)
        let file = folder.appendingPathComponent("1.edit")
        try Data("older".utf8).write(to: file)
        let text = try makeTemporaryDirectory(self).appendingPathComponent("photo.jpg")
        try Data("not an image".utf8).write(to: text)
        let clear = try write(picture(width: 640, height: 480, alpha: true), .png, "clear.png")
        for original in [text, clear, text.appendingPathExtension("gone")] {
            let hash = (try? contentHash(of: original)) ?? "gone"
            XCTAssertThrowsError(try EditingCopy.write(from: original, contentHash: hash, to: file)) {
                XCTAssertFalse($0 is OriginalDamagedError, "the file is what the catalog knows")
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["1.edit"])
        XCTAssertEqual(try Data(contentsOf: file), Data("older".utf8))
    }

    // MARK: Damaged originals

    func testDamagedOriginalNeverGetsACopy() throws {
        let rw2 = try Fixtures.require(Fixtures.rw2)
        let jpeg = try write(picture(width: 1800, height: 1200), .jpeg, "photo.jpg")
        let heic = try write(picture(width: 1800, height: 1200), .heic, "photo.heic")
        let folder = try makeTemporaryDirectory(self), file = folder.appendingPathComponent("1.edit")
        for original in [rw2, jpeg, heic] {
            let good = try Data(contentsOf: original), hash = try contentHash(of: original)
            let place = good.count * 5 / 8
            var changed = good, hollow = good
            changed[place] ^= 0x10
            hollow.replaceSubrange((good.count / 2)..<(good.count * 3 / 4), with: Data(count: good.count * 3 / 4 - good.count / 2))
            let damaged = try makeTemporaryDirectory(self).appendingPathComponent(original.lastPathComponent)
            for (name, bytes) in [
                ("cut to 60 %", good.prefix(good.count * 6 / 10)), ("cut to 95 %", good.prefix(good.count * 95 / 100)),
                ("one byte changed", changed), ("a part of zeros", hollow), ("empty", Data()),
            ] {
                try bytes.write(to: damaged)
                // What makes the hash necessary: the system opens these files, and nothing complains.
                if name == "one byte changed" { XCTAssertNoThrow(try EditRenderSource(url: damaged)) }
                XCTAssertThrowsError(
                    try EditingCopy.write(from: damaged, contentHash: hash, to: file), "\(original.lastPathComponent), \(name)"
                ) {
                    XCTAssertEqual($0 as? OriginalDamagedError, OriginalDamagedError(path: damaged.path), name)
                }
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [], name)
            }
        }
    }

    func testWrongHashMakesNoCopyAndKeepsTheOlderFile() throws {
        let original = try write(picture(width: 640, height: 480), .jpeg, "photo.jpg")
        let other = try write(picture(width: 600, height: 480), .jpeg, "other.jpg")
        let folder = try makeTemporaryDirectory(self), file = folder.appendingPathComponent("1.edit")
        try Data("older".utf8).write(to: file)
        for hash in [try contentHash(of: other), "", "abc"] {
            XCTAssertThrowsError(try EditingCopy.write(from: original, contentHash: hash, to: file)) {
                XCTAssertEqual($0 as? OriginalDamagedError, OriginalDamagedError(path: original.path))
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["1.edit"])
        XCTAssertEqual(try Data(contentsOf: file), Data("older".utf8))
    }

    /// The hash is worth nothing when the decoder reads the file again: the disk can fail in between.
    func testCopyComesFromTheBytesThatWereHashed() throws {
        let raw = try dng(width: 1800, height: 1200)
        let jpeg = try write(picture(width: 1800, height: 1200), .jpeg, "photo.jpg")
        for original in [raw, jpeg] {
            let hash = try contentHash(of: original), file = original.appendingPathExtension("copy")
            let bytes = try Original.bytes(of: original, contentHash: hash)
            try FileManager.default.removeItem(at: original)
            try EditingCopy.write(bytes, of: original, contentHash: hash, to: file) { $0 }
            XCTAssertTrue(EditingCopy.check(file, contentHash: hash))
            try assertLooksAlike(
                EditRenderSource(data: bytes, url: original), EditRenderSource(editingCopy: file), original.lastPathComponent)
        }
    }

    /// A RAW photo from memory has every pixel that it has from its file.
    func testPhotoFromMemoryRendersLikeItsFile() throws {
        let edit = recipe {
            $0.light.exposure = 0.7
            $0.color.temperature = 4300
            $0.detail.sharpness = 40
        }
        for original in [try Fixtures.require(Fixtures.rw2), try dng(width: 1800, height: 1200, orientation: 6)] {
            let file = try EditRenderSource(url: original)
            let memory = try EditRenderSource(data: Data(contentsOf: original), url: original)
            XCTAssertEqual(memory.supportsLensCorrection, file.supportsLensCorrection)
            XCTAssertEqual(memory.asShotTemperature, file.asShotTemperature)
            XCTAssertEqual(memory.asShotTint, file.asShotTint)
            for recipe in [EditRecipe(), edit] {
                XCTAssertEqual(
                    ColorDifference.pixels(memory.image(recipe: recipe, maxPixel: 1500)).values,
                    ColorDifference.pixels(file.image(recipe: recipe, maxPixel: 1500)).values, original.lastPathComponent)
            }
        }
    }

    // MARK: Originals that have to stay

    /// Changes the numbers that go into the file, of a RAW photo the codes of the light, in a part of the picture.
    private func changing(_ part: CGRect, _ change: @escaping (CIImage) -> CIImage) -> (CIImage) -> CIImage {
        { picture in
            let size = picture.extent.size
            let place = CGRect(
                x: part.minX * size.width, y: part.minY * size.height, width: part.width * size.width,
                height: part.height * size.height).integral
            let numbers = picture.matchedFromWorkingSpace(to: SceneSpace.stored)!
            return change(numbers).cropped(to: place).composited(over: numbers)
                .matchedToWorkingSpace(from: SceneSpace.stored)!
        }
    }

    private func plus(_ amount: CGFloat) -> (CIImage) -> CIImage {
        { image in
            let filter = CIFilter.colorMatrix()
            filter.inputImage = image
            filter.biasVector = CIVector(x: amount, y: amount, z: amount, w: 0)
            return filter.outputImage!
        }
    }

    private func between(_ least: Double, _ most: Double) -> (CIImage) -> CIImage {
        { image in
            let filter = CIFilter.colorClamp()
            filter.inputImage = image
            filter.minComponents = CIVector(x: least, y: least, z: least, w: 0)
            filter.maxComponents = CIVector(x: most, y: most, z: most, w: 1)
            return filter.outputImage!
        }
    }

    /// `write` itself has to find a copy that does not look like its original, whatever went wrong.
    func testWriteRefusesACopyThatLooksDifferent() throws {
        let raw = try dng(width: 1800, height: 1200)
        let jpeg = try write(picture(width: 1800, height: 1200), .jpeg, "photo.jpg")
        // A sixth of this one is black.
        let day = CIImage(cgImage: try picture(width: 1800, height: 1200))
        let dark = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 1000, width: 1800, height: 200))
        let night = try write(
            XCTUnwrap(context.createCGImage(dark.composited(over: day), from: day.extent)), .jpeg, "night.jpg")
        let coding = SceneCoding()
        // A place of 5 % of the photo: a face, in the middle of the picture.
        let face = CGRect(x: 0.4, y: 0.4, width: 0.25, height: 0.2)
        let everything = CGRect(x: 0, y: 0, width: 1, height: 1)
        let spoiled: [(name: String, original: URL, change: (CIImage) -> CIImage)] = [
            ("a lighter face, JPEG", jpeg, changing(face, plus(0.12))),
            ("a lighter face, RAW", raw, changing(face, plus(0.06))),
            ("a black corner", jpeg, changing(CGRect(x: 0, y: 0.8, width: 0.2, height: 0.2), between(0, 0))),
            ("everything a little lighter", jpeg, changing(everything, plus(0.02))),
            // These two show only when an edit brings the light back.
            ("no light above white", raw, changing(everything, between(0, coding.code(1)))),
            ("a black that is not black", night, changing(everything, between(0.07, 1))),
        ]
        let folder = try makeTemporaryDirectory(self), file = folder.appendingPathComponent("1.edit")
        for (name, original, change) in spoiled {
            let hash = try contentHash(of: original)
            XCTAssertThrowsError(try EditingCopy.write(from: original, contentHash: hash, to: file, changing: change), name) {
                guard case EditingCopyError.notFaithful(let difference) = $0 else { return XCTFail("\(name): \($0)") }
                print("EditingCopy refused, \(name): \(difference)")
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [], name)
        }
        // The way there changes nothing by itself.
        for original in [raw, jpeg] {
            let hash = try contentHash(of: original)
            try EditingCopy.write(from: original, contentHash: hash, to: file, changing: changing(everything) { $0 })
            XCTAssertTrue(EditingCopy.check(file, contentHash: hash))
        }
    }

    /// Grey from dark to white, and a stripe two stops brighter than white.
    private func brightLight() throws -> CIImage {
        let width = 900, height = 600
        var light = [Float](repeating: 1, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let value = Float(x > width * 9 / 10 ? 4 : exp2(Double(x) / Double(width) * 5.5 - 5))
                for channel in 0..<3 { light[(y * width + x) * 4 + channel] = value }
            }
        }
        let image = CIImage(
            bitmapData: light.withUnsafeBytes { Data($0) }, bytesPerRow: width * 16,
            size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: SceneSpace.working)
        return image.settingAlphaOne(in: image.extent)
    }

    func testHDRPictureHasToStay() throws {
        let folder = try makeTemporaryDirectory(self), file = folder.appendingPathComponent("1.edit")
        let bright = try brightLight(), sources = try makeTemporaryDirectory(self)
        let hlg = sources.appendingPathComponent("hlg.heic"), pq = sources.appendingPathComponent("pq.heic")
        let float = sources.appendingPathComponent("float.tif")
        try context.writeHEIF10Representation(of: bright, to: hlg, colorSpace: CGColorSpace(name: CGColorSpace.itur_2100_HLG)!)
        try context.writeHEIF10Representation(of: bright, to: pq, colorSpace: CGColorSpace(name: CGColorSpace.itur_2100_PQ)!)
        try context.writeTIFFRepresentation(of: bright, to: float, format: .RGBAf, colorSpace: SceneSpace.working)
        for original in [hlg, pq, float] {
            let hash = try contentHash(of: original)
            XCTAssertThrowsError(try EditingCopy.write(from: original, contentHash: hash, to: file), original.lastPathComponent) {
                XCTAssertEqual($0 as? EditingCopyError, .cannotMake("The picture has light above white."))
            }
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testPhotoWithAGainMapHasACopyOfWhatTheAppShows() throws {
        // An iPhone photo: a normal picture, and a map that makes it brighter on an HDR screen. The app shows the normal
        // picture, from the original too.
        let bright = try brightLight()
        let normal = between(0, 1)(bright)
        let original = try makeTemporaryDirectory(self).appendingPathComponent("phone.heic")
        try context.writeHEIFRepresentation(
            of: normal.settingAlphaOne(in: normal.extent), to: original, format: .RGBA8,
            colorSpace: CGColorSpace(name: CGColorSpace.displayP3)!, options: [.hdrImage: bright])
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(original as CFURL, nil))
        XCTAssertNotNil(CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, kCGImageAuxiliaryDataTypeISOGainMap))
        let (opened, copy, _) = try made(from: original)
        XCTAssertEqual(opened.image(recipe: EditRecipe(), maxPixel: nil).contentHeadroom, 1)
        try assertLooksAlike(opened, copy, "gain map")
    }

    func testRAWWithTonesThatDifferFromPlaceToPlaceHasToStay() throws {
        let original = try makeTemporaryDirectory(self).appendingPathComponent("phone.dng")
        // A face twice as bright as its surroundings.
        try SyntheticDNG.scene(width: 900, height: 600) { u, v in abs(u - 0.5) < 0.15 && abs(v - 0.6) < 0.2 ? 2 : 1 }
            .write(to: original)
        let raw = try XCTUnwrap(CIRAWFilter(imageURL: original))
        XCTAssertTrue(raw.isLocalToneMapSupported, "macOS reads the map")
        let file = try makeTemporaryDirectory(self).appendingPathComponent("1.edit")
        let hash = try contentHash(of: original)
        XCTAssertThrowsError(try EditingCopy.write(from: original, contentHash: hash, to: file)) {
            XCTAssertEqual($0 as? EditingCopyError, .cannotMake("The tones differ from place to place."))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testCancelledWriteLeavesNothing() async throws {
        let original = try dng(width: 1800, height: 1200), hash = try contentHash(of: original)
        let folder = try makeTemporaryDirectory(self)
        let file = folder.appendingPathComponent("1.edit")
        // Cancelled at different moments, from before the start to the comparison near the end.
        for delay in [0, 20, 60, 120, 200] {
            let task = Task.detached { try EditingCopy.write(from: original, contentHash: hash, to: file) }
            try await Task.sleep(for: .milliseconds(delay))
            task.cancel()
            do {
                try await task.value
                XCTAssertTrue(EditingCopy.check(file, contentHash: hash), "finished before the cancel")
                try FileManager.default.removeItem(at: file)
            } catch {
                XCTAssertTrue(error is CancellationError, "\(error)")
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [], "after \(delay) ms")
        }
    }

    // MARK: Parts

    func testSceneCodingKeepsTheLight() throws {
        let coding = SceneCoding()
        XCTAssertEqual(coding.code(-0.002), 0, accuracy: 1e-9)
        XCTAssertEqual(coding.code(16), 1, accuracy: 1e-9)
        let lights = (0..<256).map { Float(exp2(Double($0) / 255 * 15 - 11)) }
        let values = lights.flatMap { [$0, $0, $0, 1] as [Float] }
        let image = CIImage(
            bitmapData: values.withUnsafeBytes { Data($0) }, bytesPerRow: 256 * 16, size: CGSize(width: 256, height: 1),
            format: .RGBAf, colorSpace: nil)
        var back = [Float](repeating: 0, count: 256 * 4)
        context.render(
            coding.decode(coding.encode(image)), toBitmap: &back, rowBytes: 256 * 16,
            bounds: CGRect(x: 0, y: 0, width: 256, height: 1), format: .RGBAf, colorSpace: SceneSpace.working)
        // One part in a hundred is a seventieth of a stop.
        for (index, light) in lights.enumerated() { XCTAssertEqual(back[index * 4], light, accuracy: light * 0.01) }
    }

    func testRecordedWhiteBalanceIsNoStep() throws {
        _ = try Fixtures.require(Fixtures.rw2)
        let info = try EditingCopyFile(url: Self.fixtureCopy.get()).info
        let recorded = (temperature: info.asShotTemperature, tint: info.asShotTint)
        let step = try XCTUnwrap(info.look).whiteBalance.matrix(
            temperature: recorded.temperature, tint: recorded.tint, from: recorded)
        for row in 0..<3 { for column in 0..<3 { XCTAssertEqual(step[column][row], row == column ? 1 : 0, accuracy: 1e-6) } }
    }

    func testColourDifferenceMatchesThePublishedPairs() {
        // Sharma, Wu, Dalal (2005), table 1.
        let pairs: [(SIMD3<Double>, SIMD3<Double>, Double)] = [
            (SIMD3(50, 2.6772, -79.7751), SIMD3(50, 0, -82.7485), 2.0425),
            (SIMD3(50, 2.5, 0), SIMD3(73, 25, -18), 27.1492),
            (SIMD3(60.2574, -34.0099, 36.2677), SIMD3(60.4626, -34.1751, 39.4387), 1.2644),
            (SIMD3(2.0776, 0.0795, -1.1350), SIMD3(0.9033, -0.0636, -0.5514), 0.9082),
        ]
        for (a, b, want) in pairs { XCTAssertEqual(ColorDifference.deltaE2000(a, b), want, accuracy: 0.0001) }
    }

    func testCopyTimings() throws {
        // Not a pass/fail gate: prints the times the report quotes (2560 px, Metal context).
        let (original, _) = try rw2()
        let url = try Self.fixtureCopy.get()
        let context = CIContext(mtlDevice: try XCTUnwrap(MTLCreateSystemDefaultDevice()))
        func draw(_ image: CIImage) {
            _ = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
        draw(EditRenderer.warmUpImage())
        let clock = ContinuousClock()
        var opens: [Duration] = [], frames: [Duration] = []
        for _ in 0..<5 {
            opens.append(try clock.measure { draw(try EditRenderSource(editingCopy: url).image(recipe: EditRecipe(), maxPixel: 2560)) })
        }
        let copy = try EditRenderSource(editingCopy: url)
        for step in 0..<16 {
            let edit = recipe {
                $0.light.exposure = Double(step) * 0.1
                $0.light.shadows = Double(step) * 5
                $0.color.temperature = 4000 + Double(step) * 100
            }
            frames.append(clock.measure { draw(copy.image(recipe: edit, maxPixel: 2560)) })
        }
        let first = clock.measure { draw(original.image(recipe: EditRecipe(), maxPixel: 2560)) }
        print("EditingCopy timings: open and render \(opens), live median \(frames.sorted()[8]), original first render \(first)")
    }
}
