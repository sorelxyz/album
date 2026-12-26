import AppKit
import SwiftUI
import XCTest
@testable import Roll

/// The fields that open ready to type. (`PersonPanelTests` has the ones for names, `EditPanelContentTests` the one of a preset.)
@MainActor
final class TakesFocusTests: XCTestCase {
    private final class Later: ObservableObject { @Published var isReady = false }

    private struct Field: View {
        @ObservedObject var later: Later
        @State private var text = ""
        @FocusState private var isFocused: Bool
        var body: some View { TextField("Name", text: $text).focused($isFocused).takesFocus($isFocused, when: later.isReady) }
    }

    private func open(_ view: some View) -> NSWindow {
        let window = UnseenWindow(size: CGSize(width: 500, height: 300))
        window.contentView = NSHostingView(rootView: ScrollView { view }.frame(width: 500, height: 300))
        window.orderFront(nil)
        addTeardownBlock { @MainActor in window.close() }
        return window
    }

    private func hasTheKeys(_ window: NSWindow, within: Duration = .seconds(3)) async throws -> Bool {
        let end = ContinuousClock.now + within
        while ContinuousClock.now < end {
            if window.firstResponder is NSText { return true }
            try await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    func testAKeyFieldTakesTheKeysOnlyWhenItIsAskedTo() async throws {
        for (takes, isLarge) in [(true, false), (true, true), (false, false)] {
            let window = open(KeyField(
                label: "Passphrase", prompt: "Passphrase", text: .constant(""), takesKeyboard: takes, isLarge: isLarge) {})
            let has = try await hasTheKeys(window, within: takes ? .seconds(3) : .milliseconds(400))
            XCTAssertEqual(has, takes, "large: \(isLarge)")
        }
    }

    /// The eye changes one field for another one, and the person goes on typing.
    func testTheEyeKeepsTheKeysInTheField() async throws {
        let window = open(KeyField(label: "Passphrase", prompt: "Passphrase", text: .constant(""), takesKeyboard: true) {})
        var has = try await hasTheKeys(window)
        XCTAssertTrue(has)
        for kind in ["the text", "the dots"] {
            // The eye is at the end of the field, which is at the top of the window.
            for event in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: event, location: NSPoint(x: 483, y: 283), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            }
            try await Task.sleep(for: .milliseconds(300))
            let isSecure = (window.firstResponder as? NSText)?.delegate is NSSecureTextField
            has = window.firstResponder is NSText
            XCTAssertTrue(has, "\(kind): \(String(describing: window.firstResponder.map { type(of: $0) }))")
            XCTAssertEqual(isSecure, kind == "the dots", kind)
        }
    }

    /// The OpenRouter key: its field waits for the keychain.
    func testAFieldTakesTheKeysWhenItIsReady() async throws {
        let later = Later()
        let window = open(Field(later: later))
        var has = try await hasTheKeys(window, within: .milliseconds(400))
        XCTAssertFalse(has)
        later.isReady = true
        has = try await hasTheKeys(window)
        XCTAssertTrue(has)
    }

    /// It asks for the keys once, in the first moments: then the person can leave the field.
    func testAFieldDoesNotTakeTheKeysBack() async throws {
        let later = Later()
        later.isReady = true
        let window = open(Field(later: later))
        var has = try await hasTheKeys(window)
        XCTAssertTrue(has)
        try await Task.sleep(for: .milliseconds(120))
        window.makeFirstResponder(nil)
        try await Task.sleep(for: .milliseconds(300))
        has = window.firstResponder is NSText
        XCTAssertFalse(has)
    }
}
