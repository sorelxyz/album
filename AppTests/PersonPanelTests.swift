import AppKit
import RollCore
import SwiftUI
import XCTest
@testable import Roll

/// The fields for names: the panel over the window, the field under a face, and the album list. Each takes the keys at
/// once, and Return never joins two people by accident.
@MainActor
final class PersonPanelTests: XCTestCase {
    private final class FocusView: NSView {
        override var acceptsFirstResponder: Bool { true }
    }

    private struct Page: View {
        var text: String?
        var body: some View {
            Color.clear.windowPanel(text) { Text($0) }
        }
    }

    private var window: NSWindow!
    private var grid: FocusView!

    override func setUp() async throws {
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        grid = FocusView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        window.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        window.contentView?.addSubview(grid)
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<400 where !condition() {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(condition(), what)
    }

    func testThePanelCoversTheWindowAndGivesTheFocusBack() async throws {
        let content = try XCTUnwrap(window.contentView)
        let page = NSHostingView(rootView: Page())
        page.frame = NSRect(x: 100, y: 0, width: 200, height: 200)
        content.addSubview(page)
        window.makeFirstResponder(grid)
        XCTAssertEqual(content.subviews.count, 2)

        page.rootView = Page(text: "Nora")
        try await waitUntil("the panel opens") { content.subviews.count == 3 }
        XCTAssertEqual(content.subviews.last?.frame, content.bounds)
        window.makeFirstResponder(nil)

        page.rootView = Page()
        try await waitUntil("the panel closes") { content.subviews.count == 2 }
        XCTAssertTrue(window.firstResponder === grid)

        page.rootView = Page(text: "Nora")
        try await waitUntil("the panel opens again") { content.subviews.count == 3 }
        page.removeFromSuperview()
        XCTAssertEqual(content.subviews, [grid], "the panel leaves with its page")
    }

    // MARK: Keys

    private func person(_ id: Int64, _ name: String?) -> Person {
        Person(summary: PersonSummary(id: id, name: name, count: 5, coverAssetID: nil))
    }

    /// Opens the panel and returns what the user chose; nil in the array is "closed".
    private func open(_ kind: PersonPrompt.Kind, _ id: Int64) async throws -> () -> [PersonChoice?] {
        final class Log { var choices: [PersonChoice?] = [] }
        let log = Log()
        let people = [person(1, "Milo"), person(2, "Nora"), person(3, nil)]
        let panel = PersonPanel(
            environment: AppEnvironment(engine: StubEngine()),
            prompt: PersonPrompt(kind: kind, person: people[Int(id) - 1]), people: people,
            choose: { log.choices.append($0) }, close: { log.choices.append(nil) })
        let host = NSHostingView(rootView: panel)
        host.frame = window.contentView!.bounds
        window.contentView?.addSubview(host)
        try await waitUntil("the field has the focus") { window.firstResponder is NSText }
        return { log.choices }
    }

    private func press(_ characters: String, code: UInt16) async throws {
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        window.sendEvent(event)
        try await Task.sleep(for: .milliseconds(60))
    }

    private func type(_ text: String) async throws {
        let editor = try XCTUnwrap(window.firstResponder as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
        try await Task.sleep(for: .milliseconds(60))
    }

    func testReturnSavesTheTypedName() async throws {
        let choices = try await open(.name, 3)
        try await type("No")
        try await press("\r", code: 36)
        XCTAssertEqual(choices(), [.save("No")], "not a join with Nora")
    }

    func testAnArrowTakesTheOtherPerson() async throws {
        let choices = try await open(.name, 3)
        try await type("No")
        try await press("\u{F701}", code: 125)
        try await press("\r", code: 36)
        XCTAssertEqual(choices(), [.join(person(2, "Nora"))])
    }

    func testReturnAloneJoinsNobody() async throws {
        let choices = try await open(.join, 1)
        try await press("\r", code: 36)
        XCTAssertEqual(choices(), [])
        try await type("no")
        try await press("\r", code: 36)
        XCTAssertEqual(choices(), [.join(person(2, "Nora"))])
    }

    // MARK: The field under a face

    private struct Faces: View {
        var people: [Person]
        var choose: (PersonChoice, Person) -> Void
        @State var editing: Int64?
        @State private var prompt: PersonPrompt?

        var body: some View {
            UnnamedFaces(
                environment: AppEnvironment(engine: StubEngine()), people: people.filter { $0.name == nil }, everyone: people,
                width: 600, alwaysAll: false, editing: $editing, prompt: $prompt, choose: choose, ignore: { _ in }, reveal: { _ in })
        }
    }

    private func openField() async throws -> () -> [PersonChoice] {
        final class Log { var choices: [PersonChoice] = [] }
        let log = Log()
        let host = NSHostingView(rootView: Faces(
            people: [person(1, "Milo"), person(2, "Nora"), person(3, nil)], choose: { choice, _ in log.choices.append(choice) },
            editing: 3))
        host.frame = window.contentView!.bounds
        window.contentView?.addSubview(host)
        try await waitUntil("the field has the focus") { window.firstResponder is NSText }
        return { log.choices }
    }

    func testReturnUnderAFaceSavesTheTypedNameOnce() async throws {
        let choices = try await openField()
        try await type("No")
        try await press("\r", code: 36)
        XCTAssertEqual(choices(), [.save("No")])
        XCTAssertFalse(window.firstResponder is NSText, "the field is closed")
    }

    func testAnArrowUnderAFaceTakesAName() async throws {
        let choices = try await openField()
        try await type("No")
        try await press("\u{F701}", code: 125)
        try await press("\r", code: 36)
        XCTAssertEqual(choices(), [.join(person(2, "Nora"))])
    }

    /// "Nora" can be the start of "Norah": only Return or a click joins two people.
    func testAClickElsewhereSavesOnlyAFreeName() async throws {
        var choices = try await openField()
        try await type("Nora")
        window.makeFirstResponder(nil)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(choices(), [])

        choices = try await openField()
        try await type("Norah")
        window.makeFirstResponder(nil)
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(choices(), [.save("Norah")])
    }

    func testEscapeUnderAFaceSavesNothing() async throws {
        let choices = try await openField()
        try await type("No")
        try await press("\u{1B}", code: 53)
        XCTAssertEqual(choices(), [])
        XCTAssertFalse(window.firstResponder is NSText, "the field is closed")
    }

    // MARK: The album list

    func testTheAlbumListTakesTheKeysWhenItHasAlbums() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "album-list-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let paths = LibraryPaths(catalog: folder.appending(path: "catalog.sqlite"), thumbnails: folder.appending(path: "thumbs"))
        let catalog = try Catalog(path: paths.catalog)
        for name in ["Dogs", "Sea trip"] { try catalog.addAssets([], toCollection: name) }
        let environment = AppEnvironment(engine: StubEngine(), paths: paths)
        environment.refreshAlbums()
        try await waitUntil("the albums load") { environment.albums.count == 2 }

        let host = NSHostingView(rootView: AlbumList(environment: environment, prompt: AlbumPrompt(assetIDs: [1])))
        host.frame = window.contentView!.bounds
        window.contentView?.addSubview(host)
        try await waitUntil("the field has the focus") { window.firstResponder is NSText }
    }
}
