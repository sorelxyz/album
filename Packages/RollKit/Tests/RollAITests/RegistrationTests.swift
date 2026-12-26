import CoreGraphics
import XCTest

@testable import RollAI

final class RegistrationTests: XCTestCase {
    private func measure(
        _ photo: CGImage, answer: CGImage, expected: [Placement]? = nil
    ) throws -> Registration {
        let luma = Plane.luma((0..<3).map(try Raster(photo, space: .srgb).plane))
        let start = Placement(
            scaleX: Double(answer.width) / Double(photo.width), offsetX: 0,
            scaleY: Double(answer.height) / Double(photo.height), offsetY: 0)
        return Registration.measure(
            photo: luma, weight: Plane(width: photo.width, height: photo.height, value: 1),
            answer: try Raster(answer, space: .srgb), expected: expected ?? [start])
    }

    /// Draws the photo at a known place in a larger or smaller answer.
    private func answer(_ photo: CGImage, _ placement: Placement, _ width: Int, _ height: Int) -> CGImage {
        draw(width, height) { context in
            context.interpolationQuality = .high
            context.setFillColor(colour(0.5, 0.5, 0.5))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            place(photo, in: CGRect(
                x: placement.offsetX, y: placement.offsetY, width: Double(photo.width) * placement.scaleX,
                height: Double(photo.height) * placement.scaleY), context)
        }
    }

    func testFindsShiftAndScale() throws {
        let photo = scenery(1200, 800)
        for truth in [
            Placement(scaleX: 1.05, offsetX: 4, scaleY: 1.05, offsetY: -6),
            Placement(scaleX: 1.07, offsetX: -20, scaleY: 1.06, offsetY: -9),
            Placement(scaleX: 1.02, offsetX: 25, scaleY: 1.02, offsetY: 20),
        ] {
            let found = try measure(photo, answer: answer(photo, truth, 1264, 848))
            XCTAssertTrue(found.isTrusted)
            // At both ends of the photo, in pixels of the answer.
            for place in [0.0, 1200] {
                XCTAssertEqual(
                    place * found.placement.scaleX + found.placement.offsetX, place * truth.scaleX + truth.offsetX, accuracy: 0.35)
            }
            for place in [0.0, 800] {
                XCTAssertEqual(
                    place * found.placement.scaleY + found.placement.offsetY, place * truth.scaleY + truth.offsetY, accuracy: 0.35)
            }
        }
    }

    /// Another picture, or one without any lines, tells nothing: the expected place stays.
    func testIgnoresAPictureThatDoesNotFit() throws {
        let photo = scenery(1200, 800)
        let plain = draw(1264, 848) { $0.setFillColor(colour(0.4, 0.5, 0.6)); $0.fill(CGRect(x: 0, y: 0, width: 1264, height: 848)) }
        var dice = Dice(99)
        let other = draw(1264, 848) { context in
            for _ in 0..<4000 {
                context.setFillColor(colour(.random(in: 0...1, using: &dice), .random(in: 0...1, using: &dice), 0.5))
                context.fill(CGRect(
                    x: .random(in: 0...1264, using: &dice), y: .random(in: 0...848, using: &dice), width: 30, height: 20))
            }
        }
        for picture in [plain, other] {
            let found = try measure(photo, answer: picture)
            XCTAssertFalse(found.isTrusted)
            XCTAssertEqual(found.placement.offsetX, 0)
            XCTAssertEqual(found.placement.scaleX, 1264.0 / 1200, accuracy: 1e-9)
        }
    }

    /// A horizon tells up from down, but not left from right.
    func testADirectionWithoutLinesStaysAsExpected() throws {
        func horizon(_ y: Double) -> CGImage {
            draw(900, 600) { context in
                context.setFillColor(colour(0.7, 0.8, 0.9))
                context.fill(CGRect(x: 0, y: 0, width: 900, height: 600))
                context.setFillColor(colour(0.1, 0.2, 0.4))
                context.fill(CGRect(x: 0, y: y, width: 900, height: 600))
            }
        }
        let found = try measure(horizon(300), answer: horizon(306))
        XCTAssertTrue(found.isTrusted)
        XCTAssertEqual(300 * found.placement.scaleY + found.placement.offsetY, 306, accuracy: 0.5)
        XCTAssertEqual(found.placement.offsetX, 0)
        XCTAssertEqual(found.placement.scaleX, 1)
    }
}
