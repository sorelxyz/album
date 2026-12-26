import CoreGraphics
import XCTest

@testable import RollAI

final class PreviewImageModelTests: XCTestCase {
    /// The whole way with the model of the Debug preview: a change that is easy to see in the painted part, and none
    /// elsewhere.
    func testItChangesThePaintedPartOnly() async throws {
        let photo = scenery(1200, 800)
        let part = CGRect(x: 780, y: 200, width: 220, height: 200)
        let mask = draw(300, 200) { context in
            context.setFillColor(colour(0, 0, 0))
            context.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
            context.setFillColor(colour(1, 1, 1))
            context.fill(part.applying(CGAffineTransform(scaleX: 0.25, y: 0.25)))
        }
        let editor = AIEditor(model: PreviewImageModel(delay: .zero))
        let result = Bytes(try await editor.run(AIEditRequest(image: photo, mask: mask, instruction: "x")))
        let soft = Merge.softEdge(for: part, step: 1) + 5
        XCTAssertEqual(result.difference(to: Bytes(photo), where: { x, y in
            !part.insetBy(dx: -soft, dy: -soft).contains(CGPoint(x: x, y: y))
        }).most, 0)
        XCTAssertGreaterThan(result.difference(to: Bytes(photo), where: { x, y in
            part.insetBy(dx: 10, dy: 10).contains(CGPoint(x: x, y: y))
        }).mean, 15)
    }

    func testItChangesEverythingWithoutAMask() async throws {
        let photo = scenery(600, 400, space: .p3)
        let editor = AIEditor(model: PreviewImageModel(delay: .zero))
        let result = try await editor.run(AIEditRequest(image: photo, instruction: "x"))
        XCTAssertEqual(result.width, 600)
        XCTAssertEqual(result.colorSpace?.name, CGColorSpace.displayP3)
        XCTAssertGreaterThan(Bytes(result).difference(to: Bytes(photo)).mean, 15)
    }

    func testItCanBeStopped() async throws {
        let photo = scenery(300, 200)
        let task = Task { try await AIEditor(model: PreviewImageModel(delay: .seconds(30))).run(AIEditRequest(image: photo, instruction: "x")) }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        await assertThrows(.cancelled) { _ = try await task.value }
    }
}
