import XCTest
@testable import Roll

final class JustifiedRowsTests: XCTestCase {
    /// A mix of landscape, portrait, square, panorama and video aspect ratios.
    private let aspects: [Double] = [
        1.5, 0.667, 1.5, 1.0, 1.778, 1.5, 0.75, 1.5, 1.5, 3.2,
        0.667, 1.778, 1.5, 1.5, 1.25, 0.8, 1.5, 1.778, 1.5, 0.667,
        1.5, 1.5, 1.0, 1.5, 2.4, 1.5, 0.667,
    ]

    func testRowsFillWidth() {
        for width in [480.0, 1000.0, 1337.0] {
            for target in [80.0, 190.0, 320.0] {
                let layout = JustifiedRows(aspects: aspects, width: width, targetHeight: target, gap: 5)
                XCTAssertGreaterThan(layout.rows.count, 1, "width \(width), target \(target)")
                XCTAssertEqual(layout.rows.flatMap(\.frames).count, aspects.count)
                for row in layout.rows.dropLast() {
                    let filled = row.frames.reduce(0) { $0 + $1.width } + 5 * Double(row.frames.count - 1)
                    XCTAssertEqual(filled, width, accuracy: 0.5, "width \(width), target \(target)")
                    XCTAssertEqual(row.frames.first?.minX ?? -1, 0, accuracy: 0.5)
                    XCTAssertEqual(row.frames.last?.maxX ?? -1, width, accuracy: 0.5)
                }
            }
        }
    }

    func testItemsKeepTheirOrderAndAspect() {
        let layout = JustifiedRows(aspects: aspects, width: 1000, targetHeight: 190, gap: 5)
        XCTAssertEqual(layout.rows.map(\.range.lowerBound).first, 0)
        for (row, next) in zip(layout.rows, layout.rows.dropFirst()) {
            XCTAssertEqual(row.range.upperBound, next.range.lowerBound)
            XCTAssertEqual(next.y, row.y + row.height + 5, accuracy: 0.001)
        }
        XCTAssertEqual(layout.rows.last?.range.upperBound, aspects.count)
        for row in layout.rows {
            for (offset, frame) in row.frames.enumerated() {
                let aspect = aspects[row.range.lowerBound + offset]
                // Rounding to whole points changes a width by at most one point.
                XCTAssertEqual(frame.width, aspect * row.height, accuracy: 1.01)
            }
        }
    }

    func testLastRowNotStretched() throws {
        // Five 3:2 photos fill one row at 1000 pt; the sixth (square) is alone in the last row.
        let layout = JustifiedRows(aspects: [1.5, 1.5, 1.5, 1.5, 1.5, 1.0], width: 1000, targetHeight: 135, gap: 5)
        XCTAssertEqual(layout.rows.count, 2)
        let last = try XCTUnwrap(layout.rows.last)
        XCTAssertEqual(last.height, 135, accuracy: 0.001)
        XCTAssertEqual(last.frames.count, 1)
        XCTAssertEqual(last.frames[0].width, 135, accuracy: 0.5)
        XCTAssertLessThan(last.frames.last!.maxX, 1000)

        // A single item never stretches to the full width.
        let single = JustifiedRows(aspects: [1.5], width: 1000, targetHeight: 200, gap: 5)
        XCTAssertEqual(single.rows.count, 1)
        XCTAssertEqual(single.rows[0].height, 200, accuracy: 0.001)
        XCTAssertEqual(single.rows[0].frames[0].width, 300, accuracy: 0.5)
        XCTAssertEqual(single.height, 200, accuracy: 0.001)

        let empty = JustifiedRows(aspects: [], width: 1000, targetHeight: 200, gap: 5)
        XCTAssertTrue(empty.rows.isEmpty)
        XCTAssertEqual(empty.height, 0)
    }
}
