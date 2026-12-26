import AppKit
import RollCore
import RollEngine
import XCTest
@testable import Roll

/// The small rules of the photo view: the panel, the edges, the swipe, the words in the bar.
@MainActor
final class PhotoScreenTests: XCTestCase {
    // MARK: Panel

    private func withDefaults(_ body: (UserDefaults) -> Void) {
        let suite = "roll-photo-panel-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        body(defaults)
    }

    func testThePanelIsClosedAtFirstAndThenStaysAsLeft() {
        withDefaults { defaults in
            var panel = PhotoPanel(defaults: defaults)
            XCTAssertNil(panel.shown(isPhoto: true))
            panel.press(.details, isPhoto: true)
            XCTAssertEqual(PhotoPanel(defaults: defaults).shown(isPhoto: true), .details)
            panel.press(.details, isPhoto: true)
            XCTAssertNil(PhotoPanel(defaults: defaults).shown(isPhoto: true))
        }
    }

    func testTheSameIconClosesAndTheOtherSwitches() {
        var panel = PhotoPanel(defaults: nil)
        panel.press(.edit, isPhoto: true)
        XCTAssertEqual(panel.shown(isPhoto: true), .edit)
        panel.press(.details, isPhoto: true)
        XCTAssertEqual(panel.shown(isPhoto: true), .details)
        panel.press(.details, isPhoto: true)
        XCTAssertNil(panel.shown(isPhoto: true))
    }

    func testAVideoShowsDetailsAndKeepsTheChoiceForPhotos() {
        var panel = PhotoPanel(defaults: nil)
        panel.show(.edit)
        XCTAssertEqual(panel.shown(isPhoto: false), .details)
        XCTAssertEqual(panel.shown(isPhoto: true), .edit)
        // The details icon closes what a video shows.
        panel.press(.details, isPhoto: false)
        XCTAssertNil(panel.shown(isPhoto: false))
    }

    // MARK: Edges

    func testOnlyTheOuterEdgesStep() {
        XCTAssertEqual(PhotoEdge.at(x: 0, width: 1000), .previous)
        XCTAssertEqual(PhotoEdge.at(x: 129, width: 1000), .previous)
        XCTAssertNil(PhotoEdge.at(x: 131, width: 1000))
        XCTAssertNil(PhotoEdge.at(x: 869, width: 1000))
        XCTAssertEqual(PhotoEdge.at(x: 871, width: 1000), .next)
        XCTAssertNil(PhotoEdge.at(x: -1, width: 1000))
        XCTAssertNil(PhotoEdge.at(x: 1001, width: 1000))
    }

    func testTheChevronsLieInTheirEdges() {
        let size = CGSize(width: 800, height: 600)
        for edge in PhotoEdge.allCases {
            let frame = edge.chevronFrame(in: size)
            XCTAssertEqual(PhotoEdge.at(x: frame.midX, width: size.width), edge)
            XCTAssertEqual(frame.midY, 300)
        }
    }

    /// Left half black, right half white.
    private func halves() throws -> CGImage {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 200, height: 100, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(.black)
        context.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
        context.setFillColor(.white)
        context.fill(CGRect(x: 100, y: 0, width: 100, height: 100))
        return try XCTUnwrap(context.makeImage())
    }

    func testAChevronIsReadableOnThePhotoAndOnTheWindow() throws {
        let image = try halves()
        let size = CGSize(width: 400, height: 200)
        let whole = CGRect(origin: .zero, size: size)
        let previous = PhotoEdge.previous.chevronFrame(in: size), next = PhotoEdge.next.chevronFrame(in: size)
        XCTAssertEqual(ChevronTone.over(image, photo: whole, chevron: previous), .white)
        XCTAssertEqual(ChevronTone.over(image, photo: whole, chevron: next), .black)
        // A narrow photo in the middle: the chevrons are on the window.
        let middle = CGRect(x: 150, y: 0, width: 100, height: 200)
        XCTAssertEqual(ChevronTone.over(image, photo: middle, chevron: previous), .ink)
        XCTAssertEqual(ChevronTone.over(nil, photo: whole, chevron: next), .ink)
    }

    // MARK: Swipe

    private func steps(_ deltas: [CGSize]) -> [Int] {
        var swipe = SwipeStep()
        var steps = [swipe.add(.zero, phase: .began)]
        for delta in deltas { steps.append(swipe.add(delta, phase: .changed)) }
        steps.append(swipe.add(.zero, phase: .ended))
        return steps.compactMap { $0 }
    }

    func testOneSwipeIsOneStep() {
        XCTAssertEqual(steps(Array(repeating: CGSize(width: -20, height: 1), count: 20)), [1])
        XCTAssertEqual(steps(Array(repeating: CGSize(width: 20, height: -2), count: 20)), [-1])
    }

    func testAShortOrUprightMoveIsNoStep() {
        XCTAssertEqual(steps([CGSize(width: -30, height: 0)]), [])
        XCTAssertEqual(steps(Array(repeating: CGSize(width: -8, height: 20), count: 20)), [])
    }

    func testAMouseWheelAndTheRollAfterASwipeAreNoStep() {
        var swipe = SwipeStep()
        XCTAssertNil(swipe.add(CGSize(width: -200, height: 0), phase: []))
        XCTAssertNil(swipe.add(.zero, phase: .began))
        XCTAssertEqual(swipe.add(CGSize(width: -60, height: 0), phase: .changed), 1)
        XCTAssertNil(swipe.add(.zero, phase: .ended))
        XCTAssertNil(swipe.add(CGSize(width: -200, height: 0), phase: []))
    }

    // MARK: Bar

    func testTheWordsInTheBar() {
        XCTAssertEqual(PhotoTitle.name("P1055415.RW2"), "P1055415")
        XCTAssertEqual(PhotoTitle.name("Trip.2026.JPG"), "Trip.2026")
        XCTAssertEqual(PhotoTitle.name(".hidden"), ".hidden")
        XCTAssertEqual(PhotoTitle.name("scan"), "scan")

        func place(_ tokens: [SearchToken], text: String = "", position: Int? = 3, name: String? = nil) -> String? {
            PhotoTitle.place(
                position: position, count: 6204, context: SearchQuery(tokens: tokens, text: text), personName: name)
        }
        XCTAssertEqual(place([]), "3 of 6,204")
        XCTAssertEqual(place([.collection("Sea trip")]), "3 of 6,204 in Sea trip")
        XCTAssertEqual(place([.person(1)], name: "Milo"), "3 of 6,204 with Milo")
        XCTAssertEqual(place([.person(1)]), "3 of 6,204")
        XCTAssertEqual(place([.collection("Sea trip")], text: "dog"), "3 of 6,204")
        XCTAssertNil(place([], position: nil))
    }

    // MARK: Lines of the sentence

    func testTheSentenceTakesTheSmallestWidthWithTheSameLines() {
        // 500 points of words in lines of 30 points.
        let width = BalancedLines.width(in: 260) { (500 / $0).rounded(.up) * 30 }
        XCTAssertEqual(width, 250, accuracy: 1)
        XCTAssertEqual(BalancedLines.width(in: 0) { _ in 30 }, 0)
    }

    func testSmallWordsStayWithTheWordAfterThem() {
        XCTAssertEqual(SentenceView.tied(.init(text: " evening in ")), " evening in\u{A0}")
        XCTAssertEqual(SentenceView.tied(.init(text: ", on a ")), ", on\u{A0}a\u{A0}")
        XCTAssertEqual(SentenceView.tied(.init(text: "July 2025", link: .month(year: 2025, month: 7))), "July\u{A0}2025")
        XCTAssertEqual(SentenceView.tied(.init(text: "New York", link: .place("New York"))), "New York")
    }
}
