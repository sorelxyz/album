import CoreImage
import Foundation
@testable import RollCore
@testable import RollIngest
import XCTest

/// "Up and down" and "Left and right" in `EditRenderer`, on synthetic images.
final class PerspectiveRendererTests: XCTestCase {
    private let context = CIContext()
    private let size = CGSize(width: 900, height: 600)

    /// A grey picture with one white 12 × 12 square around `point` (from the top left).
    private func source(marker point: CGPoint) -> EditRenderSource {
        let grey = CIImage(color: CIColor(red: 0.25, green: 0.25, blue: 0.25)).cropped(to: CGRect(origin: .zero, size: size))
        let white = CIImage(color: .white).cropped(to: CGRect(x: point.x - 6, y: size.height - point.y - 6, width: 12, height: 12))
        return EditRenderSource(image: white.composited(over: grey))
    }

    private func pixels(_ image: CIImage) -> (width: Int, height: Int, data: [UInt8]) {
        let extent = image.extent.integral
        let width = Int(extent.width), height = Int(extent.height)
        var buffer = [UInt8](repeating: 0, count: width * height * 4)
        context.render(
            image, toBitmap: &buffer, rowBytes: width * 4, bounds: extent, format: .RGBA8,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        return (width, height, buffer)
    }

    /// The middle of the white square in the render, from the top left.
    private func marker(_ p: (width: Int, height: Int, data: [UInt8])) -> CGPoint? {
        var x = 0.0, y = 0.0, sum = 0.0
        for row in 0..<p.height {
            for column in 0..<p.width where p.data[(row * p.width + column) * 4] > 190 {
                x += Double(column) + 0.5
                y += Double(row) + 0.5
                sum += 1
            }
        }
        return sum > 0 ? CGPoint(x: x / sum, y: y / sum) : nil
    }

    /// The renderer and the crop frame on the screen use the same geometry.
    func testThePictureIsWhereTheGeometrySays() throws {
        let points = [CGPoint(x: 450, y: 300), CGPoint(x: 250, y: 200), CGPoint(x: 640, y: 390)]
        for tilt in [CropTilt(vertical: 60), CropTilt(vertical: -80), CropTilt(horizontal: 70), CropTilt(angle: 7, vertical: 40, horizontal: -50)] {
            for point in points {
                let source = source(marker: point)
                for turns in 0..<4 {
                    var recipe = EditRecipe()
                    recipe.crop.quarterTurns = turns
                    recipe.crop.tilt(to: tilt, base: .full, sourceSize: size)
                    var turned = point, frame = size
                    for _ in 0..<turns {
                        turned = CGPoint(x: frame.height - turned.y, y: turned.x)
                        frame = CGSize(width: frame.height, height: frame.width)
                    }
                    let expected = recipe.crop.geometry(sourceSize: size).framePoint(ofPhoto: turned)
                    let whole = try XCTUnwrap(marker(pixels(source.image(recipe: recipe, maxPixel: nil, wholeFrame: true))))
                    XCTAssertEqual(whole.x, expected.x, accuracy: 0.7, "\(tilt) turns \(turns) at \(point)")
                    XCTAssertEqual(whole.y, expected.y, accuracy: 0.7, "\(tilt) turns \(turns) at \(point)")

                    // The cropped render is the same picture without its borders.
                    let rect = recipe.crop.pixelRect(sourceSize: size)
                    let cropped = try XCTUnwrap(marker(pixels(source.image(recipe: recipe, maxPixel: nil))))
                    XCTAssertEqual(cropped.x, expected.x - rect.minX, accuracy: 1.2, "\(tilt) turns \(turns) at \(point)")
                    XCTAssertEqual(cropped.y, expected.y - rect.minY, accuracy: 1.2, "\(tilt) turns \(turns) at \(point)")
                }
            }
        }
    }

    func testThereAreNeverEmptyCorners() {
        let source = source(marker: CGPoint(x: 450, y: 300))
        for angle in [0.0, 9, -45] {
            for vertical in [-100.0, 0, 100] {
                for horizontal in [-100.0, 0, 55] {
                    var recipe = EditRecipe()
                    recipe.crop.tilt(to: CropTilt(angle: angle, vertical: vertical, horizontal: horizontal), base: .full, sourceSize: size)
                    for wholeFrame in angle == 0 ? [false, true] : [false] {
                        let p = pixels(source.image(recipe: recipe, maxPixel: 300, wholeFrame: wholeFrame))
                        XCTAssertEqual(p.width, 300)
                        XCTAssertEqual(Double(p.height), 200, accuracy: 1)
                        let clear = stride(from: 3, to: p.data.count, by: 4).filter { p.data[$0] != 255 }.count
                        XCTAssertEqual(clear, 0, "\(angle) \(vertical) \(horizontal) whole \(wholeFrame)")
                    }
                }
            }
        }
    }

    func testAnUprightWallStaysUprightAfterTheSolver() throws {
        // A square in each corner of a wall that leans in at the top; after the solver the left ones are above each other.
        let left = [CGPoint(x: 230, y: 120), CGPoint(x: 190, y: 480)], right = [CGPoint(x: 670, y: 120), CGPoint(x: 710, y: 480)]
        let lines = [left, right].map { StraightLine(start: $0[0], end: $0[1], axis: .vertical) }
        let tilt = try XCTUnwrap(PerspectiveSolver.tilt(lines: lines, frame: size))
        XCTAssertLessThan(tilt.vertical, 0, "a house from the street needs a wider top")
        var recipe = EditRecipe()
        recipe.crop.tilt(to: tilt, base: .full, sourceSize: size)
        for side in [left, right] {
            let places = try side.map { try XCTUnwrap(marker(pixels(source(marker: $0).image(recipe: recipe, maxPixel: nil)))) }
            XCTAssertEqual(places[0].x, places[1].x, accuracy: 1.5)
        }
    }

    func testThumbnailsShowThePerspective() async throws {
        let directory = try makeTemporaryDirectory(self)
        let url = directory.appendingPathComponent("photo.png")
        let image = source(marker: CGPoint(x: 250, y: 150)).image(recipe: EditRecipe(), maxPixel: nil)
        try context.writePNGRepresentation(of: image, to: url, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        var recipe = EditRecipe()
        recipe.crop.vertical = 100
        let thumbs = try await Thumbnailer.thumbnails(for: url, kind: .photo, tiers: [.preview], recipe: recipe)
        let thumb = try XCTUnwrap(CIImage(data: try XCTUnwrap(thumbs[.preview])))
        let place = try XCTUnwrap(marker(pixels(thumb)))
        let expected = recipe.crop.geometry(sourceSize: size).framePoint(ofPhoto: CGPoint(x: 250, y: 150))
        let scale = thumb.extent.width / size.width
        XCTAssertEqual(place.x, expected.x * scale, accuracy: 2)
        XCTAssertEqual(place.y, expected.y * scale, accuracy: 2)
    }
}
