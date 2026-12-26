import AppKit
import RollCore
import RollEngine
import SQLite3
import SwiftUI
import XCTest
@testable import Roll

/// The photo page as a whole: the heart, the photo alone on black, and the row of a photo and its AI edits.
@MainActor
final class PhotoPageTests: XCTestCase {
    private var folder: URL!
    private var catalog: Catalog!
    private var engine: StubEngine!
    private var environment: AppEnvironment!
    private var window: NSWindow!
    private var controller: PhotoViewController!
    /// Two photos and a video, the newest first, and two AI edits of the first one.
    private var ids: [Int64] = []
    private var edits: [Int64] = []

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "PhotoPageTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "catalog.sqlite")
        catalog = try Catalog(path: url)
        for (index, name) in ["P1.JPG", "P2.JPG", "V3.MP4"].enumerated() {
            let asset = Asset(
                contentHash: "h\(index)", originalName: name, kind: index == 2 ? .video : .photo,
                captureDate: Date(timeIntervalSince1970: 1_700_000_000 - Double(index) * 100), byteSize: 1, pixelWidth: 6000,
                pixelHeight: 4000, remoteID: "r\(index)")
            ids.append(try XCTUnwrap(try catalog.insertAsset(asset, subjects: [], collections: []).id))
        }
        for prompt in ["make the tent red", "make it evening"] {
            var asset = Asset(
                contentHash: prompt, originalName: "P1 AI.JPG", kind: .photo, captureDate: Date(), byteSize: 1, pixelWidth: 3000,
                pixelHeight: 2000, remoteID: prompt)
            asset.aiPrompt = prompt
            edits.append(try XCTUnwrap(try catalog.insertAIEdit(asset, of: ids[0], subjects: []).id))
        }
        engine = StubEngine()
        environment = AppEnvironment(
            engine: engine, paths: LibraryPaths(catalog: url, thumbnails: folder.appending(path: "thumbs")))
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 720, height: 540), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        environment.shell.fullScreen.change = { _ in }
        environment.shell.fullScreen.patience = .seconds(60)
        environment.shell.fullScreen.attach(window)
    }

    override func tearDown() async throws {
        window.contentView = nil
        window.close()
        controller = nil
        try FileManager.default.removeItem(at: folder)
    }

    private func open(_ id: Int64) async throws {
        let controller = PhotoViewController(environment: environment, assetID: id, context: SearchQuery())
        controller.state.panel = PhotoPanel(defaults: nil)
        self.controller = controller
        window.contentView = controller.view
        try await shows(id)
    }

    private func shows(_ id: Int64) async throws {
        try await waitUntil("the photo") { self.controller.state.details?.asset.id == id }
        // The page makes the room for the row in the next turn.
        try await waitUntil("the room under the photo") { self.environment.shell.hasRowBelow == self.state.showsRow }
        window.layoutIfNeeded()
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < end else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private var state: PhotoViewState { controller.state }
    private var fullScreen: FullScreen { environment.shell.fullScreen }
    private var photoArea: CGRect { controller.imageView.frame }

    // MARK: Heart

    func testFMakesAFavouriteAtOnceAndTakesItAwayAgain() async throws {
        try await open(ids[0])
        XCTAssertTrue(controller.handle(.favourite))
        XCTAssertEqual(state.details?.asset.isFavourite, true, "the heart does not wait for the engine")
        XCTAssertTrue(controller.handle(.favourite))
        XCTAssertEqual(state.details?.asset.isFavourite, false)
        try await waitUntil("the engine") { self.engine.state.withLock { $0.libraryCalls.count } == 2 }
        XCTAssertEqual(
            engine.state.withLock { $0.libraryCalls }, ["favourite \(ids[0])", "no favourite \(ids[0])"], "in this order")
        XCTAssertNil(environment.toasts.current, "the heart in the bar says it")
    }

    func testAPhotoThatIsLoadedAgainKeepsTheHeartUntilTheCatalogHasIt() async {
        let (gate, open) = AsyncStream<Void>.makeStream()
        let heart = FavouriteHeart { _, _ in for await _ in gate { return } }
        var asset = Asset(
            contentHash: "a", originalName: "a.jpg", kind: .photo, captureDate: Date(), byteSize: 1, pixelWidth: 1, pixelHeight: 1,
            remoteID: "a")
        asset.id = 7
        heart.set(7, isFavourite: true)
        XCTAssertTrue(heart.updated(asset).isFavourite, "the catalog still says no")
        open.yield()
        await heart.work?.value
        XCTAssertFalse(heart.updated(asset).isFavourite, "now the catalog counts")
    }

    func testAHeartThatWasNotSavedGoesBackWithAMessage() async {
        struct Failure: Error {}
        let heart = FavouriteHeart { _, isFavourite in if isFavourite { throw Failure() } }
        var failed: [Int64] = []
        heart.onFailure = { id, _ in failed.append(id) }
        heart.set(7, isFavourite: true)
        heart.set(7, isFavourite: false)
        await heart.work?.value
        XCTAssertEqual(failed, [], "the user already took it back")
        heart.set(7, isFavourite: true)
        await heart.work?.value
        XCTAssertEqual(failed, [7])
    }

    func testTheHeartPopsOnlyWhenThisPhotoBecomesAFavourite() {
        let no = HeartButton.Heart(assetID: 1, isFavourite: false), yes = HeartButton.Heart(assetID: 1, isFavourite: true)
        XCTAssertTrue(yes.pops(after: no))
        XCTAssertFalse(no.pops(after: yes))
        XCTAssertFalse(yes.pops(after: HeartButton.Heart(assetID: 2, isFavourite: false)), "the next photo is one already")
    }

    // MARK: Alone on black

    func testAloneThePhotoHasTheWholeWindowAndThenItsOldPlace() async throws {
        try await open(ids[1])
        controller.state.press(.details)
        try await waitUntil("the panel") { self.photoArea.width < 500 }
        let before = photoArea
        fullScreen.doubleClick()
        try await waitUntil("black") { self.state.isAlone }
        window.layoutIfNeeded()
        XCTAssertEqual(photoArea, CGRect(x: 0, y: 0, width: 720, height: 540))
        XCTAssertNil(state.shownTab)
        XCTAssertTrue(controller.handle(.escape))
        try await waitUntil("the page") { !self.state.isAlone }
        window.layoutIfNeeded()
        XCTAssertEqual(photoArea, before)
        XCTAssertEqual(state.shownTab, .details, "the panel is open as before")
        XCTAssertEqual(environment.route, AppEnvironment(engine: StubEngine()).route, "Esc did not leave the photo")
    }

    func testAloneOnlyTheKeysWorkThatNeedNothingAroundThePhoto() async throws {
        try await open(ids[0])
        fullScreen.doubleClick()
        try await waitUntil("black") { self.state.isAlone }
        for key in [PhotoKeyView.Key.info, .edit, .crop, .ai] { XCTAssertTrue(controller.handle(key), "\(key): no sound") }
        XCTAssertNil(state.shownTab)
        XCTAssertFalse(state.edit?.isCropping ?? false)
        XCTAssertFalse(controller.ai.isOpen)
        let save = NSMenuItem(title: "", action: #selector((any SavesAsJPG).saveAsJPG(_:)), keyEquivalent: "")
        XCTAssertFalse(controller.validateMenuItem(save))

        XCTAssertTrue(controller.handle(.favourite))
        XCTAssertEqual(state.details?.asset.isFavourite, true)
        XCTAssertEqual(environment.toasts.current?.text, "Added to Favourites", "there is no heart to see it")

        XCTAssertTrue(controller.handle(.right))
        guard case .photo(let next, _) = environment.route else { return XCTFail("no step") }
        controller.show(assetID: next, context: SearchQuery())
        try await shows(next)
        XCTAssertTrue(state.isAlone, "the next photo is alone too")
        fullScreen.back()
        try await waitUntil("the page") { !self.state.isAlone }
        XCTAssertNil(state.shownTab, "no key waited for the page")
    }

    func testLeavingThePageEndsIt() async throws {
        try await open(ids[0])
        fullScreen.doubleClick()
        try await waitUntil("black") { self.state.isAlone }
        window.contentView = NSView()
        XCTAssertFalse(fullScreen.isAlone)
        XCTAssertFalse(environment.shell.hasRowBelow)
    }

    // MARK: Row

    func testTheRowIsThereForAPhotoWithAIEditsAndForAnAIEdit() async throws {
        try await open(ids[0])
        XCTAssertTrue(state.showsRow)
        XCTAssertEqual(state.details?.family.map(\.id), [ids[0]] + edits)
        XCTAssertEqual(state.details?.family.map(\.prompt), [nil, "make the tent red", "make it evening"])
        XCTAssertNil(state.details?.originalID)
        XCTAssertTrue(environment.shell.hasRowBelow, "a message lies above it")
        let withRow = photoArea

        controller.state.press(.edit)
        try await waitUntil("Edit") { !self.state.showsRow }
        controller.state.press(.edit)

        controller.show(assetID: edits[1], context: SearchQuery())
        try await shows(edits[1])
        XCTAssertTrue(state.showsRow)
        XCTAssertEqual(state.details?.originalID, ids[0])
        XCTAssertEqual(photoArea, withRow, "nothing jumps from one to the other")

        controller.show(assetID: ids[1], context: SearchQuery())
        try await shows(ids[1])
        try await waitUntil("the room of the row") { self.photoArea.height > withRow.height }
        XCTAssertFalse(state.showsRow)
        XCTAssertFalse(environment.shell.hasRowBelow)
    }

    func testAnAIEditWithoutItsOriginalHasNoRowAndNoWayThere() async throws {
        // The engine deletes; the app has no call for it.
        var file: OpaquePointer?
        XCTAssertEqual(sqlite3_open(folder.appending(path: "catalog.sqlite").path, &file), SQLITE_OK)
        XCTAssertEqual(
            sqlite3_exec(file, "UPDATE asset SET deletedAt = '2026-12-01' WHERE id IN (\(ids[0]), \(edits[0]))", nil, nil, nil), SQLITE_OK)
        sqlite3_close(file)
        try await open(edits[1])
        XCTAssertFalse(state.showsRow)
        XCTAssertNil(state.details?.originalID)
    }

    // MARK: Location

    /// Clicks on the letters of the location of a video, until its field is there. It gives the field the keys: a window that
    /// nobody sees does not do that by itself.
    private func openLocation(in panel: NSView, of window: NSWindow) async throws -> NSTextView {
        func field(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            return view.subviews.lazy.compactMap { field(in: $0) }.first
        }
        for y in stride(from: 252.0, to: 290, by: 6) where field(in: panel) == nil {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: panel.convert(CGPoint(x: 62, y: panel.isFlipped ? y : panel.bounds.height - y), to: nil),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            }
            try await Task.sleep(for: .milliseconds(80))
        }
        XCTAssertTrue(window.makeFirstResponder(try XCTUnwrap(field(in: panel), "the field")))
        return try XCTUnwrap(window.firstResponder as? NSTextView)
    }

    /// The page is open with its details. Types into the location, and leaves the rest to the test.
    private func type(_ place: String, on page: PhotoViewController, in window: NSWindow) async throws {
        page.state.panel = PhotoPanel(defaults: nil)
        page.state.press(.details)
        let panel = try XCTUnwrap(page.panelHost)
        try await waitUntil("the details") { !panel.isHidden && page.state.drawer != nil }
        window.layoutIfNeeded()
        let editor = try await openLocation(in: panel, of: window)
        editor.insertText(place, replacementRange: NSRange(location: 0, length: 0))
        // A click on Back is another event than the last letter.
        try await Task.sleep(for: .milliseconds(20))
    }

    private var locations: [String] { engine.state.withLock { $0.libraryCalls.filter { $0.hasPrefix("location") } } }

    /// Back at once after the last letter, in the whole window. Opened again, the photo has its location.
    func testATypedLocationIsSavedByTheWayBack() async throws {
        let main = MainWindowController(environment: environment)
        environment.showsFirstRun = false
        let window = try XCTUnwrap(main.window as? MainWindow)
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        defer { window.close() }
        func page() -> PhotoViewController? {
            window.contentView?.subviews.lazy.compactMap { $0.nextResponder as? PhotoViewController }.first
        }
        paste()
        environment.openPhoto(ids[2], context: SearchQuery())
        try await waitUntil("the page") { page()?.state.details?.asset.id == self.ids[2] }
        try await type("Sinaia", on: XCTUnwrap(page()), in: window)

        // ⌘Z is about the letters, also when none are left: the paste in the library stays.
        for _ in 0..<3 { NSApp.sendAction(Selector(("undo:")), to: window, from: nil) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual((window.firstResponder as? NSTextView)?.string, "")
        XCTAssertEqual(engine.state.withLock { $0.savedEdits }, [])
        XCTAssertTrue(environment.pastes.canUndo)

        (window.firstResponder as? NSTextView)?.insertText("Rome", replacementRange: NSRange(location: 0, length: 0))
        try await Task.sleep(for: .milliseconds(20))
        environment.closePhoto()
        try await waitUntil("the library") { page() == nil }
        try await waitUntil("the save") { self.locations == ["location \(self.ids[2]): Rome"] }
        try await waitUntil("the end of the paste") { !self.environment.pastes.canUndo }
    }

    /// The field says what was typed when it goes away, and that can be after its page.
    func testATypedLocationIsSavedWithoutItsPage() async throws {
        try await open(ids[2])
        try await type("Sinaia", on: controller, in: window)
        weak var page = controller
        controller = nil
        XCTAssertNil(page)
        window.contentView = nil
        try await waitUntil("the save") { self.locations == ["location \(self.ids[2]): Sinaia"] }
    }

    // MARK: The pastes in the library

    /// A paste on the first photo that ⌘Z can take back in the library.
    private func paste() {
        var brighter = EditRecipe()
        brighter.light.exposure = 1
        environment.pastes.add(
            PasteHistory.Paste(
                before: [SavedEdit(assetID: ids[0], recipe: EditRecipe())],
                after: [SavedEdit(assetID: ids[0], recipe: brighter)]),
            words: "Edit pasted on 1 photo")
        environment.toasts.dismiss()
        XCTAssertTrue(environment.pastes.canUndo)
    }

    /// ⌘Z in the library does not reach past what the user did here. (The location: `testATypedLocationIsSavedByTheWayBack`.)
    func testTheHeartAndAnEditEndTheStepsOfThePastes() async throws {
        try await open(ids[1])
        try await waitUntil("the edit") { self.controller.openEdit?.isLoaded == true }
        paste()
        XCTAssertTrue(controller.handle(.favourite))
        try await waitUntil("the heart") { !self.environment.pastes.canUndo }
        paste()
        controller.openEdit?.set(\.light.exposure, to: 2)
        XCTAssertFalse(environment.pastes.canUndo)
    }

    // MARK: Geometry

    func testTheRoomOfThePhoto() {
        XCTAssertEqual(PhotoScreen.room(isAlone: true, tab: .details, hasRow: true), SwiftUI.EdgeInsets(), "all of it")
        XCTAssertEqual(PhotoScreen.room(), PhotoScreen.margins)
        let row = PhotoScreen.room(hasRow: true)
        XCTAssertEqual(row.bottom, PhotoScreen.margins.bottom + FamilyRow.height + PhotoScreen.rowBottom)
        XCTAssertEqual(PhotoScreen.room(tab: .edit, hasRow: true).bottom, AIScreenLayout.roomForPageBox, "the box, not the row")
        for size in [CGSize(width: 720, height: 540), CGSize(width: 1400, height: 900), CGSize(width: 2560, height: 1440)] {
            for tab in [nil, PhotoPanelTab.details] {
                let room = PhotoScreen.room(tab: tab, hasRow: true)
                let width = size.width - room.leading - room.trailing
                let height = size.height - Theme.topBarHeight - room.top - room.bottom
                XCTAssertGreaterThan(width, 300, "\(size)")
                XCTAssertGreaterThan(height, size.height * 0.6, "\(size): the photo stays the largest thing")
            }
        }
    }
}
