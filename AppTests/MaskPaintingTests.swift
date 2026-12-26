import CoreGraphics
import XCTest
@testable import Roll

/// The painted part of a picture.
@MainActor
final class MaskPaintingTests: XCTestCase {
    /// 0…255 at a place (0…1, y down) of a grey or alpha-only picture.
    private func value(_ image: CGImage?, _ x: Double, _ y: Double) throws -> Int {
        let image = try XCTUnwrap(image), data = try XCTUnwrap(image.dataProvider?.data)
        let bytes = try XCTUnwrap(CFDataGetBytePtr(data))
        let column = min(image.width - 1, Int(x * Double(image.width))), row = min(image.height - 1, Int(y * Double(image.height)))
        return Int(bytes[row * image.bytesPerRow + column])
    }

    private func line(_ mask: inout MaskPainting, _ from: CGPoint, _ to: CGPoint, brush: Double = 0.1, erases: Bool = false) {
        mask.begin(at: from, brush: brush, erases: erases)
        mask.move(to: to)
        mask.end()
    }

    func testAStrokeIsWhiteWhereTheBrushWent() throws {
        var mask = MaskPainting(aspect: 1.5)
        XCTAssertTrue(mask.isEmpty)
        // Along the top left: y counts down.
        line(&mask, CGPoint(x: 0.2, y: 0.2), CGPoint(x: 0.6, y: 0.2))
        XCTAssertFalse(mask.isEmpty)
        let image = mask.image(longEdge: 600)
        XCTAssertEqual(image?.width, 600)
        XCTAssertEqual(image?.height, 400)
        XCTAssertEqual(try value(image, 0.4, 0.2), 255)
        XCTAssertEqual(try value(image, 0.4, 0.8), 0, "not upside down")
        // The brush is 60 pixels wide: 30 above and below the line, and round at its ends.
        XCTAssertEqual(try value(image, 0.4, 0.2 + 27.0 / 400), 255)
        XCTAssertEqual(try value(image, 0.4, 0.2 + 33.0 / 400), 0)
        XCTAssertEqual(try value(image, 0.6 + 27.0 / 600, 0.2), 255)
        XCTAssertEqual(try value(image, 0.6 + 33.0 / 600, 0.2), 0)
        XCTAssertEqual(try value(image, 0.6 + 27.0 / 600, 0.2 + 27.0 / 400), 0)
    }

    func testAClickIsADot() throws {
        var mask = MaskPainting(aspect: 1)
        mask.begin(at: CGPoint(x: 0.5, y: 0.5), brush: 0.2, erases: false)
        mask.end()
        XCTAssertFalse(mask.isEmpty)
        XCTAssertEqual(try value(mask.image(longEdge: 200), 0.5, 0.5), 255)
        XCTAssertEqual(try value(mask.image(longEdge: 200), 0.58, 0.5), 255)
        XCTAssertEqual(try value(mask.image(longEdge: 200), 0.62, 0.5), 0)
    }

    func testTheSamePartInEverySize() throws {
        var mask = MaskPainting(aspect: 0.6667)
        line(&mask, CGPoint(x: 0.3, y: 0.7), CGPoint(x: 0.7, y: 0.75), brush: 0.15)
        XCTAssertEqual(mask.image(longEdge: 6000)?.width, 4000)
        for edge in [300, 1500, 6000] {
            let image = mask.image(longEdge: edge)
            XCTAssertEqual(try value(image, 0.5, 0.725), 255, "\(edge)")
            XCTAssertEqual(try value(image, 0.5, 0.60), 0, "\(edge)")
        }
    }

    func testTakingAway() throws {
        var mask = MaskPainting(aspect: 1.5)
        line(&mask, CGPoint(x: 0.2, y: 0.5), CGPoint(x: 0.8, y: 0.5))
        line(&mask, CGPoint(x: 0.5, y: 0.2), CGPoint(x: 0.5, y: 0.8), erases: true)
        let image = mask.image(longEdge: 600)
        XCTAssertEqual(try value(image, 0.3, 0.5), 255)
        XCTAssertEqual(try value(image, 0.5, 0.5), 0)
        XCTAssertFalse(mask.isEmpty)
        // All of it.
        line(&mask, CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5), brush: 0.5, erases: true)
        XCTAssertTrue(mask.isEmpty)
        XCTAssertTrue(mask.canUndo)
        mask.undo()
        XCTAssertFalse(mask.isEmpty)
        XCTAssertEqual(try value(mask.image(longEdge: 600), 0.5, 0.5), 0, "the second stroke is still there")
        mask.undo()
        XCTAssertEqual(try value(mask.image(longEdge: 600), 0.5, 0.5), 255)
    }

    func testUndoAndClear() {
        var mask = MaskPainting(aspect: 1.5)
        line(&mask, CGPoint(x: 0.2, y: 0.5), CGPoint(x: 0.4, y: 0.5))
        line(&mask, CGPoint(x: 0.6, y: 0.5), CGPoint(x: 0.8, y: 0.5))
        mask.undo()
        XCTAssertEqual(mask.strokes.count, 1)
        mask.undo()
        XCTAssertTrue(mask.isEmpty)
        XCTAssertFalse(mask.canUndo)
        mask.undo()
        line(&mask, CGPoint(x: 0.2, y: 0.5), CGPoint(x: 0.4, y: 0.5))
        mask.clear()
        XCTAssertTrue(mask.isEmpty)
        XCTAssertFalse(mask.canUndo)
    }

    /// Only taking away, with nothing painted, is nothing.
    func testTakingAwayFromNothing() {
        var mask = MaskPainting(aspect: 1.5)
        line(&mask, CGPoint(x: 0.2, y: 0.5), CGPoint(x: 0.4, y: 0.5), erases: true)
        XCTAssertTrue(mask.isEmpty)
    }

    /// The dark part on the screen is always the rest of the mask, also when only the new part of a stroke is drawn.
    func testTheShadeIsTheOtherSideOfTheMask() throws {
        var mask = MaskPainting(aspect: 1.5)
        let shade = try XCTUnwrap(MaskShade(aspect: 1.5, longEdge: 600))
        func check(_ when: String) throws {
            let dark = shade.image(of: mask), white = mask.image(longEdge: 600)
            for x in stride(from: 0.02, to: 1, by: 0.05) {
                for y in stride(from: 0.02, to: 1, by: 0.05) {
                    let sum = try value(dark, x, y) + value(white, x, y)
                    // At a soft edge two halves of a stroke meet: a little more or less.
                    XCTAssertLessThanOrEqual(abs(sum - 255), 70, "\(when) at \(x), \(y)")
                    if try value(white, x, y) == 255 { XCTAssertLessThanOrEqual(try value(dark, x, y), 2, when) }
                }
            }
        }
        try check("nothing")
        mask.begin(at: CGPoint(x: 0.2, y: 0.3), brush: 0.12, erases: false)
        try check("the start")
        for step in 1...20 {
            mask.move(to: CGPoint(x: 0.2 + 0.03 * Double(step), y: 0.3 + 0.02 * Double(step)))
            if step.isMultiple(of: 5) { try check("step \(step)") }
        }
        mask.end()
        mask.begin(at: CGPoint(x: 0.5, y: 0.1), brush: 0.1, erases: true)
        mask.move(to: CGPoint(x: 0.5, y: 0.9))
        try check("taking away")
        mask.end()
        mask.undo()
        try check("undo")
        mask.clear()
        try check("clear")
    }
}
