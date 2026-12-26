import SwiftUI
import XCTest

@testable import Roll

final class LogoRingTests: XCTestCase {
    /// The closed ring is the drawing of the app icon: the same points are inside.
    func testTheClosedRingIsTheLogo() throws {
        let logo = try Self.logo()
        let ring = OpenBooks().path(in: CGRect(x: 10, y: 10, width: 80, height: 80))
        var inside = 0, different = 0
        for x in stride(from: 10.25, through: 90, by: 0.5) {
            for y in stride(from: 10.25, through: 90, by: 0.5) {
                let point = CGPoint(x: x, y: y)
                let isLogo = logo.contains(point, eoFill: true)
                inside += isLogo ? 1 : 0
                different += isLogo == ring.contains(point) ? 0 : 1
            }
        }
        XCTAssertGreaterThan(inside, 5_000)
        XCTAssertLessThanOrEqual(different, 12, "only points on an edge differ")
    }

    func testAfterOneBookTheRingLooksTheSame() {
        let frame = CGRect(x: 0, y: 0, width: 280, height: 280)
        let still = OpenBooks().path(in: frame), turned = OpenBooks(turn: OpenBooks.oneBook).path(in: frame)
        let half = OpenBooks(turn: OpenBooks.oneBook / 2).path(in: frame)
        var moved = 0
        for x in stride(from: 1.5, to: 280, by: 5) {
            for y in stride(from: 1.5, to: 280, by: 5) {
                let point = CGPoint(x: x, y: y)
                XCTAssertEqual(still.contains(point), turned.contains(point), "\(point)")
                moved += still.contains(point) == half.contains(point) ? 0 : 1
            }
        }
        XCTAssertGreaterThan(moved, 100)
    }

    func testAnOpenRingIsBiggerAndStaysInTheMiddle() {
        let frame = CGRect(x: 40, y: 20, width: 280, height: 280)
        let closed = OpenBooks().path(in: frame).boundingRect
        let open = OpenBooks(distance: OpenBooks.opened).path(in: frame).boundingRect
        XCTAssertEqual(open.height - closed.height, 2 * OpenBooks.opened * 280 / 80, accuracy: 0.01)
        XCTAssertEqual(open.midX, frame.midX, accuracy: 0.1)
        XCTAssertEqual(open.midY, frame.midY, accuracy: 0.1)
    }

    /// The path of the icon's drawing: only `M`, `L` and `Z`.
    private static func logo() throws -> Path {
        let file = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../App/AppIcon.icon/Assets/books.svg").standardizedFileURL
        let svg = try String(contentsOf: file, encoding: .utf8)
        let data = try XCTUnwrap(svg.firstMatch(of: /\sd="([^"]+)"/)?.output.1)
        var path = Path()
        for part in data.matches(of: /([MLZ])([^MLZ]*)/) {
            let numbers = part.output.2.split(separator: " ").compactMap { Double($0) }
            switch part.output.1 {
            case "M": path.move(to: CGPoint(x: numbers[0], y: numbers[1]))
            case "L": path.addLine(to: CGPoint(x: numbers[0], y: numbers[1]))
            default: path.closeSubpath()
            }
        }
        return path
    }
}
