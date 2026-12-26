import CoreGraphics
import XCTest

@testable import RollAI

/// Edits with a painted part: the photo outside of it is untouchable.
final class PaintedEditTests: XCTestCase {
    private let width = 1800, height = 1200
    /// The painted part, in photo pixels.
    private let painted = CGRect(x: 700, y: 450, width: 360, height: 260)
    private let disc = CGRect(x: 800, y: 520, width: 150, height: 120)

    /// White ellipse on black, much smaller than the photo.
    private func mask(_ rect: CGRect, scale: Double = 1.0 / 3) -> CGImage {
        draw(Int(Double(width) * scale), Int(Double(height) * scale)) { context in
            context.scaleBy(x: scale, y: scale)
            context.setFillColor(colour(0, 0, 0))
            context.fill(CGRect(x: 0, y: 0, width: 9999, height: 9999))
            context.setFillColor(colour(1, 1, 1))
            context.fillEllipse(in: rect)
        }
    }

    /// The photo with a red disc in the painted part.
    private func withDisc(_ photo: CGImage) -> CGImage {
        draw(width, height, space: photo.colorSpace!) { context in
            place(photo, in: CGRect(x: 0, y: 0, width: width, height: height), context)
            context.setFillColor(CGColor(colorSpace: photo.colorSpace!, components: [0.8, 0.15, 0.1, 1])!)
            context.fillEllipse(in: disc)
        }
    }

    /// True for a pixel that no edit may change: outside of the ellipse and its soft edge.
    private func isOutside(_ rect: CGRect, softEdge: Double) -> (Int, Int) -> Bool {
        // One pixel of the small mask for its own soft border.
        let far = rect.insetBy(dx: -softEdge - 3, dy: -softEdge - 3)
        return { x, y in
            let dx = (Double(x) + 0.5 - far.midX) / (far.width / 2), dy = (Double(y) + 0.5 - far.midY) / (far.height / 2)
            return dx * dx + dy * dy > 1
        }
    }

    private func check(_ faults: Faults, space: CGColorSpace, line: UInt = #line) async throws {
        let photo = scenery(width, height, space: space), ideal = withDisc(photo)
        let result = try await edit(photo, mask: mask(painted), ideal: ideal, faults: faults)

        XCTAssertEqual(result.width, width, line: line)
        XCTAssertEqual(result.height, height, line: line)
        XCTAssertEqual(result.colorSpace?.name, space.name, line: line)
        let before = Bytes(photo), after = Bytes(result), wanted = Bytes(ideal)
        // The ellipse of the soft edge is a little smaller than the soft edge of the ellipse in the corners, so the box
        // around it is the promise that is checked: nothing at all may differ.
        let soft = Merge.softEdge(for: painted, step: 1)
        let outside = after.difference(to: before, where: { x, y in
            !self.painted.insetBy(dx: -soft - 3, dy: -soft - 3).contains(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5))
        })
        XCTAssertEqual(outside.most, 0, "outside the painted part the bytes are those of the photo", line: line)

        // The change is there, at the right place and in the right colour.
        let inner = disc.insetBy(dx: 12, dy: 12)
        let centre = after[Int(inner.midX), Int(inner.midY)], red = wanted[Int(inner.midX), Int(inner.midY)]
        for channel in 0..<3 { XCTAssertEqual(centre[channel], red[channel], accuracy: 12, line: line) }
        // The rest of the painted part still shows the photo: no other light, nothing moved.
        let calm = after.difference(to: before, where: { x, y in
            let place = CGPoint(x: Double(x), y: Double(y))
            return self.painted.contains(place) && !self.disc.insetBy(dx: -30, dy: -30).contains(place)
        })
        XCTAssertLessThan(calm.mean, 4, line: line)
        // And the edge of the disc is where the model put it.
        let edge = after.difference(to: wanted, where: { x, y in
            self.disc.insetBy(dx: -10, dy: -10).contains(CGPoint(x: Double(x), y: Double(y)))
        })
        XCTAssertLessThan(edge.mean, 9, line: line)
    }

    func testPixelsOutsideThePaintedPartStayTheSame() async throws {
        try await check(.none, space: .srgb)
        try await check(.none, space: .p3)
    }

    /// The model moved everything by a few pixels, made the whole crop brighter and bluer, and answered in its own size.
    func testFaultsOfTheModelAreCorrected() async throws {
        try await check(Faults(), space: .srgb)
        try await check(
            Faults(move: CGVector(dx: -7, dy: 5), zoom: 0.99, contrast: 0.92, brightness: 12, blue: -8, blur: 0.8), space: .p3)
        try await check(Faults(size: CGSize(width: 1376, height: 768)), space: .srgb)
    }

    /// A model that ignores the map and draws something else everywhere can still change only the painted part.
    func testAModelThatIgnoresTheMapCannotChangeTheRest() async throws {
        let photo = scenery(width, height)
        let model = ScriptedModel { _ in
            try ScriptedModel.file(draw(1000, 700) { context in
                context.setFillColor(colour(0.9, 0.1, 0.8))
                context.fill(CGRect(x: 0, y: 0, width: 1000, height: 700))
            })
        }
        let result = try await AIEditor(model: model).run(AIEditRequest(image: photo, mask: mask(painted), instruction: "x"))
        let soft = Merge.softEdge(for: painted, step: 1)
        let difference = Bytes(result).difference(to: Bytes(photo), where: { x, y in
            !self.painted.insetBy(dx: -soft - 3, dy: -soft - 3).contains(CGPoint(x: Double(x) + 0.5, y: Double(y) + 0.5))
        })
        XCTAssertEqual(difference.most, 0)
        XCTAssertGreaterThan(Bytes(result)[880, 580][0], 150, "the painted part is the model's")
    }

    /// Everything outside the soft edge of the shape itself, not only of its box.
    func testTheSoftEdgeFollowsTheShape() async throws {
        let photo = scenery(width, height)
        let ideal = draw(width, height) { context in
            context.setFillColor(colour(0.5, 0.1, 0.1))
            context.fill(CGRect(x: 0, y: 0, width: 1800, height: 1200))
        }
        let result = try await edit(photo, mask: mask(painted), ideal: ideal, faults: .none)
        let soft = Merge.softEdge(for: painted, step: 1)
        // The edge is square-shaped around each painted pixel, so in the diagonal it reaches 1.42 times as far.
        let outside = isOutside(painted, softEdge: soft * 1.42)
        XCTAssertEqual(Bytes(result).difference(to: Bytes(photo), where: outside).most, 0)
        // Inside, everything is painted over.
        let inside = painted.insetBy(dx: 90, dy: 80)
        let rest = Bytes(result).difference(to: Bytes(photo), where: { x, y in inside.contains(CGPoint(x: x, y: y)) })
        XCTAssertLessThan(rest.same, 0.02)
    }

    /// Several painted places at the photo's corner and in its middle, and a mask as large as the photo.
    func testPaintAtTheEdgeOfThePhoto() async throws {
        let photo = scenery(width, height)
        let corner = CGRect(x: -80, y: -60, width: 300, height: 260)
        let ideal = draw(width, height) { context in
            place(photo, in: CGRect(x: 0, y: 0, width: 1800, height: 1200), context)
            context.setFillColor(colour(0.1, 0.6, 0.2))
            context.fill(CGRect(x: 0, y: 0, width: 90, height: 80))
        }
        let result = Bytes(try await edit(photo, mask: mask(corner, scale: 1), ideal: ideal))
        let soft = Merge.softEdge(for: corner, step: 1)
        let outside = result.difference(to: Bytes(photo), where: { x, y in Double(x) > 220 + soft + 2 || Double(y) > 200 + soft + 2 })
        XCTAssertEqual(outside.most, 0)
        for (channel, value) in [26, 153, 51].enumerated() { XCTAssertEqual(result[2, 2][channel], value, accuracy: 14) }
    }

    /// Most of the photo is painted: the whole photo is sent, and the little rest still does not change.
    func testNearlyEverythingPainted() async throws {
        let photo = scenery(900, 600)
        let mask = draw(900, 600) { context in
            context.setFillColor(colour(0, 0, 0))
            context.fill(CGRect(x: 0, y: 0, width: 900, height: 600))
            context.setFillColor(colour(1, 1, 1))
            context.fill(CGRect(x: 100, y: 0, width: 800, height: 600))
        }
        let ideal = draw(900, 600) { context in
            context.setFillColor(colour(0.2, 0.2, 0.6))
            context.fill(CGRect(x: 0, y: 0, width: 900, height: 600))
        }
        let result = Bytes(try await edit(photo, mask: mask, ideal: ideal))
        let soft = Merge.softEdge(for: CGRect(x: 100, y: 0, width: 800, height: 600), step: 1)
        XCTAssertEqual(result.difference(to: Bytes(photo), where: { x, _ in Double(x) < 100 - soft - 2 }).most, 0)
        XCTAssertGreaterThan(result.difference(to: Bytes(photo), where: { x, _ in x > 110 }).mean, 20)
    }

    /// A mask without white is no mask: the words are about the whole photo.
    func testABlackMaskIsNoMask() async throws {
        let photo = scenery(600, 400)
        let model = ScriptedModel { call in call.images[0] }
        let black = draw(60, 40) { $0.setFillColor(colour(0, 0, 0)); $0.fill(CGRect(x: 0, y: 0, width: 60, height: 40)) }
        _ = try await AIEditor(model: model).run(AIEditRequest(image: photo, mask: black, instruction: "Make it evening"))
        XCTAssertEqual(model.calls.first?.images.count, 1)
    }
}
