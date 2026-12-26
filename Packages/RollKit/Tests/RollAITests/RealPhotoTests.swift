import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import XCTest

@testable import RollAI

/// The same promises on a real photo: dry grass with a metal grate in it, the hardest kind of picture for a comparison.
final class RealPhotoTests: XCTestCase {
    /// The grate, as shares of the photo.
    private static let grate = CGRect(x: 0.66, y: 0.722, width: 0.137, height: 0.056)

    private static func grate(in photo: CGImage) -> CGRect {
        let w = Double(photo.width), h = Double(photo.height)
        return CGRect(x: grate.minX * w, y: grate.minY * h, width: grate.width * w, height: grate.height * h)
    }

    /// The photo with dry grass from another place over the grate.
    private func withoutGrate(_ photo: CGImage) -> CGImage {
        let grate = Self.grate(in: photo).insetBy(dx: -Double(photo.width) / 200, dy: -Double(photo.width) / 200)
        return draw(photo.width, photo.height, space: photo.colorSpace!) { context in
            place(photo, in: CGRect(x: 0, y: 0, width: photo.width, height: photo.height), context)
            context.addEllipse(in: grate)
            context.clip()
            place(
                photo, in: CGRect(
                    x: 0.243 * Double(photo.width), y: -0.065 * Double(photo.height), width: Double(photo.width),
                    height: Double(photo.height)), context)
        }
    }

    func testRemovedGrateWithoutPaint() async throws {
        let photo = try Fixtures.photo(scale: 0.5), clean = withoutGrate(photo)
        let result = Bytes(try await edit(photo, ideal: clean, faults: Faults(size: CGSize(width: 2528, height: 1696))))
        let near = Self.grate(in: photo).insetBy(dx: -110, dy: -110)
        let rest = result.difference(to: Bytes(photo), where: { x, y in !near.contains(CGPoint(x: x, y: y)) })
        XCTAssertEqual(rest.most, 0, "the grass that nobody asked about is the camera's")
        // Where the grate was there is grass, as the model drew it.
        let inside = Self.grate(in: photo)
        let there = result.difference(to: Bytes(clean), where: { x, y in inside.contains(CGPoint(x: x, y: y)) })
        XCTAssertLessThan(there.mean, 16)
        XCTAssertGreaterThan(
            result.difference(to: Bytes(photo), where: { x, y in inside.contains(CGPoint(x: x, y: y)) }).mean, 30)
    }

    func testALocalChangeWithPaint() async throws {
        let photo = try Fixtures.photo(scale: 0.5, space: .srgb), clean = withoutGrate(photo)
        let part = Self.grate(in: photo).insetBy(dx: -20, dy: -20)
        let mask = draw(photo.width / 4, photo.height / 4) { context in
            context.setFillColor(colour(0, 0, 0))
            context.fill(CGRect(x: 0, y: 0, width: photo.width, height: photo.height))
            context.setFillColor(colour(1, 1, 1))
            context.fillEllipse(in: part.applying(CGAffineTransform(scaleX: 0.25, y: 0.25)))
        }
        let result = Bytes(try await edit(photo, mask: mask, ideal: clean))
        let soft = Merge.softEdge(for: part, step: 1) + 5
        let rest = result.difference(to: Bytes(photo), where: { x, y in
            !part.insetBy(dx: -soft, dy: -soft).contains(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5))
        })
        XCTAssertEqual(rest.most, 0)
        let inside = Self.grate(in: photo).insetBy(dx: 60, dy: 20)
        XCTAssertLessThan(result.difference(to: Bytes(clean), where: { x, y in inside.contains(CGPoint(x: x, y: y)) }).mean, 13)
    }

    /// Evening over 24 megapixels, from an answer that has fewer pixels: the result is as sharp as the photo. The time is
    /// printed for the report.
    func testEveningAtFullSize() async throws {
        let photo = try Fixtures.photo(scale: 1)
        XCTAssertGreaterThan(photo.width * photo.height, 23_000_000)
        let darker = CIFilter.exposureAdjust()
        darker.inputImage = CIImage(cgImage: photo)
        darker.ev = -1.3
        let ideal = try XCTUnwrap(CIContext().createCGImage(
            try XCTUnwrap(darker.outputImage), from: CGRect(x: 0, y: 0, width: photo.width, height: photo.height), format: .RGBA8,
            colorSpace: .p3))
        let plan = CropPlan(width: photo.width, height: photo.height, painted: nil)
        let maker = ScriptedModel.knowing(ideal, plan: plan, faults: Faults(contrast: 1, brightness: 0, blue: 0))
        let answer = try await maker.edit(
            prompt: "", images: [], aspectRatio: plan.ratio.name, resolution: plan.resolution)

        let clock = ContinuousClock(), start = clock.now
        let result = try await AIEditor(model: ScriptedModel { _ in answer }).run(AIEditRequest(image: photo, instruction: "Evening"))
        print("RollAI: \(photo.width) × \(photo.height) in \(clock.now - start) without the model")

        XCTAssertEqual(result.width, photo.width)
        XCTAssertEqual(result.height, photo.height)
        let view = CGRect(x: 1500, y: 1400, width: 900, height: 600)
        let lines = try detail(result, against: ideal, in: view)
        XCTAssertGreaterThan(lines.match, 0.97)
        XCTAssertEqual(lines.strength, 1, accuracy: 0.08)
        // The answer alone is much softer.
        let alone = try Raster(try ScriptedModel.picture(answer), space: .srgb).scaled(
            CGRect(x: 0, y: 0, width: 5056, height: 3376).intersection(CGRect(
                x: 0, y: 0, width: try ScriptedModel.picture(answer).width, height: try ScriptedModel.picture(answer).height)),
            width: photo.width, height: photo.height).image(space: .p3)
        XCTAssertLessThan(try detail(alone, against: ideal, in: view).match, 0.95)
    }
}
