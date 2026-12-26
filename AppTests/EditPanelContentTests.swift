import AppKit
import RollCore
import RollEngine
import SwiftUI
import XCTest
@testable import Roll

/// Auto, the two pickers and the mixer, and ⌘C and ⌘V on the photo page.
@MainActor
final class EditPanelContentTests: XCTestCase {
    private var notices: [EditNotice] = []

    private func model(_ stored: EditRecipe? = nil) async -> EditPanelModel {
        let model = EditPanelModel(
            assetID: 7, service: EditPanelModelTests.FakeEdits(stored: stored), defaults: nil,
            tell: { [weak self] _, notice in self?.notices.append(notice) })
        await model.load()
        model.sourceSize = CGSize(width: 600, height: 400)
        return model
    }

    private func waitUntil(_ what: String, _ condition: () async throws -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while try await !condition() {
            guard ContinuousClock.now < end else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: Auto

    func testAutoPressedAgain() async {
        let model = await model()
        model.set(\.light.exposure, to: -2)
        model.set(\.color.vibrance, to: 5)
        var asked: [EditRecipe] = []
        model.picture = { recipe, maxPixel in
            XCTAssertEqual(maxPixel, 512)
            asked.append(recipe)
            return SamplePictures.plain()
        }
        var light = EditRecipe.Light()
        light.exposure = 1.2
        light.shadows = 20
        var colour = EditRecipe.Color()
        colour.temperature = 4800
        model.auto.lightFor = { [light] _ in light }
        model.auto.colourFor = { [colour] _, temperature, tint in
            XCTAssertEqual(temperature, 5200)
            XCTAssertEqual(tint, 3)
            return colour
        }

        await model.pressAuto(.light, asShotTemperature: 5200, asShotTint: 3)
        XCTAssertEqual(asked.last?.light, EditRecipe.Light(), "it looks at the photo without this part")
        XCTAssertEqual(asked.last?.color.vibrance, 5, "and with the others")
        XCTAssertEqual(model.recipe.light, light)
        XCTAssertTrue(model.isAuto(.light))
        XCTAssertFalse(model.isAuto(.color))
        await model.pressAuto(.color, asShotTemperature: 5200, asShotTint: 3)
        XCTAssertEqual(model.recipe.color, colour)
        XCTAssertTrue(model.isAuto(.color))

        // Again: its values go away, and only those of this part.
        await model.pressAuto(.light, asShotTemperature: 5200, asShotTint: 3)
        XCTAssertEqual(model.recipe.light, EditRecipe.Light())
        XCTAssertFalse(model.isAuto(.light))
        XCTAssertTrue(model.isAuto(.color))
        XCTAssertEqual(asked.count, 2)
        // Each press is one step, and Auto is on again with its values.
        model.undo()
        XCTAssertTrue(model.isAuto(.light))
        model.set(\.light.shadows, to: 21)
        XCTAssertFalse(model.isAuto(.light), "the values are the user's now")
        // Now a press is Auto anew.
        await model.pressAuto(.light, asShotTemperature: 5200, asShotTint: 3)
        XCTAssertEqual(model.recipe.light, light)
        XCTAssertEqual(notices, [])
    }

    func testAutoSaysWhenThereIsNothingToChange() async {
        let model = await model()
        model.picture = { _, _ in SamplePictures.plain() }
        model.auto.lightFor = { _ in EditRecipe.Light() }
        model.auto.colourFor = { _, _, _ in EditRecipe.Color() }
        await model.pressAuto(.light, asShotTemperature: 5000, asShotTint: 0)
        await model.pressAuto(.color, asShotTemperature: 5000, asShotTint: 0)
        XCTAssertEqual(notices, [.text("The light is good already"), .text("The colours are good already")])
        XCTAssertFalse(model.isAuto(.light), "a part without a change is not on")
        XCTAssertFalse(model.canUndo)
    }

    /// The user moves a slider while Auto looks at the photo: that value is the user's.
    func testAutoKeepsWhatTheUserChangedMeanwhile() async throws {
        let older = #"{"version": 1, "light": {"exposure": 1, "contrast": 20}, "color": {"vibrance": 5}}"#
        let model = await model(try JSONDecoder().decode(EditRecipe.self, from: Data(older.utf8)))
        let start = model.recipe
        var light = EditRecipe.Light(), colour = EditRecipe.Color()
        (light.exposure, light.contrast, light.shadows, light.blacks) = (0.4, 10, 30, -5)
        (colour.temperature, colour.tint, colour.vibrance, colour.saturation) = (4800, 6, 12, 3)
        model.auto.lightFor = { [light] _ in light }
        model.auto.colourFor = { [colour] _, _, _ in colour }
        model.picture = { [weak model] _, _ in
            model?.set(\.light.shadows, to: -15)
            model?.set(\.light.whites, to: 7)
            model?.set(\.color.temperature, to: 6100)
            model?.set(\.color.saturation, to: -20)
            return SamplePictures.plain()
        }
        await model.pressAuto(.light, asShotTemperature: 5000, asShotTint: 0)
        var expected = light
        (expected.shadows, expected.whites) = (-15, 7)
        XCTAssertEqual(model.recipe.light, expected, "exposure and contrast were not touched: they are of Auto")
        XCTAssertFalse(model.recipe.usesOlderTone)
        XCTAssertFalse(model.isAuto(.light))
        // Its values are one step.
        model.undo()
        XCTAssertEqual(model.recipe.light.exposure, 1)
        XCTAssertEqual(model.recipe.light.shadows, -15)
        XCTAssertTrue(model.recipe.usesOlderTone)

        model.restore(start)
        await model.pressAuto(.color, asShotTemperature: 5000, asShotTint: 0)
        XCTAssertEqual(model.recipe.color.temperature, 6100)
        XCTAssertEqual(model.recipe.color.tint, 6)
        XCTAssertEqual(model.recipe.color.vibrance, 12)
        XCTAssertEqual(model.recipe.color.saturation, -20)
    }

    /// An answer for a photo that was left changes nothing.
    func testAutoForAPhotoThatWasLeft() async {
        let model = await model()
        model.auto.lightFor = { _ in
            var light = EditRecipe.Light()
            light.exposure = 1
            return light
        }
        model.picture = { [weak model] _, _ in
            await model?.flush()
            return SamplePictures.plain()
        }
        await model.pressAuto(.light, asShotTemperature: 5000, asShotTint: 0)
        XCTAssertEqual(model.recipe, EditRecipe())
    }

    // MARK: Pickers

    func testTheWhiteBalancePickerAsksForThePlaceInThePhoto() async {
        var stored = EditRecipe()
        stored.crop.quarterTurns = 1
        stored.crop.rect = CropRect(x: 0.5, y: 0, width: 0.5, height: 1)
        let model = await model(stored)
        var places: [CGPoint] = []
        model.whiteBalance = { place in
            places.append(place)
            return EditPreviewController.WhiteBalance(temperature: 4100, tint: -8)
        }
        await model.pick(at: CGPoint(x: 0.5, y: 0.25))
        XCTAssertEqual(places, [], "the picker is not on")

        model.toggle(.whiteBalance)
        XCTAssertEqual(model.activePicker, .whiteBalance)
        await model.pick(at: CGPoint(x: 0.5, y: 0.25))
        let expected = stored.crop.photoPlace(ofShown: CGPoint(x: 0.5, y: 0.25), sourceSize: CGSize(width: 600, height: 400))
        XCTAssertEqual(places, [expected])
        XCTAssertEqual(model.recipe.color.temperature, 4100)
        XCTAssertEqual(model.recipe.color.tint, -8)
        XCTAssertNil(model.activePicker, "one click is enough")
        model.undo()
        XCTAssertEqual(model.recipe, stored, "one step")

        // Nothing there can be grey: it says so and waits for another click.
        model.whiteBalance = { _ in nil }
        model.toggle(.whiteBalance)
        await model.pick(at: CGPoint(x: 0.5, y: 0.5))
        XCTAssertEqual(notices, [.text("Click on something grey or white")])
        XCTAssertEqual(model.activePicker, .whiteBalance)
        model.toggle(.whiteBalance)
        XCTAssertNil(model.activePicker)
    }

    func testTheMixerPickerChoosesTheColourUnderThePointer() async {
        let model = await model()
        model.whiteBalance = { _ in nil }
        var preset = PresetValues()
        preset.look.blackAndWhite = .init()
        preset.light.exposure = 1
        model.change {
            $0.preset = AppliedPreset(Preset(name: "Grey", values: preset))
            $0.mixer[.blue].hue = 80
        }
        var asked: EditRecipe?
        var colour = (0.2, 0.45, 0.85)
        model.picture = { recipe, _ in
            asked = recipe
            return SamplePictures.plain(colour.0, colour.1, colour.2)
        }
        for (red, green, blue, hue) in [
            (0.2, 0.45, 0.85, MixerHue.blue), (0.85, 0.2, 0.18, .red), (0.9, 0.55, 0.2, .orange), (0.3, 0.6, 0.25, .green),
            (0.85, 0.15, 0.22, .red),
        ] {
            colour = (red, green, blue)
            model.toggle(.mixer)
            await model.pick(at: CGPoint(x: 0.99, y: 0.01))
            XCTAssertEqual(model.mixerHue, hue)
            XCTAssertNil(model.activePicker)
        }
        XCTAssertEqual(asked?.mixer, ColourMixer(), "the colour that the mixer gets, not the one it makes")
        XCTAssertNil(asked?.preset?.values.look.blackAndWhite)
        XCTAssertEqual(asked?.preset?.values.light.exposure, 1)

        colour = (0.5, 0.51, 0.5)
        model.toggle(.mixer)
        await model.pick(at: CGPoint(x: 0.5, y: 0.5))
        XCTAssertEqual(notices, [.text("This place has no colour")])
        XCTAssertEqual(model.activePicker, .mixer)
        XCTAssertEqual(model.mixerHue, .red)
    }

    func testAPickerEndsWithTheNextTool() async {
        let model = await model()
        model.whiteBalance = { _ in nil }
        model.mask.tool = .brush
        model.toggle(.whiteBalance)
        XCTAssertNil(model.mask.tool)
        XCTAssertEqual(model.activePicker, .whiteBalance)
        model.toggle(.mixer)
        XCTAssertEqual(model.activePicker, .mixer)
        model.mask.tool = .linear
        XCTAssertNil(model.activePicker, "the mask tool has the photo")
        model.mask.tool = nil
        model.mask.selected = UUID()
        XCTAssertNil(model.activePicker, "a mask has its own colours")
        model.mask.selected = nil
        model.picker = nil
        model.toggle(.whiteBalance)
        model.beginCrop()
        XCTAssertNil(model.picker)
        model.applyCrop()
        model.toggle(.whiteBalance)
        model.show(.presets)
        XCTAssertNil(model.picker)
    }

    /// No masks and no white balance picker; the mixer's is there.
    func testWhatTheImporterHas() async throws {
        let engine = PreviewEngine()
        let photo = try await engine.reviewItems(cardID: PreviewEngine.cardID).first { $0.kind == .photo }
        let presets = PresetsModel(store: SamplePresetStore(), toasts: ToastCenter(), defaults: nil)
        let editor = ImportPhotoEditor(engine: engine, cardID: PreviewEngine.cardID, settle: .milliseconds(1), presets: presets) { _ in }
        editor.show(try XCTUnwrap(photo))
        let model = try XCTUnwrap(editor.model)
        try await waitUntil("the photo") {
            if case .ready = editor.source { model.isLoaded } else { false }
        }
        XCTAssertFalse(model.hasMasks)
        model.toggle(.whiteBalance)
        XCTAssertNil(model.activePicker)
        model.toggle(.mixer)
        XCTAssertEqual(model.activePicker, .mixer)
        model.toggle(.mixer)
        XCTAssertNil(model.activePicker)
        XCTAssertTrue(model.presets === presets)
        editor.requestRender(
            editing: true, zoom: PhotoZoom(contentSize: CGSize(width: 6000, height: 4000), viewSize: CGSize(width: 900, height: 600), backingScale: 2),
            viewSize: CGSize(width: 900, height: 600), backingScale: 2, shownLongEdge: 2048)
        try await waitUntil("a picture") { model.frame != nil }
        model.set(\.mixer[.green].luminance, to: 10)
        XCTAssertTrue(model.canUndo)
        editor.leave()
        await editor.flush()
    }

    // MARK: Mixer

    func testTheMixerHasAnEyeAndAReset() async {
        let model = await model()
        model.set(\.mixer[.blue].saturation, to: 30)
        model.set(\.mixer[.green].hue, to: -10)
        XCTAssertEqual(model.recipe.changeCount(.mixer), 2)
        model.toggleVisibility(.mixer)
        XCTAssertFalse(model.previewRecipe.mixer.enabled)
        model.set(\.mixer[.blue].hue, to: 5)
        XCTAssertTrue(model.previewRecipe.mixer.enabled)
        model.reset(.mixer)
        XCTAssertEqual(model.recipe, EditRecipe())
        XCTAssertEqual(MixerHue.allCases.map(\.title), ["Red", "Orange", "Yellow", "Green", "Aqua", "Blue", "Purple", "Magenta"])
    }

    // MARK: A drag and the next photo

    /// The button is still down on a slider when the next photo comes, by its key: the drag is over.
    func testADragInThePanelEndsWithItsPhoto() async throws {
        let first = await model(), second = await model()
        // Nothing of the Crop part works then: the first slider that a press finds is one of Light.
        (first.sourceSize, second.sourceSize) = (nil, nil)
        func panel(_ model: EditPanelModel) -> EditPanel {
            EditPanel(model: model, source: .ready(EditPreviewRenderer.Info(
                isRAW: false, size: CGSize(width: 600, height: 400), asShotTemperature: nil, asShotTint: nil,
                supportsLensCorrection: false, supportsEnhanced: false)))
        }
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 320, height: 900), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        let host = NSHostingView(rootView: panel(first))
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }
        func mouse(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) async throws {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            try await Task.sleep(for: .milliseconds(15))
        }
        try await Task.sleep(for: .milliseconds(100))
        var slider: CGFloat?
        for y in stride(from: 880.0, through: 40, by: -7) {
            try await mouse(.leftMouseDown, 200, y)
            if first.isAdjusting {
                slider = y
                break
            }
            try await mouse(.leftMouseUp, 200, y)
        }
        let y = try XCTUnwrap(slider, "no slider was found")
        try await mouse(.leftMouseDragged, 230, y)
        let dragged = first.recipe
        XCTAssertNotEqual(dragged, EditRecipe())

        host.rootView = panel(second)
        try await waitUntil("the end of the drag") { !first.isAdjusting }
        for x in [240.0, 260, 280] { try await mouse(.leftMouseDragged, x, y) }
        try await mouse(.leftMouseUp, 280, y)
        XCTAssertEqual(first.recipe, dragged)
        XCTAssertEqual(second.recipe, EditRecipe(), "the next photo keeps its own edit")
        XCTAssertFalse(second.isAdjusting)

        // The next drag is one step.
        try await mouse(.leftMouseDown, 200, y)
        for x in [210.0, 230, 250] { try await mouse(.leftMouseDragged, x, y) }
        try await mouse(.leftMouseUp, 250, y)
        XCTAssertNotEqual(second.recipe, EditRecipe())
        second.undo()
        XCTAssertEqual(second.recipe, EditRecipe())

        // The list stays where the user scrolled it.
        func scrollView(in view: NSView) -> NSScrollView? {
            view as? NSScrollView ?? view.subviews.lazy.compactMap(scrollView).first
        }
        let list = try XCTUnwrap(scrollView(in: host))
        list.contentView.scroll(to: CGPoint(x: 0, y: 150))
        list.reflectScrolledClipView(list.contentView)
        try await Task.sleep(for: .milliseconds(50))
        host.rootView = panel(first)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(scrollView(in: host)?.contentView.bounds.minY, 150)
    }

    // MARK: ⌘C and ⌘V on the page

    private struct Page {
        var folder: URL
        var environment: AppEnvironment
        var controller: PhotoViewController
        var window: MainWindow
        var ids: [Int64]
    }

    /// `opens`: the engine has the original, so that the panel works.
    private func openPage(opens: Bool = false) async throws -> Page {
        let folder = FileManager.default.temporaryDirectory.appending(path: "EditPanelContentTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "catalog.sqlite"), catalog = try Catalog(path: url)
        let ids = try ["P1.JPG", "P2.JPG"].enumerated().map { index, name in
            try XCTUnwrap(try catalog.insertAsset(
                Asset(
                    contentHash: "h\(index)", originalName: name, kind: .photo, captureDate: Date(), byteSize: 1, pixelWidth: 600,
                    pixelHeight: 400, remoteID: "r\(index)"), subjects: [], collections: []).id)
        }
        let engine = StubEngine()
        if opens {
            let file = folder.appending(path: "P1.jpg")
            let data = try XCTUnwrap(SamplePictures.plain(0.2, 0.4, 0.8, size: 600)?.jpeg)
            try data.write(to: file)
            engine.state.withLock { $0.original = file }
        }
        let environment = AppEnvironment(
            engine: engine, paths: LibraryPaths(catalog: url, thumbnails: folder.appending(path: "thumbs")))
        environment.presets = PresetsModel(store: SamplePresetStore(), toasts: environment.toasts, defaults: nil)
        let window = MainWindow(
            contentRect: CGRect(x: 0, y: 0, width: 900, height: 600), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        let controller = PhotoViewController(environment: environment, assetID: ids[0], context: SearchQuery())
        controller.state.panel = PhotoPanel(defaults: nil)
        window.contentView = controller.view
        window.makeFirstResponder(controller.view)
        try await waitUntil("the edit") { controller.state.edit?.isLoaded == true }
        return Page(folder: folder, environment: environment, controller: controller, window: window, ids: ids)
    }

    private func close(_ page: Page) throws {
        page.window.contentView = nil
        page.window.close()
        try FileManager.default.removeItem(at: page.folder)
    }

    private static let copyItem = NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
    private static let pasteItem = NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")

    /// As the menu does it: the first one from the focus on that knows the action, and whether it says yes.
    private func press(_ item: NSMenuItem, in window: NSWindow) throws -> Bool {
        let action = try XCTUnwrap(item.action)
        var next = window.firstResponder
        while let responder = next, !responder.responds(to: action) { next = responder.nextResponder }
        guard let target = next else { return false }
        if let validator = target as? any NSMenuItemValidation, !validator.validateMenuItem(item) { return false }
        target.perform(action, with: nil)
        return true
    }

    func testCopyAndPasteOnThePage() async throws {
        let page = try await openPage()
        defer { try? close(page) }
        let toasts = page.environment.toasts
        XCTAssertFalse(try press(Self.pasteItem, in: page.window), "nothing was copied yet")
        XCTAssertTrue(try press(Self.copyItem, in: page.window))
        XCTAssertEqual(toasts.current?.text, "This photo has no edit to copy")
        XCTAssertNil(page.environment.editClipboard.recipe)

        page.controller.state.edit?.set(\.light.exposure, to: 1)
        XCTAssertTrue(try press(Self.copyItem, in: page.window))
        XCTAssertEqual(toasts.current?.text, "Edit copied")
        XCTAssertEqual(page.environment.editClipboard.recipe?.light.exposure, 1)

        page.controller.show(assetID: page.ids[1], context: SearchQuery())
        XCTAssertFalse(try press(Self.pasteItem, in: page.window), "the next photo is not there yet")
        try await waitUntil("the next photo") {
            page.controller.state.edit?.assetID == page.ids[1] && page.controller.state.edit?.isLoaded == true
        }
        XCTAssertTrue(try press(Self.pasteItem, in: page.window))
        XCTAssertEqual(page.controller.state.edit?.recipe.light.exposure, 1)
        XCTAssertEqual(toasts.current?.text, "Edit pasted")
    }

    func testCommandCInATextFieldCopiesText() async throws {
        let page = try await openPage()
        defer { try? close(page) }
        page.controller.state.edit?.set(\.light.exposure, to: 1)
        page.environment.editClipboard.recipe = EditRecipe()
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 22))
        field.stringValue = ""
        page.controller.view.addSubview(field)
        page.window.makeFirstResponder(field)
        XCTAssertTrue(page.window.firstResponder is NSText)
        var next = page.window.firstResponder
        while let responder = next, !responder.responds(to: #selector(NSText.copy(_:))) { next = responder.nextResponder }
        XCTAssertTrue(next is NSText, "the text gets it, not the photo")
        next = page.window.firstResponder
        while let responder = next, !responder.responds(to: #selector(NSText.paste(_:))) { next = responder.nextResponder }
        XCTAssertTrue(next is NSText)
        XCTAssertEqual(page.environment.editClipboard.recipe, EditRecipe())
        XCTAssertNil(page.environment.toasts.current)
    }

    /// While the user types a name, the keys of the page do nothing; after it they work again.
    func testTheNameOfAPresetHasTheKeysAndGivesThemBack() async throws {
        let page = try await openPage(opens: true)
        defer { try? close(page) }
        let edit = try XCTUnwrap(page.controller.state.edit)
        try await waitUntil("the photo") { edit.frame != nil }
        page.controller.state.panel.show(.edit)
        edit.show(.presets)
        edit.set(\.light.exposure, to: 1)
        page.environment.presets.isNaming = true
        try await waitUntil("the field") { page.window.firstResponder is NSText }
        page.environment.presets.isNaming = false
        try await waitUntil("the keys") { page.window.firstResponder === page.controller.view }
    }

    /// While a number is typed, the arrows, the letters and ⌫ are for the text. After it they are for the photo again.
    func testAnOpenNumberHasTheKeysOfThePage() async throws {
        let page = try await openPage(opens: true)
        defer { try? close(page) }
        let controller = page.controller, edit = try XCTUnwrap(controller.state.edit)
        try await waitUntil("the photo") { edit.frame != nil }
        controller.state.panel.show(.edit)
        func all(_ view: NSView) -> [EditNumberView] { (view as? EditNumberView).map { [$0] } ?? view.subviews.flatMap(all) }
        func exposure() -> EditNumberView? {
            controller.panelHost.flatMap { all($0).first { $0.row.name == "Exposure, number" && $0.row.isEnabled } }
        }
        try await waitUntil("the number") { exposure() != nil }
        XCTAssertTrue(try XCTUnwrap(exposure()).accessibilityPerformPress())
        XCTAssertTrue(page.window.firstResponder is NSText)
        func press(_ characters: String, _ code: UInt16) throws {
            page.window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: page.window.windowNumber, context: nil, characters: characters,
                charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)))
        }
        for (characters, code) in [
            ("\u{F702}", 123), ("\u{F703}", 124), ("e", 14), ("i", 34), ("r", 15), ("f", 3), ("a", 0), ("\u{7F}", 51), (" ", 49),
        ] as [(String, UInt16)] { try press(characters, code) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(controller.state.assetID, page.ids[0])
        XCTAssertEqual(controller.state.shownTab, .edit)
        XCTAssertFalse(edit.isCropping)
        XCTAssertEqual(controller.ai.phase, .page)
        XCTAssertNil(page.window.attachedSheet, "no question to delete the photo")
        XCTAssertEqual(controller.state.details?.asset.isFavourite, false)

        try press("\u{1b}", 53)
        XCTAssertTrue(page.window.firstResponder === controller.view, "the photo has the keys again")
        XCTAssertEqual(edit.recipe, EditRecipe())
        try press("i", 34)
        XCTAssertEqual(controller.state.shownTab, .details)
    }

    /// ⌫ on the page, and what the engine deleted after it.
    private func pressDelete(_ page: Page) async throws -> [String] {
        XCTAssertTrue(page.controller.handle(.delete), "the key makes no sound")
        try await Task.sleep(for: .milliseconds(40))
        return try XCTUnwrap(page.environment.engine as? StubEngine).state.withLock { $0.libraryCalls }
    }

    func testTheDeleteKeyLeavesThePhotoWhileAToolOfTheEditIsOpen() async throws {
        let page = try await openPage(opens: true)
        defer { try? close(page) }
        let controller = page.controller, edit = try XCTUnwrap(controller.state.edit)
        try await waitUntil("the photo") { edit.frame != nil && edit.canCrop && controller.state.details != nil }
        controller.state.panel.show(.edit)

        edit.pressShape(.ratio(width: 1, height: 1))
        let crop = edit.recipe.crop
        var deleted = try await pressDelete(page)
        XCTAssertEqual(deleted, [], "the crop")
        XCTAssertTrue(edit.isCropping)
        XCTAssertEqual(edit.recipe.crop, crop)
        edit.applyCrop()

        edit.toggle(.mixer)
        XCTAssertNotNil(edit.activePicker)
        deleted = try await pressDelete(page)
        XCTAssertEqual(deleted, [], "the picker")
        XCTAssertNotNil(edit.activePicker)
        edit.picker = nil

        edit.beginAdjusting()
        deleted = try await pressDelete(page)
        XCTAssertEqual(deleted, [], "a slider that is dragged")
        edit.endAdjusting()

        // The lines: the last ⌫ takes one away, and one more comes after Return.
        edit.beginDrawing()
        deleted = try await pressDelete(page)
        XCTAssertTrue(controller.handle(.returnKey))
        XCTAssertFalse(edit.isDrawing)
        deleted = try await pressDelete(page)
        XCTAssertEqual(deleted, [], "the lines")

        // The bin in the bar is about the photo, always.
        edit.beginCrop()
        controller.deleteCurrent()
        try await waitUntil("the bin") {
            (page.environment.engine as? StubEngine)?.state.withLock { $0.libraryCalls } == ["delete \(page.ids[0])"]
        }
    }

    /// Also when nothing is left in the field.
    func testTheDeleteKeyInAnOpenNumberIsForTheText() async throws {
        let page = try await openPage(opens: true)
        defer { try? close(page) }
        let controller = page.controller, edit = try XCTUnwrap(controller.state.edit)
        try await waitUntil("the photo") { edit.frame != nil && controller.state.details != nil }
        controller.state.panel.show(.edit)
        func all(_ view: NSView) -> [EditNumberView] { (view as? EditNumberView).map { [$0] } ?? view.subviews.flatMap(all) }
        func exposure() -> EditNumberView? {
            controller.panelHost.flatMap { all($0).first { $0.row.name == "Exposure, number" && $0.row.isEnabled } }
        }
        try await waitUntil("the number") { exposure() != nil }
        XCTAssertTrue(try XCTUnwrap(exposure()).accessibilityPerformPress())
        for _ in 0..<3 {
            page.window.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: page.window.windowNumber, context: nil, characters: "\u{7F}", charactersIgnoringModifiers: "\u{7F}",
                isARepeat: false, keyCode: 51)))
        }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual((page.window.firstResponder as? NSTextView)?.string, "")
        XCTAssertEqual((page.environment.engine as? StubEngine)?.state.withLock { $0.libraryCalls }, [])
    }

    func testTheDeleteKeyRightAfterAMaskLeavesThePhoto() async throws {
        let page = try await openPage(opens: true)
        defer { try? close(page) }
        let controller = page.controller, edit = try XCTUnwrap(controller.state.edit)
        try await waitUntil("the photo") { edit.frame != nil && controller.state.details != nil }
        controller.state.panel.show(.edit)
        edit.change { recipe in
            recipe.masks = (0..<2).map { _ in
                EditMask(parts: [EditMask.Part(.linear(LinearEdge(from: CGPoint(x: 0.5, y: 0), to: CGPoint(x: 0.5, y: 0.6))))])
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        // With the key, and no tool in the hand.
        edit.mask.selected = edit.recipe.masks[0].id
        var deleted = try await pressDelete(page)
        XCTAssertEqual(edit.recipe.masks.count, 1)
        deleted = try await pressDelete(page)
        XCTAssertEqual(deleted, [])
        // With the bin on its square.
        edit.mask.selected = edit.recipe.masks[0].id
        edit.deleteMask()
        XCTAssertEqual(edit.recipe.masks, [])
        deleted = try await pressDelete(page)
        XCTAssertEqual(deleted, [])

        try await Task.sleep(for: .seconds(1))
        deleted = try await pressDelete(page)
        XCTAssertEqual(deleted, ["delete \(page.ids[0])"], "a second later it is about the photo")
    }

    // MARK: The end of the app

    private func quit(_ environment: AppEnvironment) async throws {
        let waits = QuitWaits(environment)
        XCTAssertTrue(waits.isNeeded)
        var isDone = false
        Task { await waits.run { isDone = true } }
        try await waitUntil("the end") { isDone }
    }

    func testQuitKeepsAnOpenCropAndTheLastChange() async throws {
        let page = try await openPage(opens: true)
        defer { try? close(page) }
        let engine = try XCTUnwrap(page.environment.engine as? StubEngine), edit = try XCTUnwrap(page.controller.state.edit)
        try await waitUntil("the photo") { edit.canCrop }
        XCTAssertFalse(QuitWaits(page.environment).isNeeded, "nothing changed")
        edit.pressShape(.ratio(width: 4, height: 5))
        let crop = edit.recipe.crop
        XCTAssertFalse(edit.recipe.isIdentity)
        try await quit(page.environment)
        XCTAssertEqual(engine.state.withLock { $0.edits[page.ids[0]]?.crop }, crop)
        XCTAssertFalse(edit.isCropping, "as with Done")
        XCTAssertFalse(QuitWaits(page.environment).isNeeded)

        edit.set(\.light.exposure, to: 1.5)
        try await quit(page.environment)
        XCTAssertEqual(engine.state.withLock { $0.edits[page.ids[0]]?.light.exposure }, 1.5)
        // Crop mode without a change has nothing to save.
        edit.beginCrop()
        XCTAssertFalse(QuitWaits(page.environment).isNeeded)
    }

    /// The app ends also when the engine does not answer, and the saves that work are not kept by the one that hangs.
    func testQuitWaitsNoLongerThanItsLimit() async throws {
        let page = try await openPage()
        defer { try? close(page) }
        XCTAssertEqual(QuitWaits.limit, .seconds(2))
        var services: [EditPanelModelTests.FakeEdits] = []
        for delay in [Duration.seconds(600), .milliseconds(1), .seconds(600)] {
            let service = EditPanelModelTests.FakeEdits(saveDelay: delay)
            let model = EditPanelModel(assetID: Int64(services.count), service: service, defaults: nil)
            model.unsavedEdits = page.environment.unsavedEdits
            await model.load()
            model.set(\.light.exposure, to: 1)
            services.append(service)
        }
        let waits = QuitWaits(page.environment), start = ContinuousClock.now
        var end: ContinuousClock.Instant?
        let run = Task { await waits.run(limit: .milliseconds(300)) { end = .now } }
        try await waitUntil("the end") { end != nil }
        run.cancel()
        let took = try XCTUnwrap(end) - start
        XCTAssertGreaterThanOrEqual(took, .milliseconds(300))
        XCTAssertLessThan(took, .seconds(3))
        let saved = await services[1].saved.count
        XCTAssertEqual(saved, 1)
        XCTAssertFalse(page.environment.unsavedEdits.isEmpty, "the two that hang")
    }

    /// Right after → or Esc the save of the last photo still runs.
    func testQuitWaitsForAPhotoThatWasLeft() async throws {
        let page = try await openPage(opens: true)
        defer { try? close(page) }
        let engine = try XCTUnwrap(page.environment.engine as? StubEngine), edit = try XCTUnwrap(page.controller.state.edit)
        edit.set(\.light.exposure, to: 1.5)
        page.window.contentView = nil
        XCTAssertNil(page.controller.state.edit)
        try await quit(page.environment)
        XCTAssertEqual(engine.state.withLock { $0.edits[page.ids[0]]?.light.exposure }, 1.5)
    }

    /// The view over the photo takes the click only while a picker is on, and tells where in the photo it was.
    func testAClickOnThePhotoPicks() async throws {
        let page = try await openPage(opens: true)
        defer { try? close(page) }
        let edit = try XCTUnwrap(page.controller.state.edit)
        try await waitUntil("the photo") { edit.frame != nil }
        page.controller.state.panel.show(.edit)
        page.window.layoutIfNeeded()
        let photo = page.controller.imageView
        func click() throws {
            let middle = photo.convert(CGPoint(x: photo.bounds.midX, y: photo.bounds.midY), to: nil)
            let root = try XCTUnwrap(page.window.contentView?.superview)
            guard let target = root.hitTest(root.convert(middle, from: nil)) as? PickerView else { return }
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: middle, modifierFlags: [], timestamp: 0, windowNumber: page.window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
                if type == .leftMouseDown { target.mouseDown(with: event) } else { target.mouseUp(with: event) }
            }
        }
        try click()
        XCTAssertEqual(edit.mixerHue, .red)
        edit.toggle(.mixer)
        try await waitUntil("the click") {
            try click()
            return edit.mixerHue == .blue
        }
        XCTAssertNil(edit.activePicker)
    }

    /// Esc leaves the picker first, and the photo after it.
    func testEscLeavesThePicker() async throws {
        let page = try await openPage()
        defer { try? close(page) }
        let edit = try XCTUnwrap(page.controller.state.edit)
        edit.toggle(.whiteBalance)
        XCTAssertNotNil(edit.activePicker)
        XCTAssertTrue(page.controller.handle(.escape))
        XCTAssertNil(edit.picker)
        XCTAssertNotNil(page.controller.state.edit)
    }
}
