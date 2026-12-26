import AppKit
import RollEngine
import SwiftUI
import XCTest
@testable import Roll

/// The rows of the settings that open as pages, and every way that leads to one of them.
@MainActor
final class SettingsPagesTests: XCTestCase {
    private let server = DestinationSettings(id: "hot", kind: .sftp, host: "nas.example.test", port: 22, username: "u", path: "album")

    // MARK: Open and back

    func testARowOpensAndGoesBack() {
        let pages = SettingsPages()
        XCTAssertNil(pages.part)
        pages.open(.keys)
        XCTAssertEqual(pages.part, .keys)
        XCTAssertFalse(pages.isOpen, "it starts as small as its row")
        pages.grow()
        XCTAssertTrue(pages.isOpen)
        pages.back()
        XCTAssertFalse(pages.isOpen)
        XCTAssertEqual(pages.part, .keys, "it is still on its way to the row")
        pages.closed()
        XCTAssertNil(pages.part)
    }

    /// The end of the way back arrives after the person opened the row again.
    func testARowThatOpensAgainOnItsWayBackStays() {
        let pages = SettingsPages()
        pages.open(.keys)
        pages.grow()
        pages.back()
        pages.open(.keys)
        pages.grow()
        pages.closed()
        XCTAssertEqual(pages.part, .keys)
        XCTAssertTrue(pages.isOpen)
        pages.back()
        pages.open(.space)
        XCTAssertFalse(pages.isOpen, "another row starts small")
        pages.grow()
        pages.closed()
        XCTAssertEqual(pages.part, .space)
    }

    /// Back from the fields of a new place goes to the places, not out of the page.
    func testBackLeavesTheNewPlaceFirst() {
        let pages = SettingsPages()
        pages.show(.places)
        pages.connect("cold", .storage)
        XCTAssertEqual(pages.connecting, "cold")
        XCTAssertEqual(pages.choice, .storage)
        pages.back()
        XCTAssertNil(pages.connecting)
        XCTAssertNil(pages.choice)
        XCTAssertTrue(pages.isOpen)
        pages.back()
        XCTAssertFalse(pages.isOpen)
        // "Choose another kind" does the same.
        pages.show(.places)
        pages.connect("hot", .drive)
        pages.choice = nil
        XCTAssertNil(pages.connecting)
        XCTAssertTrue(pages.isOpen)
    }

    // MARK: Links from the rest of the app

    func testTheLinksOpenTheirPageOnce() {
        let links: [(ReferenceWritableKeyPath<ShellState, Bool>, SettingsPart)] = [
            (\.opensAISettings, .ai), (\.opensSharingSettings, .sharing), (\.opensPlacesSettings, .places),
        ]
        for (flag, part) in links {
            let shell = ShellState(), pages = SettingsPages()
            shell[keyPath: flag] = true
            pages.follow(shell)
            XCTAssertEqual(pages.part, part)
            XCTAssertTrue(pages.isOpen, "at once: there is no row that it could grow from")
            XCTAssertFalse(shell[keyPath: flag], "the next visit starts at the list")
            XCTAssertEqual(pages.takesKeyboard, part == .ai)
            pages.back()
            pages.closed()
            pages.follow(shell)
            XCTAssertNil(pages.part)
        }
    }

    func testALinkLeavesTheNewPlace() {
        let shell = ShellState(), pages = SettingsPages()
        pages.show(.places)
        pages.connect("cold", .storage)
        shell.opensSharingSettings = true
        pages.follow(shell)
        XCTAssertEqual(pages.part, .sharing)
        XCTAssertNil(pages.connecting)
    }

    func testTheRoutesForPictures() {
        for part in SettingsPart.allCases {
            XCTAssertEqual(DevLaunchOptions.settingsPart(route: "settings:\(part.rawValue)", showsKeys: false), part)
        }
        XCTAssertEqual(DevLaunchOptions.settingsPart(route: "settings:space", showsKeys: false), .space)
        XCTAssertEqual(DevLaunchOptions.settingsPart(route: "settings:sharing", showsKeys: false), .sharing)
        XCTAssertNil(DevLaunchOptions.settingsPart(route: "settings", showsKeys: true), "the list, with the state of the keys")
        XCTAssertNil(DevLaunchOptions.settingsPart(route: "people", showsKeys: false))
        XCTAssertNil(DevLaunchOptions.settingsPart(route: nil, showsKeys: false))
        XCTAssertEqual(DevLaunchOptions.settingsPart(route: nil, showsKeys: true), .keys, "a row of the keys is asked for")
        let pages = SettingsPages()
        pages.follow(ShellState(), asked: .space)
        XCTAssertEqual(pages.part, .space)
    }

    // MARK: The real page

    func testTheRealPageFollowsALinkAndEscapeGoesBack() async throws {
        let (window, environment, pages) = show { $0.shell.opensSharingSettings = true }
        defer { window.close() }
        try await waitUntil("the page") { pages.isOpen && pages.part == .sharing }
        XCTAssertFalse(environment.shell.opensSharingSettings)
        // A link that comes while the settings are open.
        environment.shell.opensAISettings = true
        try await waitUntil("the other page") { pages.part == .ai }
        try press("\u{1B}", code: 53, in: window)
        try await waitUntil("the list") { pages.part == nil }
    }

    /// Escape belongs to what is in front of the settings.
    func testEscapeDoesNothingBehindTheShareSheet() async throws {
        let (window, environment, pages) = show { $0.shell.opensSharingSettings = true }
        defer { window.close() }
        try await waitUntil("the page") { pages.isOpen }
        environment.sharing.prompt = SharePrompt(shareID: "s")
        try await Task.sleep(for: .milliseconds(200))
        try? press("\u{1B}", code: 53, in: window)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(pages.isOpen)
        XCTAssertEqual(pages.part, .sharing)
    }

    /// "Open Settings" on the black screen: the person can paste the key at once.
    func testTheLinkToTheAIPutsTheKeyboardInItsField() async throws {
        let (window, _, _) = show { $0.shell.opensAISettings = true }
        defer { window.close() }
        try await waitUntil("the field") { self.field("sk-or-…", in: window)?.currentEditor() != nil }
    }

    func testTheKeyboardGoesToTheHeadline() async throws {
        let (window, _, pages) = show { _ in }
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertIdentical(window.firstResponder, window, "nothing has the keyboard in the list")
        pages.open(.space)
        try await waitUntil("the headline") { pages.isOpen && window.firstResponder !== window }
    }

    /// The typed text is still there after a look at the list.
    func testAPageKeepsWhatIsTyped() async throws {
        let (window, _, pages) = show { $0.shell.opensSharingSettings = true }
        defer { window.close() }
        let example = "For example my-shared-albums"
        try await waitUntil("the field") { self.field(example, in: window) != nil }
        let bucket = try XCTUnwrap(field(example, in: window))
        window.makeFirstResponder(bucket)
        try XCTUnwrap(bucket.currentEditor() as? NSTextView).insertText("my-links", replacementRange: NSRange(location: 0, length: 0))
        try await Task.sleep(for: .milliseconds(100))
        try press("\u{1B}", code: 53, in: window)
        try await waitUntil("the list") { pages.part == nil && self.field(example, in: window) == nil }
        pages.show(.sharing)
        try await waitUntil("the text") { self.field(example, in: window)?.stringValue == "my-links" }
    }

    // MARK: Helpers

    private func show(_ prepare: (AppEnvironment) -> Void) -> (NSWindow, AppEnvironment, SettingsPages) {
        let engine = StubEngine(), pages = SettingsPages()
        engine.state.withLock { $0.setup = SetupState(hasKeys: true, destinations: [server]) }
        let environment = AppEnvironment(engine: engine)
        prepare(environment)
        environment.sharing.refresh()
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 900, height: 900), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = NSHostingView(rootView: SettingsView(environment: environment, pages: pages))
        window.orderBack(nil)
        return (window, environment, pages)
    }

    private func press(_ key: String, code: UInt16, in window: NSWindow) throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code))
        window.sendEvent(event)
    }

    private func field(_ example: String, in window: NSWindow) -> NSTextField? {
        func fields(_ view: NSView) -> [NSTextField] { (view as? NSTextField).map { [$0] } ?? view.subviews.flatMap(fields) }
        return window.contentView.map(fields)?.first { $0.placeholderString == example || $0.placeholderAttributedString?.string == example }
    }

    private struct TooLate: Error, CustomStringConvertible { var description: String }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        guard condition() else { throw TooLate(description: "timed out waiting for \(what)") }
    }
}
