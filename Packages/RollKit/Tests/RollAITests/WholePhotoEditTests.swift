import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import XCTest

@testable import RollAI

/// Edits without a painted part: what the model did not change stays the photo.
final class WholePhotoEditTests: XCTestCase {
    private let width = 1800, height = 1200

    private func evening(_ photo: CGImage) -> CGImage {
        let darker = CIFilter.exposureAdjust()
        darker.inputImage = CIImage(cgImage: photo)
        darker.ev = -1.3
        let colder = CIFilter.temperatureAndTint()
        colder.inputImage = darker.outputImage
        colder.neutral = CIVector(x: 5000, y: 0)
        colder.targetNeutral = CIVector(x: 6500, y: 0)
        return CIContext().createCGImage(
            colder.outputImage!, from: CGRect(x: 0, y: 0, width: photo.width, height: photo.height), format: .RGBA8,
            colorSpace: photo.colorSpace!)!
    }

    /// The model was asked for nothing and drew the photo again: not one pixel changes.
    func testAnUnchangedPhotoStaysTheSame() async throws {
        let photo = scenery(width, height, space: .p3)
        let faults = Faults(contrast: 1.01, brightness: -1, blue: 1)
        let result = try await edit(photo, ideal: photo, faults: faults)
        XCTAssertEqual(Bytes(result).difference(to: Bytes(photo)).most, 0)
        XCTAssertEqual(result.colorSpace?.name, CGColorSpace.displayP3)
    }

    /// One thing changed, and the model shifted all colours a little: only the thing is new.
    func testALocalChangeLeavesTheRestAlone() async throws {
        let photo = scenery(width, height)
        let ball = CGRect(x: 300, y: 700, width: 160, height: 160)
        let ideal = draw(width, height) { context in
            place(photo, in: CGRect(x: 0, y: 0, width: 1800, height: 1200), context)
            context.setFillColor(colour(0.85, 0.3, 0.1))
            context.fillEllipse(in: ball)
        }
        let result = Bytes(try await edit(photo, ideal: ideal))
        let near = ball.insetBy(dx: -60, dy: -60)
        XCTAssertEqual(
            result.difference(to: Bytes(photo), where: { x, y in !near.contains(CGPoint(x: x, y: y)) }).most, 0)
        let centre = result[380, 780]
        for (channel, value) in [217, 77, 26].enumerated() { XCTAssertEqual(centre[channel], value, accuracy: 12) }
    }

    /// A removed thing leaves nothing behind: no outline, no shade of it.
    func testARemovedThingLeavesNoGhost() async throws {
        let clean = scenery(width, height)
        let photo = draw(width, height) { context in
            place(clean, in: CGRect(x: 0, y: 0, width: 1800, height: 1200), context)
            // A sign on a pole, in front of the sky and the field.
            context.setFillColor(colour(0.25, 0.25, 0.28))
            context.fill(CGRect(x: 500, y: 250, width: 9, height: 500))
            context.setFillColor(colour(0.8, 0.7, 0.1))
            context.fill(CGRect(x: 440, y: 180, width: 130, height: 90))
        }
        let result = Bytes(try await edit(photo, ideal: clean)), wanted = Bytes(clean)
        // Against the sky there is nothing that could hide a rest of it.
        let sign = result.difference(to: wanted, where: { x, y in (430..<580).contains(x) && (170..<590).contains(y) })
        XCTAssertLessThan(sign.mean, 3.5)
        XCTAssertLessThan(sign.most, 22)
        XCTAssertEqual(result.difference(to: Bytes(photo), where: { x, _ in x < 370 || x > 640 }).most, 0)
    }

    /// The light of the whole photo changed: the answer's light with the photo's own fine lines.
    func testAChangeOfTheLightKeepsTheDetailOfThePhoto() async throws {
        let photo = scenery(width, height, space: .p3), ideal = evening(photo)
        let faults = Faults(contrast: 1, brightness: 0, blue: 0, blur: 1.2)
        let result = try await edit(photo, ideal: ideal, faults: faults)
        XCTAssertEqual(result.width, width)
        XCTAssertEqual(result.height, height)
        let difference = Bytes(result).difference(to: Bytes(ideal))
        XCTAssertLessThan(difference.mean, 3, "the light is that of the answer")
        for rect in [CGRect(x: 200, y: 700, width: 600, height: 400), CGRect(x: 1150, y: 260, width: 400, height: 420)] {
            let lines = try detail(result, against: ideal, in: rect)
            XCTAssertGreaterThan(lines.match, 0.93)
            XCTAssertEqual(lines.strength, 1, accuracy: 0.15)
        }
    }

    /// "A little warmer": the colour shift is all there is, so it is the change and not a fault.
    func testASmallChangeOfAllColoursIsKept() async throws {
        let photo = scenery(width, height)
        var faults = Faults.none
        faults.brightness = 5
        faults.blue = -10
        let result = Bytes(try await edit(photo, ideal: photo, faults: faults)), before = Bytes(photo)
        let there = result[300, 100], here = before[300, 100]
        XCTAssertGreaterThan(there[0], here[0] + 1)
        XCTAssertLessThan(there[2], here[2] - 1)
        XCTAssertLessThan(result.difference(to: before).same, 0.2)
    }

    /// The light changed and the model moved the house by some pixels: its edges show once and stay sharp. No second
    /// edge at the old place, no halo and no wide shade.
    func testAMovedEdgeShowsOnce() async throws {
        let wall = Int(1800 * 0.62), window = wall + 45
        for shift in [8.0, 14] {
            let photo = scenery(width, height), ideal = evening(scenery(width, height, houseShift: shift))
            let result = Bytes(try await edit(photo, ideal: ideal, faults: Faults(contrast: 1, brightness: 0, blue: 0)))
            for (edge, rows) in [(wall, 250..<290), (window, 310..<400)] {
                // Each column on its own, averaged against the grain.
                var profile = ((edge - 26)..<(edge + 36)).map { x in
                    rows.reduce(0.0) { $0 + Double(result[x, $1][0]) } / Double(rows.count)
                }
                if profile[0] > profile[profile.count - 1] { profile.reverse() }
                let dark = profile[0], light = profile[profile.count - 1]
                XCTAssertGreaterThan(light - dark, 30)
                var highest = dark, back = 0.0
                for value in profile {
                    highest = max(highest, value)
                    back = max(back, highest - value)
                }
                XCTAssertLessThan(back, 5, "it only gets lighter from one side to the other")
                let between = profile.filter { $0 > dark + (light - dark) * 0.2 && $0 < dark + (light - dark) * 0.8 }
                XCTAssertLessThan(between.count, 5, "the edge is a few pixels wide")
            }
        }
    }

    /// A photo in a shape that the model does not know, larger than its answer: the size stays, and so does the place of
    /// everything.
    func testAnyShapeKeepsItsSize() async throws {
        for (width, height) in [(1500, 1130), (1601, 620), (500, 1377)] {
            let photo = scenery(width, height), ideal = evening(photo)
            let result = try await edit(photo, ideal: ideal, faults: Faults(contrast: 1, brightness: 0, blue: 0))
            XCTAssertEqual(result.width, width)
            XCTAssertEqual(result.height, height)
            XCTAssertLessThan(Bytes(result).difference(to: Bytes(ideal)).mean, 4.5, "\(width) × \(height)")
        }
    }

    /// Nothing in common with the photo ("make it a drawing of a cat"): the answer is used as it is.
    func testAWhollyNewPictureIsUsed() async throws {
        let photo = scenery(900, 600)
        let ideal = draw(900, 600) { context in
            context.setFillColor(colour(0.1, 0.1, 0.4))
            context.fill(CGRect(x: 0, y: 0, width: 900, height: 600))
            context.setFillColor(colour(0.9, 0.8, 0.3))
            context.fillEllipse(in: CGRect(x: 250, y: 100, width: 400, height: 400))
        }
        let result = Bytes(try await edit(photo, ideal: ideal, faults: .none)), wanted = Bytes(ideal)
        for (x, y) in [(20, 20), (450, 300), (880, 580), (450, 150)] {
            for channel in 0..<3 { XCTAssertEqual(result[x, y][channel], wanted[x, y][channel], accuracy: 14) }
        }
    }

    /// Tiny pictures and long strips: no crash, the size stays, and paint keeps its promise there too.
    func testTinyPicturesAndStrips() async throws {
        for (width, height) in [(32, 32), (41, 33), (90, 1400), (2600, 64)] {
            let photo = scenery(width, height)
            let mask = draw(width, height) { context in
                context.setFillColor(colour(0, 0, 0))
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.setFillColor(colour(1, 1, 1))
                context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
            }
            for paint in [nil, mask] {
                let model = PreviewImageModel(delay: .zero)
                let result = try await AIEditor(model: model).run(AIEditRequest(image: photo, mask: paint, instruction: "x"))
                XCTAssertEqual(result.width, width)
                XCTAssertEqual(result.height, height)
                guard paint != nil else { continue }
                XCTAssertEqual(Bytes(result).difference(to: Bytes(photo), where: { x, y in x > 26 || y > 26 }).most, 0)
            }
        }
        await assertThrows(.unreadablePicture) {
            _ = try await AIEditor(model: PreviewImageModel(delay: .zero)).run(AIEditRequest(image: scenery(20, 20), instruction: "x"))
        }
    }
}
