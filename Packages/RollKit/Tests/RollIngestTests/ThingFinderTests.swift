import CoreGraphics
import ImageIO
import RollCore
@testable import RollIngest
import XCTest

final class ThingFinderTests: XCTestCase {
    private func photo(_ name: String, maxPixel: Int = 2048) throws -> CGImage {
        let url = try Fixtures.require(Fixtures.directory.appendingPathComponent(name))
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary))
    }

    /// The grey numbers of a mask, 0 to 1, at a place from the top left.
    private func value(_ mask: MaskPicture, _ x: Double, _ y: Double) throws -> Double {
        let image = try XCTUnwrap(mask.image())
        let data = try XCTUnwrap(image.dataProvider?.data as Data?)
        let column = Int(x * Double(image.width)), row = Int(y * Double(image.height))
        return Double(data[row * image.bytesPerRow + column * image.bitsPerPixel / 8]) / 255
    }

    func testAPersonStandsOut() async throws {
        let finder = StandOutFinder()
        let picture = try photo("face-armstrong.jpg", maxPixel: 3000)
        var start = ContinuousClock.now
        let found = try await finder.open(picture)
        let open = ContinuousClock.now - start
        XCTAssertTrue(found)
        XCTAssertFalse(finder.findsAnything)

        start = .now
        let first = try await finder.thing(at: CGPoint(x: 0.62, y: 0.55))
        let once = ContinuousClock.now - start
        let person = try XCTUnwrap(first)
        start = .now
        let again = try await finder.thing(at: CGPoint(x: 0.7, y: 0.6))
        print("ThingFinder: open \(open), first thing \(once), again \(ContinuousClock.now - start), \(person.png.count) bytes")
        XCTAssertEqual(again, person, "The same person at another place")

        let image = try XCTUnwrap(person.image())
        XCTAssertEqual(max(image.width, image.height), MaskPicture.longEdge)
        XCTAssertEqual(Double(image.width) / Double(image.height), Double(picture.width) / Double(picture.height), accuracy: 0.002)
        XCTAssertGreaterThan(try value(person, 0.62, 0.55), 0.95)
        XCTAssertLessThan(try value(person, 0.02, 0.02), 0.05)
        // The empty background is nothing.
        let corner = try await finder.thing(at: CGPoint(x: 0.02, y: 0.02))
        XCTAssertNil(corner)
        let outside = try await finder.thing(at: CGPoint(x: 1.4, y: -0.2))
        XCTAssertNil(outside)
    }

    func testNothingStandsOutInAPlainPicture() async throws {
        let finder = StandOutFinder()
        let nothingYet = try await finder.thing(at: CGPoint(x: 0.5, y: 0.5))
        XCTAssertNil(nothingYet)
        let plain = try TestPictures.cgImage(width: 900, height: 600) { _, y in SIMD3(0.4, 0.5, 0.6 + Float(y) / 3000) }
        let found = try await finder.open(plain)
        XCTAssertFalse(found)
        let thing = try await finder.thing(at: CGPoint(x: 0.5, y: 0.5))
        XCTAssertNil(thing)
        // The next photo does not find the things of the last one.
        _ = try await finder.open(try photo("face-armstrong.jpg", maxPixel: 1000))
        _ = try await finder.open(plain)
        let left = try await finder.thing(at: CGPoint(x: 0.62, y: 0.55))
        XCTAssertNil(left)
    }
}
