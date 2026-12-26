import CoreGraphics
import CoreImage
import Foundation
@testable import RollIngest
import XCTest

/// Whether two photos show the same, and how sharp one is.
final class LikenessTests: XCTestCase {
    private func image(_ name: String, _ size: Int = 512) throws -> CGImage {
        let url = Fixtures.directory.appendingPathComponent(name)
        return try Thumbnailer.photoImage(Fixtures.require(url), maxPixelSize: size)
    }

    /// The same scene a moment later: the camera moved a little.
    private func moved(_ image: CGImage) throws -> CGImage {
        let width = image.width, height = image.height
        return try XCTUnwrap(image.cropping(to: CGRect(
            x: width / 25, y: height / 30, width: width * 23 / 25, height: height * 23 / 25)))
    }

    func testTheSameSceneIsAlikeAndAnotherOneIsNot() throws {
        let photos = try ["face-ochoa.jpg", "face-armstrong.jpg", "P1055415.RW2"].map { try image($0) }
        let prints = try photos.map(PhotoLikeness.print)
        for (index, photo) in photos.enumerated() {
            let later = try PhotoLikeness.print(moved(photo))
            XCTAssertLessThanOrEqual(try PhotoLikeness.distance(prints[index], later), PhotoLikeness.mostDistance)
            for other in prints.indices where other != index {
                XCTAssertGreaterThan(try PhotoLikeness.distance(prints[other], later), PhotoLikeness.mostDistance)
            }
        }
    }

    func testASharpPhotoHasMoreDetail() throws {
        let sharp = try image("face-ochoa.jpg", 1_024)
        let input = CIImage(cgImage: sharp)
        let soft = try [1.5, 4].map { radius in
            try XCTUnwrap(CIContext().createCGImage(
                input.clampedToExtent().applyingGaussianBlur(sigma: radius).cropped(to: input.extent), from: input.extent))
        }
        let measured = PhotoLikeness.sharpness(sharp)
        XCTAssertGreaterThan(measured, 1.5 * PhotoLikeness.sharpness(soft[0]))
        XCTAssertGreaterThan(PhotoLikeness.sharpness(soft[0]), 1.5 * PhotoLikeness.sharpness(soft[1]))
    }

    func testAnEmptyPictureHasNoDetail() throws {
        func plain(_ side: Int) throws -> CGImage {
            let context = try XCTUnwrap(CGContext(
                data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(red: 0.6, green: 0.5, blue: 0.4, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            return try XCTUnwrap(context.makeImage())
        }
        XCTAssertEqual(PhotoLikeness.sharpness(try plain(64)), 0, accuracy: 0.001)
        XCTAssertEqual(PhotoLikeness.sharpness(try plain(2)), 0, "too small for the filter")
    }
}
