import AppKit
import RollCore
import SwiftUI
import XCTest
@testable import Roll

/// The number of a slider as a field: a click opens it, and the photo gets one step of what is typed.
@MainActor
final class EditNumberFieldTests: XCTestCase {
    private var window: NSWindow!
    private var host: NSHostingView<AnyView>!

    override func setUp() async throws {
        window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 320, height: 1500), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        host = NSHostingView(rootView: AnyView(EmptyView()))
        window.contentView = host
    }

    override func tearDown() async throws {
        window.contentView = nil
        window.close()
    }

    private func model(_ stored: EditRecipe? = nil) async -> EditPanelModel {
        let model = EditPanelModel(assetID: 7, service: EditPanelModelTests.FakeEdits(stored: stored), defaults: nil)
        await model.load()
        return model
    }

    private func panel(_ model: EditPanelModel) -> AnyView {
        AnyView(EditPanel(model: model, source: .ready(EditPreviewRenderer.Info(
            isRAW: false, size: CGSize(width: 600, height: 400), asShotTemperature: 5200, asShotTint: 3,
            supportsLensCorrection: false, supportsEnhanced: false))))
    }

    private func show(_ view: AnyView) async throws {
        host.rootView = view
        try await Task.sleep(for: .milliseconds(80))
        host.layoutSubtreeIfNeeded()
    }

    private func waitUntil(_ what: String, line: UInt = #line, _ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < end else { return XCTFail("timed out waiting for \(what)", line: line) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: Hands

    private func mouse(_ type: NSEvent.EventType, _ point: CGPoint, clicks: Int = 1) throws {
        NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
            with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 1)))
    }

    private func click(_ point: CGPoint, clicks: Int = 1) async throws {
        // The field follows the mouse until the button goes up: that is there before the press.
        NSApp.postEvent(try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: clicks, pressure: 0)), atStart: false)
        try mouse(.leftMouseDown, point, clicks: clicks)
        try mouse(.leftMouseUp, point, clicks: clicks)
        try await Task.sleep(for: .milliseconds(20))
    }

    private var editor: NSTextView? { window.firstResponder as? NSTextView }

    private enum Key: UInt16 {
        case enter = 36, tab = 48, escape = 53, left = 123, down = 125, up = 126

        var characters: String {
            switch self {
            case .enter: "\r"
            case .tab: "\t"
            case .escape: "\u{1b}"
            case .left: "\u{F702}"
            case .down: "\u{F701}"
            case .up: "\u{F700}"
            }
        }
    }

    private func press(_ key: Key, _ modifiers: NSEvent.ModifierFlags = []) async throws {
        let characters = key == .tab && modifiers == .shift ? "\u{19}" : key.characters
        window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: characters,
            isARepeat: false, keyCode: key.rawValue)))
        try await Task.sleep(for: .milliseconds(20))
    }

    private func type(_ text: String) throws {
        let editor = try XCTUnwrap(editor, "nothing is open")
        editor.insertText(text, replacementRange: editor.selectedRange())
    }

    private func number(_ title: String, line: UInt = #line) throws -> CGPoint {
        func all(_ view: NSView) -> [EditNumberView] { (view as? EditNumberView).map { [$0] } ?? view.subviews.flatMap(all) }
        let view = try XCTUnwrap(all(host).first { $0.row.name == "\(title), number" }, title, line: line)
        return view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
    }

    // MARK: One entry

    func testAClickOnTheNumberTypesOneStep() async throws {
        let model = await model()
        try await show(panel(model))
        let place = try number("Exposure")
        try await click(place)
        let field = try XCTUnwrap(editor, "a click opens the number")
        XCTAssertEqual(field.string, "0.00")
        XCTAssertEqual(field.selectedRange().length, 4, "everything is selected")

        try type("1,25")
        XCTAssertEqual(model.recipe.light.exposure, 0, "the photo waits for the end")
        try await press(.enter)
        XCTAssertNil(editor)
        XCTAssertEqual(model.recipe.light.exposure, 1.25)
        XCTAssertTrue(model.canUndo)
        model.undo()
        XCTAssertEqual(model.recipe, EditRecipe(), "one entry is one step")
        XCTAssertFalse(model.canUndo)
        model.redo()
        XCTAssertEqual(model.recipe.light.exposure, 1.25)
    }

    func testEscapeLeavesTheValueAsItWas() async throws {
        let model = await model()
        try await show(panel(model))
        let place = try number("Contrast")
        try await click(place)
        try type("40")
        try await press(.escape)
        XCTAssertNil(editor)
        XCTAssertEqual(model.recipe, EditRecipe())

        // The keys changed the photo already: it goes back, and there is no step.
        try await click(place)
        try await press(.up)
        try await press(.up, .shift)
        XCTAssertEqual(model.recipe.light.contrast, 11)
        XCTAssertEqual(editor?.string, "+11")
        try await press(.escape)
        XCTAssertEqual(model.recipe, EditRecipe())
        XCTAssertFalse(model.canUndo)
        XCTAssertFalse(model.isAdjusting)
    }

    func testTheArrowKeysAreOneStepTogether() async throws {
        let model = await model()
        try await show(panel(model))
        try await click(try number("Exposure"))
        for _ in 0..<3 { try await press(.up) }
        try await press(.down, .shift)
        XCTAssertEqual(model.recipe.light.exposure, -0.35)
        try await press(.enter)
        XCTAssertFalse(model.isAdjusting)
        XCTAssertEqual(model.recipe.light.exposure, -0.35)
        model.undo()
        XCTAssertEqual(model.recipe, EditRecipe())
    }

    func testAClickElsewhereTakesTheValueAndWhatIsNoNumberIsNotTaken() async throws {
        let model = await model()
        try await show(panel(model))
        let place = try number("Contrast")
        try await click(place)
        try type("200")
        try await click(CGPoint(x: 8, y: 1490))
        XCTAssertNil(editor)
        XCTAssertEqual(model.recipe.light.contrast, 100, "in the range")

        try await click(place)
        try type("abc")
        try await press(.enter)
        XCTAssertEqual(model.recipe.light.contrast, 100)
        model.undo()
        XCTAssertEqual(model.recipe, EditRecipe(), "the second one was no step")
    }

    func testTabGoesToTheNextNumberAndBack() async throws {
        let model = await model()
        try await show(panel(model))
        try await click(try number("Exposure"))
        try type("1")
        try await press(.tab)
        XCTAssertEqual(model.recipe.light.exposure, 1)
        XCTAssertEqual(editor?.string, "0", "Contrast")
        try type("12")
        try await press(.tab)
        try type("-7")
        try await press(.tab, .shift)
        XCTAssertEqual(model.recipe.light.contrast, 12)
        XCTAssertEqual(model.recipe.light.highlights, -7)
        XCTAssertEqual(editor?.string, "+12", "Contrast again")
        try await press(.enter)
        model.undo()
        XCTAssertEqual(model.recipe.light.highlights, 0, "each number is a step of its own")
        XCTAssertEqual(model.recipe.light.contrast, 12)
    }

    /// "As shot" is no value of the edit, and a look at the number does not make it one.
    func testTheTemperatureOfTheCameraStays() async throws {
        let model = await model()
        try await show(panel(model))
        let place = try number("Temperature")
        XCTAssertNil(model.recipe.color.temperature)
        try await click(place)
        XCTAssertEqual(editor?.string, "5,200")
        try await press(.enter)
        XCTAssertNil(model.recipe.color.temperature)
        try await click(place)
        try await press(.up)
        XCTAssertEqual(model.recipe.color.temperature, 5250)
        try await press(.escape)
        XCTAssertNil(model.recipe.color.temperature)
        try await click(place)
        try type("6.500")
        try await press(.enter)
        XCTAssertEqual(model.recipe.color.temperature, 6500)
    }

    /// The first click of a double-click opens the number. It does not reset the row.
    func testADoubleClickOnTheNumberResetsNothing() async throws {
        let model = await model()
        model.set(\.light.contrast, to: 30)
        try await show(panel(model))
        let place = try number("Contrast")
        try await click(place)
        try await click(place, clicks: 2)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNotNil(editor)
        XCTAssertEqual(model.recipe.light.contrast, 30)
    }

    /// The crop has its own way to change (`tilt(to:)`), and its number a unit that stays beside the field.
    func testTheAngleOfTheCrop() async throws {
        let model = await model()
        model.sourceSize = CGSize(width: 600, height: 400)
        try await show(panel(model))
        let place = try number("Straighten")
        try await click(place)
        XCTAssertEqual(editor?.string, "0.0")
        try await press(.up)
        XCTAssertEqual(model.recipe.crop.angle, 0.1)
        XCTAssertEqual(model.cropInteraction, .straightening, "the thirds lines show")
        try await press(.escape)
        XCTAssertEqual(model.recipe, EditRecipe())
        XCTAssertFalse(model.canUndo)
        XCTAssertNil(model.cropInteraction)
        try await click(place)
        try type("-3,5°")
        try await press(.enter)
        XCTAssertEqual(model.recipe.crop.angle, -3.5)
        model.undo()
        XCTAssertEqual(model.recipe, EditRecipe())
    }

    /// Tab goes to a number that is not in view: the list brings it there, and not under the headline.
    func testTabScrollsToTheNextNumber() async throws {
        let model = await model()
        window.setContentSize(CGSize(width: 320, height: 420))
        try await show(panel(model))
        func scrollView(in view: NSView) -> NSScrollView? { view as? NSScrollView ?? view.subviews.lazy.compactMap(scrollView).first }
        let list = try XCTUnwrap(scrollView(in: host))
        list.contentView.scroll(to: CGPoint(x: 0, y: 420))
        list.reflectScrolledClipView(list.contentView)
        try await Task.sleep(for: .milliseconds(50))
        try await click(try number("Exposure"))
        for _ in 0..<8 {
            try await press(.tab)
            let number = try XCTUnwrap(((editor?.delegate as? NSView)?.superview as? EditNumberView))
            let top = host.bounds.height - number.convert(number.bounds, to: nil).maxY
            let words = host.bounds.height - list.convert(list.bounds, to: nil).maxY
            XCTAssertGreaterThan(top, words + 44, "\(number.row.name) is under the headline")
            XCTAssertLessThan(top, host.bounds.height - 40, number.row.name)
        }
        XCTAssertEqual(model.recipe, EditRecipe())
    }

    /// For VoiceOver the number is a text that can be changed.
    func testVoiceOverSetsTheNumber() async throws {
        let model = await model()
        try await show(panel(model))
        func all(_ view: NSView) -> [EditNumberView] { (view as? EditNumberView).map { [$0] } ?? view.subviews.flatMap(all) }
        let number = try XCTUnwrap(all(host).first { $0.row.name == "Temperature, number" })
        XCTAssertTrue(number.isAccessibilityElement())
        XCTAssertEqual(number.accessibilityRole(), .textField)
        XCTAssertEqual(number.accessibilityValue() as? String, "As shot")
        number.setAccessibilityValue("6,100 K")
        XCTAssertEqual(model.recipe.color.temperature, 6100)
        try await waitUntil("the new value") { number.accessibilityValue() as? String == "6,100 K" }
        model.undo()
        XCTAssertEqual(model.recipe, EditRecipe())
        XCTAssertTrue(number.accessibilityPerformPress())
        XCTAssertNotNil(editor)
        XCTAssertFalse(number.isAccessibilityElement(), "the field speaks for itself")
    }

    /// A field of the panel had the keys before, or nothing had them: the arrows and the letters work again after the number.
    func testThePageGetsTheKeysWhenAnotherFieldHadThem() async throws {
        let model = await model(), page = PhotoKeyView(frame: host.frame), name = NSTextField(frame: CGRect(x: 0, y: 0, width: 90, height: 22))
        window.contentView = page
        page.addSubview(host)
        page.addSubview(name)
        try await show(panel(model))
        let place = try number("Exposure")
        XCTAssertTrue(window.makeFirstResponder(name))
        XCTAssertNotNil(editor)
        try await click(place)
        try type("1")
        try await press(.enter)
        XCTAssertEqual(model.recipe.light.exposure, 1)
        XCTAssertTrue(window.firstResponder === page)

        XCTAssertTrue(window.makeFirstResponder(nil))
        XCTAssertTrue(window.firstResponder === window)
        try await click(place)
        try await press(.escape)
        XCTAssertTrue(window.firstResponder === page)
    }

    // MARK: The next photo, another mask

    func testTheNextPhotoDoesNotGetWhatWasTyped() async throws {
        let first = await model(), second = await model()
        try await show(panel(first))
        try await click(try number("Contrast"))
        try await press(.up)
        try type("55")
        try await show(panel(second))
        try await waitUntil("the end of the entry") { editor == nil }
        XCTAssertEqual(second.recipe, EditRecipe())
        XCTAssertFalse(second.isAdjusting)
        XCTAssertEqual(first.recipe.light.contrast, 1, "the keys changed it, the typed text did not")
        XCTAssertFalse(first.isAdjusting)
        first.undo()
        XCTAssertEqual(first.recipe, EditRecipe())
    }

    func testAnotherMaskDoesNotGetWhatWasTyped() async throws {
        let model = await MaskModels.make()
        MaskModels.fill(model, 2)
        let ids = model.recipe.masks.map(\.id)
        model.selectMask(ids[0])
        try await show(AnyView(MaskTools(model: model).padding(22).frame(width: 320, height: 1500, alignment: .top)))
        try await click(try number("Contrast"))
        try type("55")
        model.selectMask(ids[1])
        try await waitUntil("the end of the entry") { editor == nil }
        XCTAssertEqual(model.recipe.masks.map(\.light.contrast), [0, 0])
        XCTAssertFalse(model.isAdjusting)
    }
}
