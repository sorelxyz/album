import AppKit
import RollCore
import RollEngine
import SwiftUI
import XCTest
@testable import Roll

/// The one-by-one view and a photo of a card alone on black, with events that go through the app.
@MainActor
final class ImportAloneTests: XCTestCase {
    private let environment = AppEnvironment(engine: PreviewEngine())
    private var window: NSWindow!
    private var controller: ImportReviewController!
    private var page: OneByOneView!
    private var photo: ZoomPhotoView!
    private var fullScreen: FullScreen { environment.shell.fullScreen }
    private var selection: ImportSelection { controller.state.selection! }

    override func setUp() async throws {
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 720, height: 540), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        fullScreen.change = { _ in }
        fullScreen.patience = .seconds(60)
        fullScreen.attach(window)
        controller = ImportReviewController(environment: environment, cardID: PreviewEngine.cardID)
        window.contentView = controller.view
        try await waitUntil("the files") { self.find(OneByOneView.self, in: self.controller.view) != nil }
        page = find(OneByOneView.self, in: controller.view)
        photo = find(ZoomPhotoView.self, in: page)
        try await waitUntil("the photo") { self.photo.image != nil }
    }

    override func tearDown() async throws {
        window.contentView = nil
        window.close()
        (controller, page, photo) = (nil, nil, nil)
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        view as? T ?? view.subviews.lazy.compactMap { self.find(type, in: $0) }.first
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < end else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(10))
        }
        controller?.view.layoutSubtreeIfNeeded()
    }

    private func click(_ type: NSEvent.EventType, x: CGFloat, y: CGFloat, count: Int) throws {
        NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: NSPoint(x: x, y: 540 - y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1)))
    }

    private func press(_ characters: String, keyCode: UInt16) throws {
        NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: keyCode)))
    }

    private func photoInWindow() -> CGRect { photo.convert(photo.bounds, to: nil) }

    func testADoubleClickShowsThePhotoAloneAndEscGoesBack() async throws {
        let before = photoInWindow()
        for count in 1...2 {
            try click(.leftMouseDown, x: 360, y: 220, count: count)
            try click(.leftMouseUp, x: 360, y: 220, count: count)
        }
        XCTAssertTrue(fullScreen.isAlone)
        try await waitUntil("black") { self.page.isAlone }
        XCTAssertEqual(photoInWindow(), CGRect(x: 0, y: 0, width: 720, height: 540))
        XCTAssertEqual(find(NSHostingView<ImportTopBar>.self, in: controller.view)?.isHidden, true)
        try press("\u{1B}", keyCode: 53)
        try await waitUntil("the page") { !self.page.isAlone }
        XCTAssertEqual(photoInWindow(), before)
        XCTAssertEqual(find(NSHostingView<ImportTopBar>.self, in: controller.view)?.isHidden, false)
    }

    func testAloneTheUserOnlyLooksAround() async throws {
        controller.state.togglePanel(.details, model: nil)
        fullScreen.doubleClick()
        try await waitUntil("black") { self.page.isAlone }
        XCTAssertEqual(photo.bounds.width, 720, "the panel is away")
        let first = selection.current?.id
        for (key, code) in [("s", 1), ("k", 40), (" ", 49), ("i", 34), ("e", 14), ("r", 15)] as [(String, UInt16)] {
            try press(key, keyCode: code)
        }
        XCTAssertEqual(selection.current?.id, first, "no pile gets a photo that nobody sees go")
        XCTAssertFalse(selection.canUndo)
        XCTAssertEqual(controller.state.mode, .oneByOne)
        XCTAssertTrue(controller.state.drawerOpen, "as it was")

        // A throw is one with a pile to throw at.
        try click(.leftMouseDown, x: 360, y: 220, count: 1)
        try click(.leftMouseDragged, x: 700, y: 220, count: 1)
        try click(.leftMouseUp, x: 700, y: 220, count: 1)
        XCTAssertEqual(selection.current?.id, first)

        try press("\u{F703}", keyCode: 124)
        XCTAssertEqual(selection.current?.id, selection.items[1].id)
        for _ in selection.items { try press("\u{F703}", keyCode: 124) }
        XCTAssertEqual(selection.current?.id, selection.items.last?.id, "never the end page: there is nothing to press there")
        XCTAssertTrue(page.isAlone)
    }

    /// The click of the mixer's picker is for the picker: nobody throws the photo with it.
    func testThePickerOfTheMixerTakesTheClick() async throws {
        environment.presets = PresetsModel(store: SamplePresetStore(), toasts: environment.toasts, defaults: nil)
        let state = controller.state
        let edit = try XCTUnwrap(controller.openEdit)
        state.togglePanel(.edit, model: edit)
        try await waitUntil("the original") { edit.isLoaded && edit.sourceSize != nil }
        edit.picture = { _, _ in SamplePictures.plain(0.2, 0.45, 0.85) }
        let first = selection.current?.id
        func throwIt() throws {
            try click(.leftMouseDown, x: 200, y: 220, count: 1)
            try click(.leftMouseDragged, x: 20, y: 220, count: 1)
            try click(.leftMouseUp, x: 20, y: 220, count: 1)
        }

        edit.toggle(.mixer)
        try await waitUntil("the picker") { self.find(PickerView.self, in: self.page)?.photo != nil }
        try throwIt()
        XCTAssertEqual(selection.current?.id, first)
        XCTAssertEqual(edit.activePicker, .mixer, "a drag out of the photo picks nothing")
        try click(.leftMouseDown, x: 200, y: 220, count: 1)
        try click(.leftMouseUp, x: 200, y: 220, count: 1)
        try await waitUntil("the colour") { edit.mixerHue == .blue }
        XCTAssertNil(edit.activePicker)

        // Esc leaves the picker first, and the panel after it.
        edit.toggle(.mixer)
        try press("\u{1B}", keyCode: 53)
        XCTAssertNil(edit.picker)
        XCTAssertTrue(state.drawerOpen)
        edit.toggle(.mixer)
        state.closePanel(model: edit)
        XCTAssertNil(edit.picker, "the photo is free without the panel")

        try await waitUntil("the photo without a picker") { self.find(PickerView.self, in: self.page)?.photo == nil }
        try throwIt()
        XCTAssertNotEqual(selection.current?.id, first)
    }

    /// The import takes the edits as they are now. A preset that was deleted has nothing to do with it.
    func testAnImportEndsOnlyTheUndoOfAnEdit() async throws {
        let toasts = environment.toasts
        toasts.show("\u{201C}Quiet\u{201D} is deleted") {}
        controller.importNow()
        XCTAssertEqual(toasts.current?.text, "\u{201C}Quiet\u{201D} is deleted")
        try await waitUntil("the import") { self.environment.route != .importReview(cardID: PreviewEngine.cardID) && !self.controller.state.starting }
        toasts.show(EditNotice.resetText, isAboutEdit: true) {}
        controller.importNow()
        XCTAssertNil(toasts.current)
        try await waitUntil("the other import") { !self.controller.state.starting }
    }

    func testLeavingTheImporterEndsIt() async throws {
        fullScreen.doubleClick()
        try await waitUntil("black") { self.page.isAlone }
        window.contentView = NSView()
        XCTAssertFalse(fullScreen.isAlone)
    }

    func testTheEndPageHasNoPhotoToShowAlone() async throws {
        while selection.current != nil { selection.decide(.keep) }
        for count in 1...2 {
            try click(.leftMouseDown, x: 360, y: 220, count: count)
            try click(.leftMouseUp, x: 360, y: 220, count: count)
        }
        XCTAssertFalse(fullScreen.isAlone)
    }
}
