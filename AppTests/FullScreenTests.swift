import AppKit
import RollCore
import XCTest
@testable import Roll

/// The photo alone on black and the full screen under it: what a double-click, Esc and macOS do in each state.
final class FullScreenRulesTests: XCTestCase {
    private var rules = FullScreenRules()

    /// macOS brings the window to the full screen, or back.
    private func arrive(full: Bool, changesAgain: Bool = false, line: UInt = #line) {
        rules.windowWill(enter: full)
        XCTAssertEqual(rules.windowDid(full: full), changesAgain, line: line)
    }

    func testADoubleClickBringsTheFullScreenAndTheNextOneGoesBack() {
        XCTAssertTrue(rules.doubleClick())
        XCTAssertTrue(rules.isAlone, "black at once, before the window grows")
        arrive(full: true)
        XCTAssertTrue(rules.isAlone)
        XCTAssertEqual(rules.window, .full)
        XCTAssertTrue(rules.doubleClick())
        XCTAssertFalse(rules.isAlone)
        arrive(full: false)
        XCTAssertEqual(rules, FullScreenRules(), "as at the start")
    }

    func testEscGoesBackToo() {
        XCTAssertTrue(rules.doubleClick())
        arrive(full: true)
        XCTAssertTrue(rules.back())
        arrive(full: false)
        XCTAssertEqual(rules, FullScreenRules())
        XCTAssertFalse(rules.back(), "nothing to go back from")
    }

    /// The user's own full screen (the green button, the menu, ⌃⌘F) stays.
    func testInFullScreenADoubleClickOnlyHidesAndShowsWhatIsAroundThePhoto() {
        arrive(full: true)
        XCTAssertFalse(rules.isAlone)
        XCTAssertFalse(rules.doubleClick())
        XCTAssertTrue(rules.isAlone)
        XCTAssertFalse(rules.doubleClick())
        XCTAssertFalse(rules.isAlone)
        XCTAssertFalse(rules.doubleClick())
        XCTAssertFalse(rules.back())
        XCTAssertFalse(rules.isAlone)
        XCTAssertEqual(rules.window, .full)
    }

    /// The green button, the menu and ⌃⌘F leave the full screen: the whole page is back.
    func testLeavingByMacOSShowsThePage() {
        XCTAssertTrue(rules.doubleClick())
        arrive(full: true)
        rules.windowWill(enter: false)
        XCTAssertFalse(rules.isAlone, "the page is there while the window gets smaller")
        XCTAssertFalse(rules.windowDid(full: false))
        XCTAssertEqual(rules, FullScreenRules())

        arrive(full: true)
        XCTAssertFalse(rules.doubleClick())
        arrive(full: false)
        XCTAssertEqual(rules, FullScreenRules(), "also from the user's own full screen")
    }

    /// macOS takes no orders while the window moves: the last wish counts when it is there.
    func testAChangeOfMindWhileTheWindowMoves() {
        XCTAssertTrue(rules.doubleClick())
        rules.windowWill(enter: true)
        XCTAssertFalse(rules.back(), "not now")
        XCTAssertFalse(rules.isAlone)
        XCTAssertTrue(rules.windowDid(full: true), "now it leaves")
        rules.windowWill(enter: false)
        XCTAssertFalse(rules.doubleClick())
        XCTAssertTrue(rules.isAlone)
        XCTAssertTrue(rules.windowDid(full: false), "and comes again")
        XCTAssertTrue(rules.isAlone)
        arrive(full: true)
        XCTAssertTrue(rules.isAlone)
        XCTAssertEqual(rules.window, .full)
    }

    func testTwoChangesOfMindAreNone() {
        XCTAssertTrue(rules.doubleClick())
        rules.windowWill(enter: true)
        XCTAssertFalse(rules.doubleClick())
        XCTAssertFalse(rules.doubleClick())
        XCTAssertFalse(rules.windowDid(full: true))
        XCTAssertTrue(rules.isAlone)
        XCTAssertTrue(rules.back(), "it is still the full screen of the double-click")
    }

    /// ⌃⌘F, and a double-click before the window is there.
    func testADoubleClickOnTheWayToTheUsersFullScreen() {
        rules.windowWill(enter: true)
        XCTAssertFalse(rules.doubleClick())
        XCTAssertFalse(rules.windowDid(full: true))
        XCTAssertTrue(rules.isAlone)
        XCTAssertFalse(rules.back())
        XCTAssertEqual(rules.window, .full)
    }

    /// The page closes (⌘K, the last photo was deleted) while the photo is alone.
    func testLeavingThePageEndsWhatTheDoubleClickBegan() {
        XCTAssertTrue(rules.doubleClick())
        arrive(full: true)
        XCTAssertTrue(rules.back())
        arrive(full: false)
        XCTAssertEqual(rules, FullScreenRules())
    }

    func testMacOSSaysNo() {
        XCTAssertTrue(rules.doubleClick())
        rules.settled(isFull: false)
        XCTAssertEqual(rules, FullScreenRules(), "the page, in the window")

        XCTAssertTrue(rules.doubleClick())
        arrive(full: true)
        XCTAssertTrue(rules.back())
        rules.settled(isFull: true)
        XCTAssertEqual(rules.window, .full)
        XCTAssertFalse(rules.isAlone)
        XCTAssertFalse(rules.doubleClick(), "from now on it is a full screen like any other")
    }
}

/// The same with a window that only says that it changes.
@MainActor
final class FullScreenTests: XCTestCase {
    private func made() -> (full: FullScreen, window: NSWindow, changes: () -> Int) {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let full = FullScreen()
        final class Count { var value = 0 }
        let count = Count()
        full.change = { _ in count.value += 1 }
        full.patience = .milliseconds(80)
        full.attach(window)
        return (full, window, { count.value })
    }

    private func say(_ name: Notification.Name, _ window: NSWindow) {
        NotificationCenter.default.post(name: name, object: window)
    }

    func testItFollowsTheWindow() async throws {
        let (full, window, changes) = made()
        full.doubleClick()
        XCTAssertEqual(changes(), 1)
        say(NSWindow.willEnterFullScreenNotification, window)
        XCTAssertTrue(full.isFull)
        XCTAssertTrue(full.isMoving)
        say(NSWindow.didEnterFullScreenNotification, window)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(full.isAlone)
        XCTAssertFalse(full.isMoving)
        full.back()
        XCTAssertEqual(changes(), 2)
        say(NSWindow.willExitFullScreenNotification, window)
        XCTAssertFalse(full.isFull)
        XCTAssertTrue(full.isMoving)
        say(NSWindow.didExitFullScreenNotification, window)
        XCTAssertFalse(full.isMoving)
        XCTAssertFalse(full.isAlone)
    }

    /// A window that macOS does not bring to the full screen (a sheet is open) never says a word.
    func testAWindowThatDoesNotAnswerShowsThePageAgain() async throws {
        let (full, window, changes) = made()
        full.doubleClick()
        XCTAssertTrue(full.isAlone)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertFalse(full.isAlone)
        XCTAssertFalse(full.isFull)
        full.doubleClick()
        XCTAssertEqual(changes(), 2, "and the next double-click tries again")
        withExtendedLifetime(window) {}
    }

    func testAClosedWindowForgetsThePhoto() {
        let (full, window, _) = made()
        full.doubleClick()
        say(NSWindow.willEnterFullScreenNotification, window)
        say(NSWindow.didEnterFullScreenNotification, window)
        say(NSWindow.willCloseNotification, window)
        XCTAssertFalse(full.isAlone)
        XCTAssertFalse(full.isFull)
    }

    /// The whole window: the three dots lie exactly over the real buttons, also after the window changed its size.
    func testTheDotsOfTheWindow() async throws {
        let environment = AppEnvironment(engine: StubEngine())
        let controller = MainWindowController(environment: environment)
        let window = try XCTUnwrap(controller.window)
        let buttons = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton].compactMap { window.standardWindowButton($0) }
        let dots = try XCTUnwrap(buttons[0].superview?.subviews.compactMap { $0 as? DotsView }.first)
        environment.showsFirstRun = false
        environment.route = .library(SearchQuery())
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(dots.isHidden)
        XCTAssertEqual(buttons.map(\.alphaValue), [1, 1, 1])

        environment.openPhoto(1, context: SearchQuery())
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(dots.isHidden)
        XCTAssertEqual(buttons.map(\.alphaValue), [0, 0, 0])
        XCTAssertEqual(buttons.map(\.isHidden), [false, false, false], "a click goes to them")
        XCTAssertNil(dots.hitTest(CGPoint(x: dots.frame.midX, y: dots.frame.midY)))
        for size in [CGSize(width: 720, height: 540), CGSize(width: 1500, height: 900)] {
            window.setFrame(CGRect(origin: window.frame.origin, size: size), display: false)
            try await Task.sleep(for: .milliseconds(100))
            let places = dots.places.map { $0.offsetBy(dx: dots.frame.minX, dy: dots.frame.minY) }
            XCTAssertEqual(places, buttons.map(\.frame))
            XCTAssertLessThan(try XCTUnwrap(places.last?.maxX), TrafficLights.barLeading(isFull: false))
        }

        dots.mouseEntered(with: try XCTUnwrap(NSEvent.enterExitEvent(
            with: .mouseEntered, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)))
        // At once: with the next layout the dots look where the pointer really is.
        XCTAssertEqual(buttons.map(\.alphaValue), [1, 1, 1], "under the pointer they are there")

        environment.closePhoto()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(dots.isHidden)
        XCTAssertEqual(buttons.map(\.alphaValue), [1, 1, 1])
    }

    func testOnlyThePagesWithoutASidebarHaveDots() {
        func look(
            sidebar: Bool = false, covered: Bool = false, alone: Bool = false, full: Bool = false, moving: Bool = false, black: Bool = false
        ) -> TrafficLights.Look {
            TrafficLights.look(
                showsSidebar: sidebar, isCovered: covered, isAlone: alone, isFull: full, isMoving: moving, isOnBlack: black)
        }
        XCTAssertEqual(look(sidebar: true), .buttons)
        XCTAssertEqual(look(sidebar: true, covered: true), .none, "the open search is over them")
        XCTAssertEqual(look(), .dots(onBlack: false))
        XCTAssertEqual(look(black: true), .dots(onBlack: true))
        XCTAssertEqual(look(alone: true), .none, "nothing but the photo")
        // In full screen macOS keeps the buttons away, and brings them with the menu bar: the green one must be there.
        XCTAssertEqual(look(full: true), .buttons)
        XCTAssertEqual(look(alone: true, full: true), .buttons)
        XCTAssertEqual(look(moving: true), .none, "macOS did not put them back yet")
        XCTAssertEqual(look(alone: true, full: true, moving: true), .none, "nothing flashes on the black")
        XCTAssertEqual(look(sidebar: true, moving: true), .buttons)
    }
}
