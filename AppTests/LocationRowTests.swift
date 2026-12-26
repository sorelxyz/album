import AppKit
import RollCore
import SwiftUI
import XCTest
@testable import Roll

/// The location in the details: a click, a text, Return or Esc.
@MainActor
final class LocationRowTests: XCTestCase {
    private func typed(_ text: String, over place: String?, saves: Bool = true) -> String? {
        var typing = PhotoLocationRow.Typing()
        typing.begin(place)
        XCTAssertTrue(typing.isOn)
        XCTAssertEqual(typing.text, place ?? "")
        typing.text = text
        let new = typing.end(saves: saves, place: place)
        XCTAssertFalse(typing.isOn)
        XCTAssertNil(typing.end(saves: true, place: place), "Return, and then the field loses the keyboard")
        return new
    }

    func testReturnSavesAndEscGoesBack() {
        XCTAssertEqual(typed("  Sinaia, Romania ", over: nil), "Sinaia, Romania")
        XCTAssertEqual(typed("Rome", over: "Sinaia"), "Rome")
        XCTAssertEqual(typed("  ", over: "Sinaia"), "", "an empty text takes it away")
        XCTAssertNil(typed("Rome", over: "Sinaia", saves: false))
        XCTAssertNil(typed("Sinaia ", over: "Sinaia"), "nothing changed")
        XCTAssertNil(typed(" ", over: nil))
    }

    // MARK: In a window

    private var window: NSWindow!
    private var host: NSHostingView<InfoDrawer>!
    private var saved: [String] = []
    private var ends = 0

    /// The details of a video without anything else to say: the location is at the top, under the sentence.
    private func details(of id: Int64, _ place: String?, canSave: Bool = true) -> InfoDrawer {
        var model = InfoDrawerModel(kind: .video, fileName: "", byteSize: 0)
        (model.assetID, model.place) = (id, place)
        return InfoDrawer(model: model, actions: InfoDrawerActions(
            setLocation: canSave ? { [unowned self] id, place in saved.append("\(id) \(place)") } : nil,
            endTyping: { [unowned self] in ends += 1 }))
    }

    private func show(_ place: String?, canSave: Bool = true) async throws {
        (saved, ends) = ([], 0)
        host = NSHostingView(rootView: details(of: 1, place, canSave: canSave))
        host.frame = NSRect(x: 0, y: 0, width: 320, height: 500)
        window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        // Transparent and behind the others: a window that is not on screen takes no clicks.
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
    }

    override func tearDown() async throws {
        window?.close()
        (window, host) = (nil, nil)
    }

    /// Clicks on the first letters of the words beside the icons, from the top down, until a field opens. Returns its height.
    /// Not further: the words of the rows below can be selected, and a click there waits for the real mouse.
    @discardableResult
    private func click() async throws -> CGFloat {
        for y in stride(from: host.bounds.height - 60, to: host.bounds.height - 220, by: -12) {
            try await click(at: y)
            if editor != nil { return y }
        }
        XCTFail("no field opened")
        return 0
    }

    private func click(at y: CGFloat) async throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 62, y: y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
        try await Task.sleep(for: .milliseconds(80))
    }

    private func press(_ characters: String, code: UInt16) async throws {
        window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
        try await Task.sleep(for: .milliseconds(120))
    }

    private var editor: NSTextView? { window.firstResponder as? NSTextView }

    private func type(_ text: String) throws {
        let editor = try XCTUnwrap(editor, "the field has the keys")
        editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
    }

    func testAClickTurnsTheWordsIntoAField() async throws {
        try await show(nil)
        XCTAssertNil(editor)
        try await click()
        try type("Sinaia")
        try await press("\r", code: 36)
        XCTAssertEqual(saved, ["1 Sinaia"])
        XCTAssertEqual(ends, 1)
        XCTAssertNil(editor)
    }

    func testEscLeavesTheOldPlace() async throws {
        try await show("Rome")
        try await click()
        XCTAssertEqual(editor?.string, "Rome")
        try type("Paris")
        try await press("\u{1B}", code: 53)
        XCTAssertEqual(saved, [])
        XCTAssertEqual(ends, 1)
        XCTAssertNil(editor)
    }

    func testAnEmptyTextTakesItAway() async throws {
        try await show("Rome")
        try await click()
        try type("")
        try await press("\r", code: 36)
        XCTAssertEqual(saved, ["1 "])
    }

    /// The chevron beside the photo does not take the keys from the field: what was typed belongs to the photo before.
    func testTheNextPhotoDoesNotGetTheTypedLocation() async throws {
        try await show("Rome")
        try await click()
        try type("Paris")
        host.rootView = details(of: 2, "Oslo")
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(saved, ["1 Paris"])
        XCTAssertNil(editor)
    }

    func testWithoutSaveItIsOnlyWords() async throws {
        try await show("Rome")
        let y = try await click()
        window.close()
        try await show("Rome", canSave: false)
        try await click(at: y)
        XCTAssertNil(editor)
    }
}
