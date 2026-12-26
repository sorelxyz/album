import CoreImage
import Foundation
import ImageIO
@testable import RollCore
@testable import RollIngest
import UniformTypeIdentifiers
import XCTest

/// "Save as JPG": the picture, its size, what the file says about the place, and its name.
final class PhotoExporterTests: XCTestCase {
    private let size = CGSize(width: 1200, height: 800)

    /// A JPEG whose left half is red, with a place, serial numbers and an owner. `orientation` as in the file.
    private func photo(orientation: Int = 1, in directory: URL) throws -> URL {
        let context = CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.displayP3)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(gray: 0.5, alpha: 1))
        context.fill(CGRect(origin: .zero, size: size))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: size.width / 2, height: size.height))
        let url = directory.appendingPathComponent("IMG_0001.JPG")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), [
            kCGImagePropertyOrientation: orientation,
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "Panasonic", kCGImagePropertyTIFFModel: "DC-S5M2X",
                kCGImagePropertyTIFFCopyright: "All mine", kCGImagePropertyTIFFOrientation: orientation,
            ] as [CFString: Any],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifDateTimeOriginal: "2025:06:14 18:30:05",
                kCGImagePropertyExifExposureTime: 0.004, kCGImagePropertyExifFNumber: 2.8,
                kCGImagePropertyExifISOSpeedRatings: [400], kCGImagePropertyExifFocalLength: 35,
                kCGImagePropertyExifLensModel: "LUMIX S 20-60", kCGImagePropertyExifBodySerialNumber: "BODY-12345",
                kCGImagePropertyExifLensSerialNumber: "LENS-67890", kCGImagePropertyExifCameraOwnerName: "Owner-Name",
                kCGImagePropertyExifUserComment: "Comment-About-Home",
            ] as [CFString: Any],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 37.3349, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 122.009, kCGImagePropertyGPSLongitudeRef: "W",
            ] as [CFString: Any],
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCity: "City-Of-Home"] as [CFString: Any],
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func properties(_ data: Data) throws -> [String: Any] {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.jpeg.identifier)
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
    }

    private func pixelSize(_ data: Data) throws -> CGSize {
        let props = try properties(data)
        return CGSize(
            width: try XCTUnwrap(props[kCGImagePropertyPixelWidth as String] as? Int),
            height: try XCTUnwrap(props[kCGImagePropertyPixelHeight as String] as? Int))
    }

    private func colour(_ data: Data, x: Double, y: Double) throws -> [UInt8] {
        let image = try XCTUnwrap(CIImage(data: data))
        var pixel = [UInt8](repeating: 0, count: 4)
        CIContext().render(
            image, toBitmap: &pixel, rowBytes: 4,
            bounds: CGRect(x: (image.extent.width * x).rounded(.down), y: (image.extent.height * (1 - y)).rounded(.down), width: 1, height: 1),
            format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        return pixel
    }

    // MARK: Picture

    func testSizesGoByTheLongEdgeAndNeverAboveThePhoto() async throws {
        let source = try PhotoExporter(url: photo(in: makeTemporaryDirectory(self)))
        for (edge, expected) in [
            (nil, size), (600, CGSize(width: 600, height: 400)), (301, CGSize(width: 301, height: 201)), (9000, size),
        ] as [(Int?, CGSize)] {
            let data = try await source.jpeg(recipe: EditRecipe(), longEdge: edge, keepsLocation: false)
            XCTAssertEqual(try pixelSize(data), expected)
            let told = PhotoExporter.pixelSize(sourceSize: source.sourceSize, recipe: EditRecipe(), longEdge: edge)
            XCTAssertEqual(told, expected, "the panel shows the size the file has")
        }
    }

    func testTheFileHasTheEditsTheCropAndTheTilt() async throws {
        let source = try PhotoExporter(url: photo(in: makeTemporaryDirectory(self)))
        var recipe = EditRecipe()
        recipe.crop.setShape(.ratio(width: 1, height: 1), sourceSize: size)
        recipe.crop.flip()
        recipe.crop.tilt(to: CropTilt(angle: 3, vertical: 30), base: recipe.crop.rect, sourceSize: size)
        recipe.light.exposure = -5
        let data = try await source.jpeg(recipe: recipe, longEdge: 400, keepsLocation: false)
        XCTAssertEqual(try pixelSize(data), CGSize(width: 400, height: 400))
        XCTAssertGreaterThan(try colour(data, x: 0.9, y: 0.5)[0], try colour(data, x: 0.1, y: 0.5)[0], "mirrored: red is at the right")
        XCTAssertLessThan(try colour(data, x: 0.1, y: 0.5)[0], 60, "darker")
        let told = PhotoExporter.pixelSize(sourceSize: source.sourceSize, recipe: recipe, longEdge: nil)
        XCTAssertEqual(told, recipe.outputSize(sourceSize: size))
    }

    func testTheFileIsSRGBAndUpright() async throws {
        // The camera was turned: the file says "turn me", the export is turned already.
        let source = try PhotoExporter(url: photo(orientation: 6, in: makeTemporaryDirectory(self)))
        let data = try await source.jpeg(recipe: EditRecipe(), longEdge: nil, keepsLocation: true)
        XCTAssertEqual(try pixelSize(data), CGSize(width: 800, height: 1200))
        let props = try properties(data)
        XCTAssertEqual(props[kCGImagePropertyOrientation as String] as? Int ?? 1, 1)
        let tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
        XCTAssertEqual(tiff?[kCGImagePropertyTIFFOrientation as String] as? Int ?? 1, 1)
        XCTAssertTrue((props[kCGImagePropertyProfileName as String] as? String ?? "").contains("sRGB"))
        let red = try colour(data, x: 0.5, y: 0.1)
        XCTAssertGreaterThan(red[0], 240)
        XCTAssertLessThan(red[1], 20)
    }

    // MARK: What the file tells

    func testWithoutTheLocationThereIsNoPlaceAndNoSerialNumber() async throws {
        let source = try PhotoExporter(url: photo(in: makeTemporaryDirectory(self)))
        let data = try await source.jpeg(recipe: EditRecipe(), longEdge: 600, keepsLocation: false)
        let props = try properties(data)
        XCTAssertNil(props[kCGImagePropertyGPSDictionary as String])
        for secret in ["BODY-12345", "LENS-67890", "Owner-Name", "Comment-About-Home", "City-Of-Home", "GPSL"] {
            XCTAssertNil(data.range(of: Data(secret.utf8)), secret)
        }
        // The date, the camera and the exposure stay.
        let exif = try XCTUnwrap(props[kCGImagePropertyExifDictionary as String] as? [String: Any])
        XCTAssertEqual(exif[kCGImagePropertyExifDateTimeOriginal as String] as? String, "2025:06:14 18:30:05")
        XCTAssertEqual(exif[kCGImagePropertyExifLensModel as String] as? String, "LUMIX S 20-60")
        XCTAssertEqual(exif[kCGImagePropertyExifFNumber as String] as? Double, 2.8)
        let tiff = try XCTUnwrap(props[kCGImagePropertyTIFFDictionary as String] as? [String: Any])
        XCTAssertEqual(tiff[kCGImagePropertyTIFFModel as String] as? String, "DC-S5M2X")
        XCTAssertEqual(tiff[kCGImagePropertyTIFFCopyright as String] as? String, "All mine")
    }

    func testWithTheLocationThePlaceStays() async throws {
        let source = try PhotoExporter(url: photo(in: makeTemporaryDirectory(self)))
        let props = try properties(try await source.jpeg(recipe: EditRecipe(), longEdge: 600, keepsLocation: true))
        let gps = try XCTUnwrap(props[kCGImagePropertyGPSDictionary as String] as? [String: Any])
        XCTAssertEqual(try XCTUnwrap(gps[kCGImagePropertyGPSLatitude as String] as? Double), 37.3349, accuracy: 0.001)
        XCTAssertEqual(gps[kCGImagePropertyGPSLongitudeRef as String] as? String, "W")
        let exif = try XCTUnwrap(props[kCGImagePropertyExifDictionary as String] as? [String: Any])
        XCTAssertEqual(exif[kCGImagePropertyExifBodySerialNumber as String] as? String, "BODY-12345")
        XCTAssertEqual(exif[kCGImagePropertyExifPixelXDimension as String] as? Int, 600, "the size of this file, not of the original")
    }

    /// The DC-S5M2X RW2 fixture (skipped when it is absent).
    func testARAWPhoto() async throws {
        let url = try Fixtures.require(Fixtures.rw2)
        let source = try PhotoExporter(url: url)
        let data = try await source.jpeg(recipe: EditRecipe(), longEdge: 1080, keepsLocation: false)
        let pixels = try pixelSize(data)
        XCTAssertEqual(max(pixels.width, pixels.height), 1080)
        let props = try properties(data)
        let exif = try XCTUnwrap(props[kCGImagePropertyExifDictionary as String] as? [String: Any])
        XCTAssertNotNil(exif[kCGImagePropertyExifDateTimeOriginal as String])
        let header = try XCTUnwrap(ImageHeader(url: url))
        XCTAssertEqual((props[kCGImagePropertyTIFFDictionary as String] as? [String: Any])?[kCGImagePropertyTIFFModel as String] as? String, header.model)
        if let serial = header.serial { XCTAssertNil(data.range(of: Data(serial.utf8))) }
        XCTAssertNil(props.keys.first { $0.contains("Maker") }, "the camera's own notes stay out")
    }

    func testAFileThatIsNoPhoto() throws {
        let url = try makeTemporaryDirectory(self).appendingPathComponent("notes.jpg")
        try Data("not a photo".utf8).write(to: url)
        XCTAssertThrowsError(try PhotoExporter(url: url))
    }

    // MARK: Names

    func testAFileIsNeverOverwritten() throws {
        let folder = try makeTemporaryDirectory(self)
        try Data("mine".utf8).write(to: folder.appendingPathComponent("P1055415.jpg"))
        let first = try PhotoExporter.write(Data("one".utf8), originalName: "P1055415.RW2", in: folder)
        let second = try PhotoExporter.write(Data("two".utf8), originalName: "P1055415.RW2", in: folder)
        XCTAssertEqual([first, second].map(\.lastPathComponent), ["P1055415 2.jpg", "P1055415 3.jpg"])
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("P1055415.jpg")), Data("mine".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("two".utf8))
        XCTAssertEqual(try PhotoExporter.write(Data("x".utf8), originalName: "a.b.HEIC", in: folder).lastPathComponent, "a.b.jpg")
    }

    func testANameNeverLeavesTheFolder() throws {
        let folder = try makeTemporaryDirectory(self)
        for (name, expected) in [
            ("../../evil.jpg", "..-evil.jpg"), (".hidden.jpg", "hidden.jpg"), ("", "Photo.jpg"), (".", "Photo 2.jpg"),
            (String(repeating: "é", count: 300) + ".jpg", nil),
        ] as [(String, String?)] {
            let url = try PhotoExporter.write(Data("x".utf8), originalName: name, in: folder)
            XCTAssertEqual(url.deletingLastPathComponent().standardizedFileURL, folder.standardizedFileURL, name)
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
            XCTAssertFalse(url.lastPathComponent.hasPrefix("."), "a file that Finder does not show")
            if let expected, !name.contains("..") { XCTAssertEqual(url.lastPathComponent, expected) }
        }
    }

    func testAFolderThatIsGone() throws {
        let folder = try makeTemporaryDirectory(self).appendingPathComponent("gone")
        XCTAssertThrowsError(try PhotoExporter.write(Data("x".utf8), originalName: "a.jpg", in: folder))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "a folder is not made silently")
    }
}
