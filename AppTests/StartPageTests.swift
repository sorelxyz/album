import RollEngine
import SwiftUI
import XCTest
@testable import Roll

/// The pages of the first run in a window that nobody sees.
@MainActor
final class StartPageTests: XCTestCase {
    private func window(_ view: some View) -> UnseenWindow {
        let window = UnseenWindow(size: CGSize(width: 900, height: 700))
        window.contentView = NSHostingView(rootView: view)
        window.orderBack(nil)
        return window
    }

    private struct TooLate: Error, CustomStringConvertible { var description: String }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        guard condition() else { throw TooLate(description: "timed out waiting for \(what)") }
    }

    private func pressReturn(in window: NSWindow) throws -> Bool {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        return window.performKeyEquivalent(with: event)
    }

    /// The black button of the footer gets the Return key only when its page wants that.
    func testReturnPressesTheBlackButtonOnlyWhereItMay() async throws {
        var presses: [Bool] = []
        for takesReturn in [true, false] {
            let page = StartPage(
                head: StartHead(title: "A page", line: []), page: 0,
                primary: StartButton(title: "Continue", takesReturn: takesReturn) { presses.append(takesReturn) }
            ) { _ in Color.clear }
            let window = window(page)
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(300))
            _ = try pressReturn(in: window)
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertEqual(presses, [true])
    }

    /// The whole first run with only the Return key: it ends at the six words, however often somebody presses it.
    func testReturnStopsAtTheSixWords() async throws {
        let engine = PreviewEngine()
        engine.simulateRecovery {
            $0.hasKeys = false
            $0.existing = ExistingKeys(found: [], unreachable: [])
        }
        engine.simulatePlaces([DestinationSettings(
            id: "hot", kind: .sftp, host: "nas.example.net", port: 22, username: "photos", path: "album",
            hostKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")], health: .onePlace)
        let app = AppEnvironment(engine: engine, mode: .inProcess)
        app.refreshSetup()
        try await waitUntil("the setup") { app.setup != nil }
        let window = window(FirstRunView(environment: app)), keys = app.keysSetup
        defer { window.close() }
        for _ in 0..<40 where keys.words.isEmpty {
            _ = try pressReturn(in: window)
            try await Task.sleep(for: .milliseconds(150))
        }
        let words = keys.words
        XCTAssertEqual(words.count, 6, "Return goes through the pages before")
        for _ in 0..<5 {
            _ = try pressReturn(in: window)
            try await Task.sleep(for: .milliseconds(150))
        }
        XCTAssertFalse(keys.holdsUnconfirmedKey || keys.working)
        XCTAssertEqual(keys.words, words)
    }

    /// The page of the settings goes away with the text that was typed in it.
    func testTheSettingsForgetAnOwnPassphrase() async throws {
        let suite = "roll.tests.\(UUID().uuidString)", defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let engine = StubEngine(), model = KeysSetupModel(defaults: defaults)
        engine.state.withLock { $0.setup = SetupState(hasKeys: false, destinations: []) }
        let window = window(KeysSetupView(model: model, engine: engine, bringBack: {}, finished: {}))
        defer { window.close() }
        try await waitUntil("the tiles") { model.words.count == 6 }
        model.useOwn()
        model.own = "my old one, 2019"
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(model.own, "my old one, 2019", "it stays while the page is open")
        window.contentView = NSView()
        try await waitUntil("the empty field") { model.own.isEmpty }
    }
}
