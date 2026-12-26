import CoreGraphics
import XCTest
@testable import Roll

/// The places on the black screen and the one movement to it.
@MainActor
final class AIScreenLayoutTests: XCTestCase {
    private let windows = [
        CGSize(width: 720, height: 540), CGSize(width: 1096, height: 872), CGSize(width: 1200, height: 800),
        CGSize(width: 2560, height: 1410),
    ]
    private let photos = [
        "horizontal": CGSize(width: 6000, height: 4000), "vertical": CGSize(width: 4000, height: 6000),
        "panorama": CGSize(width: 12_000, height: 2400), "tall": CGSize(width: 1500, height: 9000),
        "square": CGSize(width: 3000, height: 3000),
    ]

    func testThePhotoNeverGoesUnderTheBarTheRowOrTheBox() {
        for window in windows {
            let layout = AIScreenLayout(window: window)
            for (name, size) in photos {
                for hasRow in [false, true] {
                    let photo = AIScreenLayout.fit(size, in: layout.photoArea(hasRow: hasRow)), what = "\(name) in \(window)"
                    XCTAssertGreaterThanOrEqual(photo.minY, Theme.topBarHeight, what)
                    XCTAssertLessThanOrEqual(photo.maxY, layout.box.minY - AIScreenLayout.gap + 0.001, what)
                    if hasRow { XCTAssertLessThanOrEqual(photo.maxY, layout.row.minY - AIScreenLayout.gap + 0.001, what) }
                    XCTAssertGreaterThanOrEqual(photo.minX, -0.001, what)
                    XCTAssertLessThanOrEqual(photo.maxX, window.width + 0.001, what)
                    XCTAssertEqual(photo.midX, window.width / 2, accuracy: 0.001, what)
                    XCTAssertEqual(photo.width / photo.height, size.width / size.height, accuracy: 0.001, what)
                    XCTAssertGreaterThan(photo.height, 50, what)
                }
            }
        }
    }

    func testTheRowTheLineAndTheBoxDoNotOverlap() {
        for window in windows {
            let layout = AIScreenLayout(window: window)
            XCTAssertEqual(layout.row.maxY, layout.box.minY)
            XCTAssertGreaterThanOrEqual(layout.message.minY, layout.row.minY + FamilyRow.pictureHeight, "under the pictures")
            XCTAssertLessThanOrEqual(layout.message.maxY, layout.box.minY)
            XCTAssertLessThanOrEqual(layout.box.maxY, window.height)
        }
    }

    func testTheBoxIsAtTheBottomCentre() {
        let small = AIScreenLayout(window: windows[0]).box, large = AIScreenLayout(window: windows[3]).box
        XCTAssertEqual(small, CGRect(x: 40, y: 472, width: 640, height: 50))
        XCTAssertEqual(large, CGRect(x: 960, y: 1342, width: 640, height: 50))
    }

    /// Under the photo the box is a small one with the same middle and the same distance from the bottom as before.
    func testTheBoxUnderThePhotoIsSmall() {
        func box(_ window: CGSize) -> CGRect {
            AIScreenLayout.box(in: CGSize(width: window.width - Theme.panelWidth, height: window.height))
        }
        XCTAssertEqual(box(windows[2]), CGRect(x: 238, y: 738, width: 420, height: 44))
        for window in windows {
            let page = box(window), black = AIScreenLayout(window: window).box, width = window.width - Theme.panelWidth
            XCTAssertEqual(page.maxY, black.maxY)
            XCTAssertEqual(page.midX, width / 2)
            XCTAssertLessThanOrEqual(page.width, 420)
            XCTAssertGreaterThan(page.width, 260)
        }
        XCTAssertLessThan(box(windows[0]).width, 420, "narrower in a narrow window")
        // The button for the original is as high as the box, and never under the panel.
        for window in windows {
            let hold = AIScreenLayout.hold(beside: box(window))
            XCTAssertEqual(hold.size, CGSize(width: 44, height: 44))
            XCTAssertEqual(hold.midY, box(window).midY)
            XCTAssertEqual(hold.minX - box(window).maxX, 8)
            XCTAssertLessThanOrEqual(hold.maxX, window.width - Theme.panelWidth - AIScreenLayout.boxSide)
        }
    }

    /// The close icon is where the photo page has its last icon.
    func testTheCloseIconIsInTheLastPlaceOfTheBar() {
        let close = AIScreenLayout(window: windows[2]).close
        XCTAssertEqual(close, CGRect(x: 1154, y: 16, width: 32, height: 32))
    }

    // MARK: The movement

    private func frames(_ window: CGSize, photo: CGSize) -> (page: AIMotion.Frame, black: AIMotion.Frame) {
        let layout = AIScreenLayout(window: window), pageWidth = window.width - Theme.panelWidth
        let stage = CGRect(x: 14, y: 68, width: pageWidth - 28, height: window.height - 68 - AIScreenLayout.roomForPageBox)
        let area = layout.photoArea(hasRow: false)
        return (
            AIMotion.Frame(
                stage: stage, photo: AIScreenLayout.fit(photo, in: stage),
                box: AIScreenLayout.box(in: CGSize(width: pageWidth, height: window.height)),
                close: AIScreenLayout.lastIcon(barWidth: pageWidth), panelOffset: 0, black: 0, tint: 0, late: 0),
            AIMotion.Frame(
                stage: area, photo: AIScreenLayout.fit(photo, in: area), box: layout.box, close: layout.close,
                panelOffset: Theme.panelWidth, black: 1, tint: 1, late: 1)
        )
    }

    /// Frame by frame: it starts and ends exactly in the two places, always goes the same way, and has no jump.
    func testTheMovementIsOneWayWithoutAJump() {
        for photo in photos.values {
            let (page, black) = frames(CGSize(width: 1200, height: 800), photo: photo)
            let steps = 42  // 0.35 s at 120 frames a second
            let all = (0...steps).map { page.toward(black, at: Double($0) / Double(steps)) }
            XCTAssertEqual(all.first, page)
            XCTAssertEqual(all.last?.box.minX ?? 0, black.box.minX, accuracy: 0.001)
            XCTAssertEqual(all.last?.photo.width ?? 0, black.photo.width, accuracy: 0.001)
            let measures: [(AIMotion.Frame) -> CGFloat] = [
                { $0.box.minX }, { $0.box.maxX }, { $0.photo.minX }, { $0.photo.maxX }, { $0.photo.minY }, { $0.photo.maxY },
                { $0.close.minX }, { $0.panelOffset }, { $0.black * 100 },
            ]
            for measure in measures {
                let values = all.map(measure), way = values[steps] - values[0]
                for (before, after) in zip(values, values.dropFirst()) {
                    XCTAssertGreaterThanOrEqual((after - before) * (way < 0 ? -1 : 1), -0.001, "never back")
                    XCTAssertLessThanOrEqual(abs(after - before), abs(way) * 0.05 + 0.001, "no jump")
                }
                // Slow at both ends.
                XCTAssertLessThan(abs(values[1] - values[0]), abs(way) * 0.01 + 0.001)
                XCTAssertLessThan(abs(values[steps] - values[steps - 1]), abs(way) * 0.01 + 0.001)
            }
            for frame in all { XCTAssertEqual(frame.box.maxY, page.box.maxY, accuracy: 0.001, "the box stays on its line") }
        }
    }

    func testTheCurveIsTheOneOfCoreAnimation() {
        XCTAssertEqual(AIMotion.curve.part(at: 0), 0)
        XCTAssertEqual(AIMotion.curve.part(at: 0.5), 0.5, accuracy: 0.001)
        XCTAssertEqual(AIMotion.curve.part(at: 0.25), 0.129, accuracy: 0.002)
        XCTAssertEqual(AIMotion.curve.part(at: 1), 1)
    }

    /// The box goes from a little darker than the window to a little lighter, and its words from dark to light. For at most
    /// three frames of 60 a second one of them has nearly the colour behind it.
    func testTheBoxDoesNotBlink() {
        let page = AIMotion.Frame(stage: .zero, photo: .zero, box: .zero, close: .zero, panelOffset: 0, black: 0, tint: 0, late: 0)
        var black = page
        (black.black, black.tint, black.late) = (1, 1, 1)
        func unseen(_ from: AIMotion.Frame, _ to: AIMotion.Frame) -> Int {
            (0...21).count { step in
                let frame = from.toward(to, at: Double(step) / 21)
                let window = 1 - frame.black, box = 0.93 - 0.80 * frame.tint, words = 0.43 + 0.17 * frame.tint
                return abs(box - window) < 0.02 || abs(words - box) < 0.08
            }
        }
        XCTAssertLessThanOrEqual(unseen(page, black), 3)
        XCTAssertEqual(AIMotion.tint.reversed.reversed.part(at: 0.3), AIMotion.tint.part(at: 0.3), accuracy: 0.001)
        XCTAssertEqual(AIMotion.tint.reversed.part(at: 0.3), 1 - AIMotion.tint.part(at: 0.7), accuracy: 0.001, "the same way back")
    }

    /// The row lies where the photo of the page ends, and the close icon where the page has its last icon. Neither is seen
    /// before those have made way.
    func testTheRowAndTheCloseIconComeAfterThePhotoAndTheIconsOfThePage() {
        let size = CGSize(width: 1096, height: 872), layout = AIScreenLayout(window: size)
        let stage = CGRect(x: 14, y: Theme.topBarHeight, width: size.width - 28, height: size.height - Theme.topBarHeight - 14)
        let page = AIMotion.Frame(
            stage: stage, photo: AIScreenLayout.fit(CGSize(width: 4320, height: 6000), in: stage), box: layout.box, boxOpacity: 0,
            close: layout.close, panelOffset: 0, black: 0, tint: 0, late: 0)
        let area = layout.photoArea(hasRow: true)
        let black = AIMotion.Frame(
            stage: area, photo: AIScreenLayout.fit(CGSize(width: 4320, height: 6000), in: area), box: layout.box,
            close: layout.close, panelOffset: 0, black: 1, tint: 1, late: 1)
        for step in 0...20 {
            let frame = page.toward(black, at: Double(step) / 20)
            let covered = max(0, frame.photo.maxY - layout.row.minY)
            if covered > layout.row.height / 4 { XCTAssertLessThan(frame.late, 0.15, "step \(step)") }
            if frame.black < 0.5 { XCTAssertLessThan(frame.late, 0.15, "step \(step)") }
        }
        XCTAssertEqual(page.toward(black, at: 1), black)
    }
}
