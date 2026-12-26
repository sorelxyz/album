import XCTest
@testable import Roll

/// The People page of a large library.
final class FaceRowsTests: XCTestCase {
    private func lines(_ rows: FaceRows) -> [[CGRect]] {
        Dictionary(grouping: rows.tiles, by: \.minY).sorted { $0.key < $1.key }.map(\.value)
    }

    func testTheRowsOfTheDesign() {
        let lines = lines(FaceRows(count: 100, width: 968))
        XCTAssertEqual(lines.prefix(6).map(\.count), [2, 3, 4, 6, 8, 8])
        XCTAssertEqual(lines[0][0].height, 387, accuracy: 3)
        XCTAssertEqual(lines[1][0].height, 281, accuracy: 3)
        XCTAssertEqual(lines[4][0].height, 117, accuracy: 3)
    }

    func testRowsGetLowerAndFacesOfARowAreEqual() {
        for width: CGFloat in [360, 452, 604, 886, 968, 1_400, 2_300] {
            for count in [1, 2, 13, 14, 15, 16, 17, 23, 50, 61, 100, 333] {
                let about = "\(count) people, \(width) pt"
                let rows = FaceRows(count: count, width: width), lines = lines(rows)
                XCTAssertEqual(rows.tiles.count, count, about)
                XCTAssertEqual(rows.scales.count, count, about)
                XCTAssertEqual(rows.size.height, rows.tiles.last!.maxY, about)
                var y: CGFloat = 0
                for (index, line) in lines.enumerated() {
                    XCTAssertEqual(line[0].minY, y, about)
                    y = line[0].maxY + Theme.gap
                    XCTAssertEqual(line[0].minX, 0, about)
                    XCTAssertGreaterThanOrEqual(line[0].height, 100, about)
                    if index > 0 { XCTAssertLessThanOrEqual(line[0].height, lines[index - 1][0].height, about) }
                    for (a, b) in zip(line, line.dropFirst()) {
                        XCTAssertEqual(b.minX - a.maxX, Theme.gap, about)
                        XCTAssertGreaterThanOrEqual(b.width, a.width - 1, "\(about): nobody is smaller at the right side")
                        XCTAssertEqual(b.height, a.height, about)
                    }
                    let shape = line[0].width / line[0].height
                    XCTAssertTrue((0.95...1.4).contains(shape), "\(about): \(line[0])")
                    if index < lines.count - 1 { XCTAssertEqual(line.last!.maxX, width, about) }
                }
            }
        }
    }

    func testManyMorePeopleOnlyMakeThePageLonger() {
        let hundred = FaceRows(count: 100, width: 968), more = FaceRows(count: 400, width: 968)
        XCTAssertEqual(Array(more.tiles.prefix(95)), Array(hundred.tiles.prefix(95)))
        XCTAssertEqual(more.tiles.last!.height, hundred.tiles.last!.height)
        XCTAssertGreaterThan(more.size.height, hundred.size.height * 2)
    }

    func testAFewPeopleStayOnTheWall() {
        let few = PeopleLayout(counts: Array((1...12).reversed()), width: 968)
        XCTAssertFalse(few.isRows)
        XCTAssertEqual(few.tiles, FaceWall(counts: Array((1...12).reversed()), width: 968).tiles)
        let many = PeopleLayout(counts: Array((1...13).reversed()), width: 968)
        XCTAssertTrue(many.isRows)
        XCTAssertEqual(many.tiles.count, 13)
        XCTAssertEqual(many.shares.first, 1)
    }

    func testNobody() {
        XCTAssertEqual(FaceRows(count: 0, width: 900).size, .zero)
        XCTAssertEqual(FaceRows(count: 20, width: 0).tiles, [])
    }
}
