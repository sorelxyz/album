import AppKit
import RollCore
import RollEngine
import XCTest
@testable import Roll

/// The editor of the importer's one-by-one view, on `PreviewEngine`.
@MainActor
final class ImportPhotoEditorTests: XCTestCase {
    private let engine = PreviewEngine()
    private let card = PreviewEngine.cardID
    private let viewSize = CGSize(width: 900, height: 600)

    private func waitUntil(_ what: String, _ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timed out waiting for \(what)")
    }

    private func items() async throws -> (photos: [ReviewItem], video: ReviewItem?) {
        let all = try await engine.reviewItems(cardID: card)
        return (all.filter { $0.kind == .photo }, all.first { $0.kind == .video })
    }

    private func request(_ editor: ImportPhotoEditor, editing: Bool, zoomed: Bool = false, shown: Int = 2048) {
        var zoom = PhotoZoom(contentSize: CGSize(width: 6000, height: 4000), viewSize: viewSize, backingScale: 2)
        if zoomed { zoom.toggle(at: .zero) }
        editor.requestRender(editing: editing, zoom: zoom, viewSize: viewSize, backingScale: 2, shownLongEdge: shown)
    }

    func testAnEditIsSavedInTheSessionWhenThePhotoIsLeft() async throws {
        var edited: [String] = []
        let editor = ImportPhotoEditor(engine: engine, cardID: card) { edited.append($0) }
        let photos = try await items().photos
        editor.show(photos[0])
        try await waitUntil("the recipe") { editor.model?.isLoaded == true }
        editor.model?.set(\.light.exposure, to: 1)
        // At once, before the 400 ms wait of the save.
        editor.show(photos[1])
        await editor.flush()
        let saved = try await engine.reviewRecipe(cardID: card, itemID: photos[0].id)
        XCTAssertEqual(saved?.light.exposure, 1)
        XCTAssertEqual(edited, [photos[0].id])
        let other = try await engine.reviewRecipe(cardID: card, itemID: photos[1].id)
        XCTAssertNil(other)
        // Back to the photo: its edit is there.
        editor.show(photos[0])
        try await waitUntil("the edit again") { editor.model?.recipe.light.exposure == 1 }
    }

    /// Quit asks the environment for what is not saved yet.
    func testQuitWaitsForTheEditOfACardPhoto() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ImportPhotoEditorTests-\(UUID().uuidString)")
        let environment = AppEnvironment(
            engine: engine,
            paths: LibraryPaths(catalog: folder.appending(path: "catalog.sqlite"), thumbnails: folder.appending(path: "thumbs")))
        let editor = ImportPhotoEditor(engine: engine, cardID: card, unsavedEdits: environment.unsavedEdits) { _ in }
        let photo = try await items().photos[0]
        editor.show(photo)
        try await waitUntil("the recipe") { editor.model?.isLoaded == true }
        editor.model?.set(\.light.exposure, to: 1)
        let waits = QuitWaits(environment)
        XCTAssertTrue(waits.isNeeded)
        var isDone = false
        Task { await waits.run { isDone = true } }
        try await waitUntil("the end") { isDone }
        let saved = try await engine.reviewRecipe(cardID: card, itemID: photo.id)
        XCTAssertEqual(saved?.light.exposure, 1)
    }

    func testItRendersOnlyForTheEditorAndForAZoomPastThePreview() async throws {
        let editor = ImportPhotoEditor(engine: engine, cardID: card, settle: .milliseconds(1)) { _ in }
        editor.show(try await items().photos[0])
        try await waitUntil("the original") { if case .ready = editor.source { true } else { false } }
        try await waitUntil("the recipe") { editor.model?.isLoaded == true }
        XCTAssertEqual(editor.model?.canCrop, true)
        request(editor, editing: false)
        request(editor, editing: false, zoomed: true, shown: 6000)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertNil(editor.image, "the preview is enough")
        request(editor, editing: false, zoomed: true)
        try await waitUntil("a sharp render") { editor.image != nil }
        XCTAssertEqual(editor.image?.width, 2048, "all pixels of the preview engine's original")

        editor.model?.beginCrop()
        request(editor, editing: true)
        try await waitUntil("a whole-frame render") { editor.imageIsWholeFrame }
        editor.leave()
        XCTAssertNil(editor.image)
        XCTAssertNil(editor.model)
    }

    func testAVideoHasNoEditor() async throws {
        let video = try await items().video
        let editor = ImportPhotoEditor(engine: engine, cardID: card) { _ in }
        editor.show(try XCTUnwrap(video))
        XCTAssertNil(editor.model)
        let state = ImportReviewState(cardID: card)
        state.panelTab = .edit
        state.drawerOpen = true
        state.togglePanel(.details, model: nil)
        XCTAssertFalse(state.drawerOpen, "a video shows Details whatever the tab was; I closes it")
    }

    func testThePanelKeys() async throws {
        let editor = ImportPhotoEditor(engine: engine, cardID: card) { _ in }
        editor.show(try await items().photos[0])
        let model = try XCTUnwrap(editor.model)
        try await waitUntil("the recipe") { model.isLoaded }
        model.sourceSize = CGSize(width: 6000, height: 4000)
        let state = ImportReviewState(cardID: card)
        state.togglePanel(.edit, model: model)
        XCTAssertTrue(state.drawerOpen)
        XCTAssertEqual(state.panelTab, .edit)
        model.beginCrop()
        state.togglePanel(.details, model: model)
        XCTAssertTrue(state.drawerOpen)
        XCTAssertEqual(state.panelTab, .details)
        XCTAssertFalse(model.isCropping, "Details applies the crop")
        state.togglePanel(.details, model: model)
        XCTAssertFalse(state.drawerOpen)
    }

    func testAnEditLoadsTheThumbnailAgain() async throws {
        let thumbnails = ReviewThumbnails(engine: engine, cardID: card)
        let id = try await items().photos[0].id
        _ = await thumbnails.image(itemID: id, maxPixel: 256)
        XCTAssertNotNil(thumbnails.cachedImage(itemID: id, maxPixel: 256))
        thumbnails.itemWasEdited(id)
        XCTAssertNil(thumbnails.cachedImage(itemID: id, maxPixel: 256))
        XCTAssertEqual(thumbnails.revisions.counts[id], 1)
    }

    /// The whole view: the photo zooms, a video does not, and leaving the window saves.
    func testTheOneByOneViewUsesTheEditor() async throws {
        let all = try await engine.reviewItems(cardID: card)
        let selection = ImportSelection(items: all)
        let photo = try XCTUnwrap(selection.items.first { $0.kind == .photo })
        selection.show(photo.id)
        let keptBefore = selection.keep
        let state = ImportReviewState(cardID: card)
        let thumbnails = ReviewThumbnails(engine: engine, cardID: card)
        let editor = ImportPhotoEditor(engine: engine, cardID: card, settle: .milliseconds(1)) {
            thumbnails.itemWasEdited($0)
        }
        let page = OneByOneView(
            selection: selection, state: state, thumbnails: thumbnails, card: nil, editor: editor, importNow: {}, done: {})
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.titled], backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        window.contentView?.addSubview(page)
        page.frame = window.contentView?.bounds ?? .zero
        page.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(page.subviews.compactMap { $0 as? ZoomPhotoView }.first)
        try await waitUntil("the preview") { view.image != nil && editor.model?.isLoaded == true }
        XCTAssertTrue(view.zoomEnabled)

        state.togglePanel(.edit, model: editor.model)
        try await waitUntil("a live render") { editor.image != nil && view.image === editor.image }

        // A double-click on the photo, sent as the app gets it: below the SwiftUI controls the photo gets it.
        var doubleClicks = 0
        view.onDoubleClick = { doubleClicks += 1 }
        func doubleClick(_ point: CGPoint) throws {
            for (type, count) in [(NSEvent.EventType.leftMouseDown, 1), (.leftMouseUp, 1), (.leftMouseDown, 2), (.leftMouseUp, 2)] {
                NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: [], timestamp: 0,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)))
            }
        }
        page.layoutSubtreeIfNeeded()
        let onPhoto = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        try doubleClick(onPhoto)
        XCTAssertEqual(doubleClicks, 1)
        XCTAssertTrue(view.zoom.isFit, "it zooms no more")
        // Between the piles below the photo: nothing.
        try doubleClick(CGPoint(x: onPhoto.x, y: 20))
        XCTAssertEqual(doubleClicks, 1)

        // The panel closes in crop mode: the photo shows its crop, not the whole frame.
        editor.model?.beginCrop()
        XCTAssertEqual(editor.model?.isCropping, true)
        try await waitUntil("a whole-frame render") { editor.imageIsWholeFrame }
        XCTAssertFalse(view.zoomEnabled)
        state.togglePanel(.edit, model: editor.model)
        XCTAssertFalse(state.drawerOpen)
        try await waitUntil("the cropped render") { !editor.imageIsWholeFrame }

        editor.model?.set(\.light.exposure, to: 1)
        page.removeFromSuperview()
        await editor.flush()
        let saved = try await engine.reviewRecipe(cardID: card, itemID: photo.id)
        XCTAssertEqual(saved?.light.exposure, 1)
        XCTAssertEqual(selection.keep, keptBefore, "an edit keeps or skips nothing")
    }
}

/// An import never starts without an edit that the user made (known bug M1).
@MainActor
final class ImportStartTests: XCTestCase {
    private let engine = StubEngine()

    private let items = ["P1.RW2", "P2.RW2"].enumerated().map { index, name in
        ReviewItem(
            id: "DCIM/\(name)", fileName: name, kind: .photo, captureDate: Date(timeIntervalSince1970: Double(index)),
            byteSize: 10, alreadyBackedUp: false)
    }

    /// An editor on the first photo with an exposure of 1 that the engine refuses `failures` times.
    private func edited(failures: Int) async throws -> (ImportPhotoEditor, ImportSelection) {
        engine.state.withLock {
            $0.reviewRecipes = [:]
            $0.recipeFailures = failures
            $0.imports = []
        }
        let editor = ImportPhotoEditor(engine: engine, cardID: "card") { _ in }
        editor.show(items[0])
        let model = try XCTUnwrap(editor.model)
        for _ in 0..<500 where !model.isLoaded { try await Task.sleep(for: .milliseconds(2)) }
        model.set(\.light.exposure, to: 1)
        return (editor, ImportSelection(items: items))
    }

    private func run(
        _ editor: ImportPhotoEditor, _ selection: ImportSelection, without: Bool = false
    ) async -> ImportStart.Outcome {
        await ImportStart.run(
            engine: engine, cardID: "card", card: nil, selection: selection, editor: editor, withoutUnsavedEdits: without)
    }

    private var imports: Int { engine.state.withLock { $0.imports?.count ?? 0 } }
    private var saved: Double? { engine.state.withLock { $0.reviewRecipes?["DCIM/P1.RW2"]?.light.exposure } }

    func testTheImportStopsWhenAnEditIsNotSaved() async throws {
        let (editor, selection) = try await edited(failures: 100)
        let outcome = await run(editor, selection)
        XCTAssertEqual(outcome, .unsavedEdits(["P1.RW2"]))
        XCTAssertEqual(imports, 0, "nothing is imported without the edit")
        XCTAssertFalse(ImportTexts.unsavedEdits(["P1.RW2"]).isEmpty)

        // The photo keeps its edit, also after a look at another one.
        editor.show(items[1])
        editor.show(items[0])
        let model = try XCTUnwrap(editor.model)
        for _ in 0..<500 where !model.isLoaded { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertEqual(model.recipe.light.exposure, 1)

        // The engine works again: the next try imports with the edit.
        engine.state.withLock { $0.recipeFailures = 0 }
        guard case .started(let session) = await run(editor, selection) else { return XCTFail("not started") }
        XCTAssertEqual(session.keptCount, 2)
        XCTAssertEqual(saved, 1)
        XCTAssertEqual(imports, 1)
    }

    func testAFailedSaveIsTriedAgainBeforeTheImport() async throws {
        let (editor, selection) = try await edited(failures: 1)
        // The first save fails when the photo is left.
        editor.show(items[1])
        guard case .started = await run(editor, selection) else { return XCTFail("not started") }
        XCTAssertEqual(saved, 1)
        XCTAssertEqual(imports, 1)
    }

    func testAnUnsavedEditOfASkippedPhotoStopsNothing() async throws {
        let (editor, selection) = try await edited(failures: 100)
        selection.toggleKeep(items[0].id)
        guard case .started = await run(editor, selection) else { return XCTFail("not started") }
        XCTAssertEqual(engine.state.withLock { $0.imports?.first?.filter(\.keep).map(\.itemID) }, ["DCIM/P2.RW2"])
    }

    func testTheUserCanImportWithoutTheEdit() async throws {
        let (editor, selection) = try await edited(failures: 100)
        guard case .started = await run(editor, selection, without: true) else { return XCTFail("not started") }
        XCTAssertEqual(imports, 1)
        XCTAssertNil(saved)
    }

    func testARefusedImportSaysWhy() async throws {
        let (editor, selection) = try await edited(failures: 0)
        engine.state.withLock { $0.imports = nil }
        guard case .failed = await run(editor, selection) else { return XCTFail("started") }
    }
}
