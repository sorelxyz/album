import CoreGraphics
import Foundation
@testable import RollCore
import XCTest

/// "Up and down" and "Left and right": the recipe, the geometry, and the lines that set them.
final class PerspectiveTests: XCTestCase {
    private let frame = CGSize(width: 6000, height: 4000)
    private let tilts: [CropTilt] = [
        CropTilt(vertical: 60), CropTilt(vertical: -100), CropTilt(horizontal: 45), CropTilt(horizontal: -100),
        CropTilt(vertical: 100, horizontal: 100), CropTilt(angle: 8, vertical: -40, horizontal: 25),
    ]

    private func geometry(_ tilt: CropTilt, _ frame: CGSize? = nil) -> CropGeometry {
        CropGeometry(frame: frame ?? self.frame, angle: tilt.angle, vertical: tilt.vertical, horizontal: tilt.horizontal)
    }

    private func corners(_ size: CGSize) -> [CGPoint] {
        [CGPoint(x: 0, y: 0), CGPoint(x: size.width, y: 0), CGPoint(x: size.width, y: size.height), CGPoint(x: 0, y: size.height)]
    }

    // MARK: Recipe

    func testARecipeWithoutPerspectiveIsTheSameTextAsBefore() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        var recipe = EditRecipe()
        recipe.crop.quarterTurns = 1
        recipe.crop.orientation = .portrait
        let text = try XCTUnwrap(String(data: encoder.encode(recipe.crop), encoding: .utf8))
        XCTAssertEqual(
            text,
            #"{"angle":0,"aspect":{"kind":"original"},"enabled":true,"flipped":false,"orientation":"portrait","quarterTurns":1,"rect":{"height":1,"width":1,"x":0,"y":0}}"#)
        XCTAssertFalse(try XCTUnwrap(String(data: encoder.encode(EditRecipe.Crop()), encoding: .utf8)).contains("orientation"))

        // Stored recipes stay equal after a round trip, and read as 0.
        let decoded = try JSONDecoder().decode(EditRecipe.Crop.self, from: Data(text.utf8))
        XCTAssertEqual(decoded, recipe.crop)
        XCTAssertEqual(decoded.tilt, .zero)
    }

    func testPerspectiveIsAnEditThatRoundTrips() throws {
        var recipe = EditRecipe()
        recipe.crop.vertical = -35
        XCTAssertFalse(recipe.isDefault(.crop))
        XCTAssertFalse(recipe.isIdentity)
        recipe.crop.horizontal = 12
        XCTAssertEqual(try JSONDecoder().decode(EditRecipe.self, from: JSONEncoder().encode(recipe)), recipe)
        let wild = Data(#"{"vertical": -900, "horizontal": "much"}"#.utf8)
        let crop = try JSONDecoder().decode(EditRecipe.Crop.self, from: wild)
        XCTAssertEqual(crop.vertical, -100)
        XCTAssertEqual(crop.horizontal, 0)
        recipe.reset(.crop)
        XCTAssertTrue(recipe.isIdentity)
    }

    // MARK: Geometry

    func testTheMiddleStaysInTheMiddleAndNoCornerIsEmpty() {
        for tilt in tilts {
            for size in [frame, CGSize(width: 4000, height: 6000), CGSize(width: 3000, height: 3000)] {
                var geometry = geometry(tilt, size)
                let centre = CGPoint(x: size.width / 2, y: size.height / 2)
                let middle = geometry.framePoint(ofPhoto: centre)
                XCTAssertEqual(middle.x, centre.x, accuracy: 0.001, "\(tilt)")
                XCTAssertEqual(middle.y, centre.y, accuracy: 0.001, "\(tilt)")
                // Without the straighten angle the enlarged photo fills the whole frame, and one corner or side touches it.
                geometry.angle = 0
                XCTAssertTrue(geometry.contains(CGRect(origin: .zero, size: size)), "\(tilt)")
                XCTAssertFalse(geometry.photoContains(CGPoint(x: -4, y: -4)) && geometry.photoContains(CGPoint(x: size.width + 4, y: -4))
                    && geometry.photoContains(CGPoint(x: -4, y: size.height + 4))
                    && geometry.photoContains(CGPoint(x: size.width + 4, y: size.height + 4)), "\(tilt): not larger than needed")
            }
        }
    }

    func testPointsGoThereAndBack() {
        for tilt in tilts {
            let geometry = geometry(tilt)
            for point in corners(frame) + [CGPoint(x: 1234, y: 3210), CGPoint(x: 5000, y: 700)] {
                let back = geometry.photoPoint(ofFrame: geometry.framePoint(ofPhoto: point))
                XCTAssertEqual(back.x, point.x, accuracy: 0.001, "\(tilt)")
                XCTAssertEqual(back.y, point.y, accuracy: 0.001, "\(tilt)")
            }
        }
        // Without a tilt every point stays.
        XCTAssertEqual(geometry(.zero).framePoint(ofPhoto: CGPoint(x: 10, y: 20)), CGPoint(x: 10, y: 20))
    }

    func testTheSignsOfTheSliders() {
        func width(_ geometry: CropGeometry, y: Double) -> Double {
            geometry.framePoint(ofPhoto: CGPoint(x: 6000, y: y)).x - geometry.framePoint(ofPhoto: CGPoint(x: 0, y: y)).x
        }
        func height(_ geometry: CropGeometry, x: Double) -> Double {
            geometry.framePoint(ofPhoto: CGPoint(x: x, y: 4000)).y - geometry.framePoint(ofPhoto: CGPoint(x: x, y: 0)).y
        }
        let up = geometry(CropTilt(vertical: 50))
        XCTAssertLessThan(width(up, y: 0), width(up, y: 4000), "positive: the top is narrower")
        let left = geometry(CropTilt(horizontal: 50))
        XCTAssertLessThan(height(left, x: 0), height(left, x: 6000), "positive: the left side is narrower")
    }

    func testTheCropStaysOnThePhotoWithPerspectiveAndStraighten() {
        for tilt in tilts {
            for angle in [0.0, 12, -30] {
                var crop = EditRecipe.Crop()
                var tilt = tilt
                tilt.angle = angle
                crop.tilt(to: tilt, base: .full, sourceSize: frame)
                let rect = crop.pixelRect(sourceSize: frame)
                let geometry = crop.geometry(sourceSize: frame)
                XCTAssertTrue(geometry.contains(rect), "\(tilt)")
                XCTAssertEqual(rect.width / rect.height, 1.5, accuracy: 0.001)
                for corner in CropGeometry.corners(of: rect) {
                    let source = geometry.photoPoint(ofFrame: corner)
                    XCTAssertTrue(CGRect(origin: .zero, size: frame).insetBy(dx: -0.1, dy: -0.1).contains(source), "\(tilt) \(source)")
                }
                if angle == 0 {
                    XCTAssertEqual(crop.rect, .full, "perspective alone keeps the whole frame")
                } else {
                    XCTAssertFalse(geometry.contains(rect.insetBy(dx: -6, dy: -4)), "not smaller than needed")
                }
                // Back to 0 gives the whole photo.
                crop.tilt(to: .zero, base: crop.straightenBase(sourceSize: frame), sourceSize: frame)
                XCTAssertEqual(crop, EditRecipe.Crop(), "\(tilt)")
            }
        }
    }

    /// Turns and mirrors of an edited photo show the same picture, turned or mirrored.
    func testTurnsAndMirrorsKeepThePerspective() {
        let start = EditRecipe.Crop(angle: 6, vertical: 40, horizontal: -25, aspect: .free, rect: CropRect(x: 0.3, y: 0.3, width: 0.3, height: 0.25))
        let photo = CGPoint(x: 2700, y: 1500)
        /// Where `photo` (a point of the file) is on the screen, from 0 to 1 in the frame.
        func place(_ crop: EditRecipe.Crop) -> CGPoint {
            var p = CGPoint(x: photo.x / frame.width, y: photo.y / frame.height)
            if crop.flipped { p.x = 1 - p.x }
            for _ in 0..<crop.quarterTurns { p = CGPoint(x: 1 - p.y, y: p.x) }
            let size = crop.turnedSize(sourceSize: frame)
            let point = crop.geometry(sourceSize: frame).framePoint(ofPhoto: CGPoint(x: p.x * size.width, y: p.y * size.height))
            return CGPoint(x: point.x / size.width, y: point.y / size.height)
        }
        func check(_ crop: EditRecipe.Crop, _ expected: CGPoint, _ rect: CropRect, _ name: String) {
            XCTAssertEqual(place(crop).x, expected.x, accuracy: 1e-6, name)
            XCTAssertEqual(place(crop).y, expected.y, accuracy: 1e-6, name)
            XCTAssertEqual(crop.rect.x, rect.x, accuracy: 1e-6, name)
            XCTAssertEqual(crop.rect.y, rect.y, accuracy: 1e-6, name)
            XCTAssertEqual(crop.rect.width, rect.width, accuracy: 1e-6, name)
        }
        let at = place(start), r = start.rect
        var crop = start
        crop.rotate(clockwise: true, sourceSize: frame)
        check(crop, CGPoint(x: 1 - at.y, y: at.x), CropRect(x: 1 - r.y - r.height, y: r.x, width: r.height, height: r.width), "right")
        crop = start
        crop.rotate(clockwise: false, sourceSize: frame)
        check(crop, CGPoint(x: at.y, y: 1 - at.x), CropRect(x: r.y, y: 1 - r.x - r.width, width: r.height, height: r.width), "left")
        crop = start
        crop.flip()
        check(crop, CGPoint(x: 1 - at.x, y: at.y), CropRect(x: 1 - r.x - r.width, y: r.y, width: r.width, height: r.height), "mirror")
        crop = start
        crop.flipUpsideDown()
        check(crop, CGPoint(x: at.x, y: 1 - at.y), CropRect(x: r.x, y: 1 - r.y - r.height, width: r.width, height: r.height), "upside down")
        crop.flipUpsideDown()
        XCTAssertEqual(crop.tilt, start.tilt)
        XCTAssertEqual(crop.quarterTurns, 0)
        XCTAssertFalse(crop.flipped)
        // The same on a turned photo.
        var turned = start
        turned.rotate(clockwise: true, sourceSize: frame)
        let turnedAt = place(turned)
        turned.flipUpsideDown()
        XCTAssertEqual(place(turned).x, turnedAt.x, accuracy: 1e-6)
        XCTAssertEqual(place(turned).y, 1 - turnedAt.y, accuracy: 1e-6)
    }

    func testAMirrorOfAnUntiltedPhotoWritesNoMinusZero() throws {
        var crop = EditRecipe.Crop()
        crop.flip()
        crop.flipUpsideDown()
        crop.rotate(clockwise: true, sourceSize: frame)
        crop.rotate(clockwise: false, sourceSize: frame)
        let text = try XCTUnwrap(String(data: JSONEncoder().encode(crop), encoding: .utf8))
        XCTAssertFalse(text.contains("-0"), text)
    }

    func testShapesAreAsTheirWordsSay() {
        let portrait = CGSize(width: 4000, height: 6000)
        for size in [frame, portrait] {
            var crop = EditRecipe.Crop()
            crop.setShape(.ratio(width: 4, height: 5), sourceSize: size)
            XCTAssertEqual(crop.pixelRatio(sourceSize: size)!, 0.8, accuracy: 1e-9)
            crop.setShape(.ratio(width: 16, height: 9), sourceSize: size)
            XCTAssertEqual(crop.pixelRatio(sourceSize: size)!, 16.0 / 9, accuracy: 1e-9)
            crop.toggleOrientation(sourceSize: size)
            crop.setShape(.original, sourceSize: size)
            XCTAssertEqual(crop, EditRecipe.Crop(), "Original gives the whole photo again")
        }
        XCTAssertTrue(CropAspect.ratio(width: 2, height: 3).isSameShape(as: .ratio(width: 3, height: 2)))
        XCTAssertFalse(CropAspect.ratio(width: 4, height: 3).isSameShape(as: .ratio(width: 3, height: 2)))
        XCTAssertFalse(CropAspect.free.isSameShape(as: .ratio(width: 1, height: 1)))
    }
}

/// Lines that should be straight give the sliders.
final class PerspectiveSolverTests: XCTestCase {
    private let frame = CGSize(width: 6000, height: 4000)

    /// A line that is straight up or level in a photo with `tilt`, as it is in the photo without it.
    private func line(_ from: CGPoint, _ to: CGPoint, undoing tilt: CropTilt, axis: StraightLine.Axis) -> StraightLine {
        let geometry = CropGeometry(frame: frame, angle: tilt.angle, vertical: tilt.vertical, horizontal: tilt.horizontal)
        return StraightLine(start: geometry.photoPoint(ofFrame: from), end: geometry.photoPoint(ofFrame: to), axis: axis)
    }

    /// The largest error of the lines after the correction, in degrees.
    private func error(_ lines: [StraightLine], _ tilt: CropTilt) -> Double {
        let geometry = CropGeometry(frame: frame, angle: tilt.angle, vertical: tilt.vertical, horizontal: tilt.horizontal)
        return lines.map { line in
            let a = geometry.framePoint(ofPhoto: line.start), b = geometry.framePoint(ofPhoto: line.end)
            let across = line.axis == .vertical ? b.x - a.x : b.y - a.y
            return asin(abs(across) / hypot(b.x - a.x, b.y - a.y)) * 180 / .pi
        }.max() ?? 0
    }

    func testTwoConvergingWallsBecomeUpright() throws {
        for tilt in [CropTilt(angle: 0, vertical: -40), CropTilt(angle: 3, vertical: 60), CropTilt(angle: -5, vertical: -15)] {
            let lines = [
                line(CGPoint(x: 1500, y: 800), CGPoint(x: 1500, y: 3200), undoing: tilt, axis: .vertical),
                line(CGPoint(x: 4700, y: 900), CGPoint(x: 4700, y: 3000), undoing: tilt, axis: .vertical),
            ]
            let found = try XCTUnwrap(PerspectiveSolver.tilt(lines: lines, frame: frame))
            XCTAssertLessThan(error(lines, found), 0.15, "\(tilt) → \(found)")
            XCTAssertEqual(found.vertical, tilt.vertical, accuracy: 2)
            XCTAssertEqual(found.angle, tilt.angle, accuracy: 0.3)
            XCTAssertEqual(found.horizontal, 0, "upright lines say nothing about left and right")
        }
    }

    func testLevelLinesSetOnlyTheOtherSlider() throws {
        let tilt = CropTilt(angle: 2, horizontal: 50)
        let lines = [
            line(CGPoint(x: 800, y: 700), CGPoint(x: 5200, y: 700), undoing: tilt, axis: .horizontal),
            line(CGPoint(x: 900, y: 3400), CGPoint(x: 5000, y: 3400), undoing: tilt, axis: .horizontal),
        ]
        let found = try XCTUnwrap(PerspectiveSolver.tilt(lines: lines, frame: frame))
        XCTAssertLessThan(error(lines, found), 0.15)
        XCTAssertEqual(found.horizontal, 50, accuracy: 2)
        XCTAssertEqual(found.vertical, 0)
    }

    func testFourLinesSetAllThree() throws {
        let tilt = CropTilt(angle: -4, vertical: -50, horizontal: 35)
        let lines = [
            line(CGPoint(x: 1000, y: 700), CGPoint(x: 1000, y: 3300), undoing: tilt, axis: .vertical),
            line(CGPoint(x: 5000, y: 700), CGPoint(x: 5000, y: 3300), undoing: tilt, axis: .vertical),
            line(CGPoint(x: 1000, y: 700), CGPoint(x: 5000, y: 700), undoing: tilt, axis: .horizontal),
            line(CGPoint(x: 1000, y: 3300), CGPoint(x: 5000, y: 3300), undoing: tilt, axis: .horizontal),
        ]
        let found = try XCTUnwrap(PerspectiveSolver.tilt(lines: lines, frame: frame))
        XCTAssertLessThan(error(lines, found), 0.15, "\(found)")
        XCTAssertEqual(found.vertical, -50, accuracy: 2)
        XCTAssertEqual(found.horizontal, 35, accuracy: 2)
        XCTAssertEqual(found.angle, -4, accuracy: 0.3)
    }

    func testATiltedPhotoIsOnlyStraightened() throws {
        // One wall and one shelf, both turned by the same 3°: no perspective.
        let tilt = CropTilt(angle: 3)
        let lines = [
            line(CGPoint(x: 2000, y: 900), CGPoint(x: 2000, y: 3000), undoing: tilt, axis: .vertical),
            line(CGPoint(x: 1500, y: 2500), CGPoint(x: 4500, y: 2500), undoing: tilt, axis: .horizontal),
        ]
        let found = try XCTUnwrap(PerspectiveSolver.tilt(lines: lines, frame: frame))
        XCTAssertEqual(found, CropTilt(angle: 3))
    }

    func testStraightLinesAndTooFewLines() {
        let wall = StraightLine(start: CGPoint(x: 1000, y: 500), end: CGPoint(x: 1000, y: 3500), axis: .vertical)
        let other = StraightLine(start: CGPoint(x: 5000, y: 500), end: CGPoint(x: 5000, y: 3500), axis: .vertical)
        XCTAssertEqual(PerspectiveSolver.tilt(lines: [wall, other], frame: frame), .zero)
        XCTAssertNil(PerspectiveSolver.tilt(lines: [], frame: frame))
        XCTAssertNil(PerspectiveSolver.tilt(lines: [wall], frame: .zero))
        // A point is no line.
        let point = StraightLine(start: wall.start, end: wall.start, axis: .vertical)
        XCTAssertNil(PerspectiveSolver.tilt(lines: [point, point], frame: frame))
    }

    func testTheResultStaysOnTheSliders() throws {
        // Walls that nearly meet: more than the slider can do.
        let lines = [
            StraightLine(start: CGPoint(x: 2900, y: 300), end: CGPoint(x: 500, y: 3800), axis: .vertical),
            StraightLine(start: CGPoint(x: 3100, y: 300), end: CGPoint(x: 5500, y: 3800), axis: .vertical),
        ]
        let found = try XCTUnwrap(PerspectiveSolver.tilt(lines: lines, frame: frame))
        XCTAssertEqual(found.vertical, -100)
        XCTAssertEqual(found.angle, 0, accuracy: 0.2)
    }

    func testTheAxisOfALineIsHowItLooksNow() {
        let turned = CropGeometry(frame: frame, angle: 0)
        XCTAssertEqual(StraightLine(CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 90), in: turned).axis, .horizontal)
        XCTAssertEqual(StraightLine(CGPoint(x: 0, y: 0), CGPoint(x: 80, y: -90), in: turned).axis, .vertical)
    }
}
