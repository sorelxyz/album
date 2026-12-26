import AppKit
import RollEngine
import SwiftUI
import XCTest
@testable import Roll

/// The question before a backup place goes that has the only readable copy of some originals.
@MainActor
final class PlaceChangeTests: XCTestCase {
    private let old = DestinationSettings(id: "hot", kind: .sftp, host: "old.example.test", port: 22, username: "u", path: "roll")
    private let reason = EngineError.originalsOnlyThere(count: 1240, place: "Cloud copy 1")
    private let sentence = "\(1240.formatted()) originals are only in Cloud copy 1. Album brings them back to this Mac first. "
        + "Wait until they are here, then change the place."

    /// A form with another host and a typed password, and an engine that refuses it.
    private func refused() async throws -> (DestinationForm, StubEngine) {
        let engine = StubEngine(), form = DestinationForm.hot(old)
        engine.state.withLock { $0.saveFailure = reason }
        form.host = "new.example.test"
        form.secret = "pw"
        form.test(engine: engine)
        try await waitUntil("the answer") { form.phase != .working }
        return (form, engine)
    }

    func testTheUserKeepsThePlace() async throws {
        let (form, engine) = try await refused()
        XCTAssertEqual(form.question?.reason, sentence)
        XCTAssertEqual(form.phase, .idle, "the question says it, not the form too")
        XCTAssertTrue(form.isChanged, "the typed text stays until the answer")
        form.keepPlace(saved: old)
        XCTAssertNil(form.question)
        XCTAssertEqual(form.host, "old.example.test")
        XCTAssertEqual(form.secret, "")
        XCTAssertFalse(form.isChanged)
        XCTAssertEqual(engine.state.withLock { $0.savedAnyway }, [false])
        XCTAssertTrue(engine.state.withLock { $0.saved.isEmpty })
    }

    /// Only this answer passes the word to the engine, with the password that the user typed. Then the usual test runs.
    func testTheUserChangesItAnyway() async throws {
        let (form, engine) = try await refused()
        form.changeAnyway(engine: engine)
        try await waitUntil("the test") { form.phase == .connected(message: "Connected.", fingerprint: nil) }
        XCTAssertNil(form.question)
        XCTAssertEqual(engine.state.withLock { $0.savedAnyway }, [false, true])
        let saved = try XCTUnwrap(engine.state.withLock { $0.saved.first })
        XCTAssertEqual(saved.0.host, "new.example.test")
        XCTAssertEqual(saved.1, "pw")
        // The word counts once.
        engine.state.withLock { $0.saveFailure = nil }
        form.host = "third.example.test"
        form.test(engine: engine)
        try await waitUntil("the next save") { engine.state.withLock { $0.savedAnyway.count } == 3 }
        XCTAssertEqual(engine.state.withLock { $0.savedAnyway.last }, false)
    }

    func testAnotherProblemIsNoQuestion() async throws {
        let engine = StubEngine(), form = DestinationForm.hot(old)
        engine.state.withLock { $0.saveFailure = EngineError.invalidDestination("No.") }
        form.host = "new.example.test"
        form.test(engine: engine)
        try await waitUntil("the answer") { form.phase != .working }
        XCTAssertNil(form.question)
        XCTAssertEqual(form.phase, .failed(EngineError.invalidDestination("No.").localizedDescription))
    }

    /// The real alert: the Return key keeps the place.
    func testTheReturnKeyKeepsThePlace() async throws {
        let (form, engine) = try await refused()
        let window = UnseenWindow(size: CGSize(width: 700, height: 700))
        window.contentView = NSHostingView(
            rootView: DestinationsView(hot: form, cold: .cold(), environment: AppEnvironment(engine: engine), foldsSaved: true))
        window.orderBack(nil)
        defer { window.close() }
        try await waitUntil("the question") { window.attachedSheet != nil }
        XCTAssertEqual(window.attachedSheet?.alphaValue, 0, "nobody sees it")
        let sheet = window.attachedSheet?.contentView
        try await waitUntil("its buttons") { self.views(NSButton.self, in: sheet).contains { $0.title == "Keep the place" } }
        let buttons = views(NSButton.self, in: sheet)
        let keep = try XCTUnwrap(buttons.first { $0.title == "Keep the place" })
        let change = try XCTUnwrap(buttons.first { $0.title == "Change anyway" })
        // SwiftUI gives it the key a moment after it made the button.
        try await waitUntil("the Return key") { keep.keyEquivalent == "\r" }
        XCTAssertNotEqual(change.keyEquivalent, "\r")
        XCTAssertTrue(change.hasDestructiveAction)
        XCTAssertTrue(views(NSTextField.self, in: sheet).contains { $0.stringValue.hasPrefix(sentence) })
        XCTAssertEqual(window.attachedSheet?.alphaValue, 0, "still")
        keep.performClick(nil)
        try await waitUntil("the saved place") { form.question == nil && form.host == "old.example.test" }
        try await waitUntil("the end of the question") { window.attachedSheet == nil }
        XCTAssertEqual(engine.state.withLock { $0.savedAnyway }, [false])
    }

    private func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        view.map { ($0 as? V).map { [$0] } ?? $0.subviews.flatMap { views(type, in: $0) } } ?? []
    }

    private struct TooLate: Error, CustomStringConvertible { var description: String }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        guard condition() else { throw TooLate(description: "timed out waiting for \(what)") }
    }
}
