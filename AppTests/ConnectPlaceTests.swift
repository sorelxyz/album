import AppKit
import RollEngine
import SwiftUI
import XCTest
@testable import Roll

/// The way to a new backup place: the cards, the provider, the fields, the test, and "Connected".
@MainActor
final class ConnectPlaceTests: XCTestCase {
    private let saved = DestinationSettings(id: "hot", kind: .sftp, host: "old.example.test", port: 22, username: "u", path: "roll")

    // MARK: The steps

    func testTheCardsComeFirst() {
        XCTAssertEqual(ConnectFlow().step(nil, .hot()), .cards)
    }

    func testACardMakesTheFormOfItsKind() {
        let form = DestinationForm.cold(), flow = ConnectFlow()
        for (choice, kind) in [(PlaceChoice.drive, DestinationKind.local), (.server, .sftp), (.storage, .s3)] {
            flow.begin(choice, form)
            XCTAssertEqual(form.kind, kind)
            XCTAssertEqual(PlaceChoice(kind), choice)
        }
    }

    /// Another card and back again: the typed text is still there.
    func testTheTypedTextStays() {
        let form = DestinationForm.hot(), flow = ConnectFlow()
        flow.begin(.server, form)
        form.host = "nas.example.test"
        flow.begin(.storage, form)
        flow.begin(.server, form)
        XCTAssertEqual(form.host, "nas.example.test")
    }

    func testCloudStorageAsksForTheProviderFirst() {
        let form = DestinationForm.cold(), flow = ConnectFlow()
        flow.begin(.storage, form)
        XCTAssertEqual(flow.step(.storage, form), .provider)
        XCTAssertNil(flow.provider(form), "no provider looks chosen before the person chose")
        flow.choose(.aws, form)
        XCTAssertEqual(form.provider, .aws)
        XCTAssertEqual(flow.step(.storage, form), .fields)
        XCTAssertEqual(flow.provider(form), .aws)
        // Another visit: what is typed or saved says it.
        form.bucket = "photos"
        XCTAssertEqual(ConnectFlow().step(.storage, form), .fields)
        for choice in [PlaceChoice.drive, .server] { XCTAssertEqual(ConnectFlow().step(choice, .hot()), .fields) }
    }

    /// Each provider has steps of its own, and a Mac that only looks for a library gets no advice to make a new place.
    func testTheHowTo() {
        var seen: Set<[String]> = []
        for readsOnly in [false, true] {
            for choice in [PlaceChoice.drive, .server] {
                seen.insert(ConnectTexts.steps(choice, .ovh, readsOnly: readsOnly))
            }
        }
        for provider in DestinationForm.Provider.allCases {
            seen.insert(ConnectTexts.steps(.storage, provider, readsOnly: false))
            XCTAssertEqual(ConnectTexts.steps(.storage, provider, readsOnly: true), ConnectTexts.steps(.storage, .ovh, readsOnly: true))
        }
        seen.insert(ConnectTexts.steps(.storage, .ovh, readsOnly: true))
        XCTAssertEqual(seen.count, 8)
        for steps in seen { XCTAssertEqual(steps.count, 3) }
    }

    // MARK: The real view

    func testAPlaceThatWorksIsConnected() async throws {
        let (form, engine, calls, window) = show(.server)
        defer { window.close() }
        type(in: form)
        engine.state.withLock { $0.testResult = DestinationTestResult(ok: true, message: "Connected.", hostKeyFingerprint: "SHA256:x") }
        form.test(engine: engine)
        try await waitUntil("the end") { calls.count == 1 }
        XCTAssertEqual(engine.state.withLock { $0.savedAnyway }, [false])
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(calls.count, 1, "once")
    }

    /// The place is saved before its test, and "saved" is not "connected".
    func testAPlaceThatFailsIsNotConnected() async throws {
        let (form, engine, calls, window) = show(.server)
        defer { window.close() }
        type(in: form)
        engine.state.withLock { $0.testResult = DestinationTestResult(ok: false, message: "The password is wrong.") }
        form.test(engine: engine)
        try await waitUntil("the answer") { form.phase == .failed("The password is wrong.") }
        XCTAssertTrue(form.isSaved)
        try await settle()
        XCTAssertEqual(calls.count, 0)
    }

    func testAServerIsConnectedOnlyAfterItsKeyIsTrusted() async throws {
        let (form, engine, calls, window) = show(.server)
        defer { window.close() }
        type(in: form)
        engine.state.withLock {
            $0.testResult = DestinationTestResult(
                ok: false, message: "Check the key.", hostKeyFingerprint: "SHA256:x", presentedHostKey: "ssh-ed25519 AAAA")
        }
        form.test(engine: engine)
        try await waitUntil("the key") { form.needsTrust }
        try await settle()
        XCTAssertEqual(calls.count, 0)
        engine.state.withLock { $0.testResult = DestinationTestResult(ok: true, message: "Connected.", hostKeyFingerprint: "SHA256:x") }
        form.trust(engine: engine)
        try await waitUntil("the end") { calls.count == 1 }
        XCTAssertEqual(engine.state.withLock { $0.saved.last?.0.hostKey }, "ssh-ed25519 AAAA")
    }

    /// Originals are only in the old place: the same question as with "Change", and nothing counts as connected.
    func testTheQuestionBeforeAPlaceGoes() async throws {
        let (form, engine, calls, window) = show(.server, form: .hot(saved))
        defer { window.close() }
        engine.state.withLock { $0.saveFailure = EngineError.originalsOnlyThere(count: 12, place: "Cloud copy 1") }
        form.host = "new.example.test"
        form.secret = "pw"
        form.test(engine: engine)
        try await waitUntil("the question") { window.attachedSheet != nil }
        try await waitUntil("its buttons") { self.button("Keep the place", in: window.attachedSheet) != nil }
        // SwiftUI gives the button its key after the button is there.
        try await waitUntil("its key, Return") { self.button("Keep the place", in: window.attachedSheet)?.keyEquivalent == "\r" }
        button("Keep the place", in: window.attachedSheet)?.performClick(nil)
        try await waitUntil("the saved place") { form.question == nil && form.host == "old.example.test" }
        XCTAssertEqual(engine.state.withLock { $0.savedAnyway }, [false])
        XCTAssertTrue(engine.state.withLock { $0.saved.isEmpty })
        XCTAssertEqual(calls.count, 0)
    }

    /// There is something to read or to turn on: the person goes on, not the clock.
    func testAnAnswerWithAHintWaitsForThePerson() async throws {
        let (form, engine, calls, window) = show(.server)
        defer { window.close() }
        type(in: form)
        engine.state.withLock {
            $0.testResult = DestinationTestResult(ok: true, message: "Connected.", hostKeyFingerprint: "SHA256:x", suggestsReading: true)
        }
        form.test(engine: engine)
        try await waitUntil("the answer") { form.suggestsReading }
        try await settle()
        XCTAssertEqual(calls.count, 0)
        XCTAssertTrue(form.isConnected)
        XCTAssertFalse(form.isConnectedWithoutHint)
    }

    /// Back in the first run: a test from before does not push the person forward again.
    func testATestFromBeforeDoesNotCount() async throws {
        let form = DestinationForm.hot(saved)
        form.phase = .connected(message: "Connected.", fingerprint: "SHA256:x")
        let (_, _, calls, window) = show(.server, form: form)
        defer { window.close() }
        try await settle()
        XCTAssertEqual(calls.count, 0)
    }

    /// The first run and the recovery have their own black button: another one would do nothing. And what is typed after the test is
    /// not the place that was tested.
    func testContinueIsThereOnlyWhenItGoesOn() {
        let form = DestinationForm.hot(saved), environment = AppEnvironment(engine: StubEngine())
        func offers(_ connected: (() -> Void)?) -> Bool {
            ConnectPlaceView(form: form, environment: environment, choice: .constant(.server), connected: connected).offersContinue
        }
        XCTAssertFalse(offers {})
        form.phase = .connected(message: "Connected.", fingerprint: "SHA256:x")
        XCTAssertTrue(offers {})
        XCTAssertFalse(offers(nil))
        form.host = "new.example.test"
        XCTAssertFalse(offers {})
        form.host = "old.example.test"
        XCTAssertTrue(offers {})
    }

    /// The person left while the test ran, and took another card: the answer is about the place that is tested.
    func testAPageShowsTheKindThatIsTested() async throws {
        let form = DestinationForm.hot(), page = Page(choice: .drive), window = UnseenWindow(size: CGSize(width: 700, height: 700))
        defer { window.close() }
        type(in: form)
        form.phase = .working
        window.contentView = NSHostingView(rootView: ConnectPlaceView(
            form: form, environment: AppEnvironment(engine: StubEngine()),
            choice: Binding(get: { page.choice }, set: { page.choice = $0 })))
        window.orderBack(nil)
        try await waitUntil("its page") { page.choice == .server }
        XCTAssertEqual(form.phase, .working)
        XCTAssertEqual(form.host, "nas.example.test")
    }

    // MARK: Helpers

    @MainActor private final class Page {
        var choice: PlaceChoice?
        init(choice: PlaceChoice?) { self.choice = choice }
    }

    @MainActor private final class Calls { var count = 0 }

    private func show(_ choice: PlaceChoice, form: DestinationForm = .hot()) -> (DestinationForm, StubEngine, Calls, NSWindow) {
        let engine = StubEngine(), calls = Calls()
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 700, height: 700), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = NSHostingView(rootView: ConnectPlaceView(
            form: form, environment: AppEnvironment(engine: engine), choice: .constant(choice)) { calls.count += 1 })
        window.orderBack(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        return (form, engine, calls, window)
    }

    private func type(in form: DestinationForm) { (form.host, form.username, form.secret) = ("nas.example.test", "u", "pw") }

    /// Longer than "Connected" stays.
    private func settle() async throws { try await Task.sleep(for: .seconds(ConnectPlaceView.connectedStays + 0.4)) }

    private func button(_ title: String, in window: NSWindow?) -> NSButton? {
        func buttons(_ view: NSView) -> [NSButton] { (view as? NSButton).map { [$0] } ?? view.subviews.flatMap(buttons) }
        return window?.contentView.map(buttons)?.first { $0.title == title }
    }

    private struct TooLate: Error, CustomStringConvertible { var description: String }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        guard condition() else { throw TooLate(description: "timed out waiting for \(what)") }
    }
}
