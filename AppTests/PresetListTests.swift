import AppKit
import RollCore
import SwiftUI
import XCTest
@testable import Roll

/// The Presets part: the list, trying one, saving, importing and deleting.
@MainActor
final class PresetListTests: XCTestCase {
    private let toasts = ToastCenter()
    private let store = SamplePresetStore()

    private func presets() async -> PresetsModel {
        let presets = PresetsModel(store: store, toasts: toasts, defaults: nil)
        await presets.load()
        return presets
    }

    private func model(_ stored: EditRecipe? = nil, edits: EditPanelModelTests.FakeEdits? = nil) async -> EditPanelModel {
        let model = EditPanelModel(
            assetID: 7, service: edits ?? EditPanelModelTests.FakeEdits(stored: stored), debounce: .milliseconds(10), defaults: nil)
        await model.load()
        model.sourceSize = CGSize(width: 6000, height: 4000)
        return model
    }

    private func preset(_ name: String, group: String = Preset.ownGroup, exposure: Double = 0.5) -> Preset {
        var values = PresetValues()
        values.light.exposure = exposure
        return Preset(name: name, group: group, values: values)
    }

    private func waitUntil(_ what: String, _ condition: () async -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(5)
        while await !condition() {
            guard ContinuousClock.now < end else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: The list

    func testTheGroups() async throws {
        let presets = await presets()
        XCTAssertEqual(presets.groups.last?.name, "Album")
        XCTAssertEqual(presets.groups.last?.presets.first?.name, "None")
        try await store.savePresets([preset("My winter"), preset("Harbour", group: "Winter pack"), preset("Late sun", group: "Winter pack")])
        await presets.load()
        XCTAssertEqual(presets.groups.map(\.name), ["Yours", "Winter pack", "Album"])
        XCTAssertEqual(presets.groups[1].presets.map(\.name), ["Harbour", "Late sun"])
        XCTAssertTrue(presets.canDelete(presets.groups[1].presets[0]))
        for preset in presets.groups[2].presets { XCTAssertFalse(presets.canDelete(preset), preset.name) }
        // An imported group can have the name of Album's own.
        try await store.savePresets([preset("Mine", group: "Album")])
        await presets.load()
        XCTAssertEqual(Set(presets.groups.map(\.id)).count, presets.groups.count)
    }

    // MARK: Trying

    func testTryingPresetsDoesNotAddUp() async {
        let model = await model()
        model.set(\.light.exposure, to: 0.3)
        let own = model.recipe
        let list = [preset("One", exposure: 1), preset("Two", exposure: -1), preset("Three", exposure: 2)]
        for preset in list {
            model.press(preset)
            XCTAssertEqual(model.recipe.preset, AppliedPreset(preset))
        }
        XCTAssertEqual(model.recipe.light, own.light, "the sliders stay the user's own")
        // The used one again takes it away.
        model.press(list[2])
        XCTAssertEqual(model.recipe, own)
        model.press(list[0])
        model.press(.none)
        XCTAssertEqual(model.recipe, own)
        // Each one is a step.
        model.undo()
        XCTAssertEqual(model.recipe.preset?.name, "One")
    }

    func testThePointerOnAPresetSavesNothing() async throws {
        let edits = EditPanelModelTests.FakeEdits()
        let model = await model(edits: edits)
        let one = preset("One"), two = preset("Two")
        model.point(at: one, isOver: true)
        XCTAssertEqual(model.previewRecipe.preset?.name, "One")
        XCTAssertNil(model.recipe.preset)
        // The next one can get the pointer before this one loses it.
        model.point(at: two, isOver: true)
        model.point(at: one, isOver: false)
        XCTAssertEqual(model.previewRecipe.preset?.name, "Two")
        model.point(at: two, isOver: false)
        XCTAssertNil(model.previewRecipe.preset)
        XCTAssertFalse(model.canUndo)
        XCTAssertFalse(model.hasEdits)
        try await Task.sleep(for: .milliseconds(60))
        let saves = await edits.started
        XCTAssertEqual(saves, 0)

        // With a preset on: "None" shows the photo without it, and the used one shows with its amount.
        model.press(one)
        model.setPresetAmount(40)
        XCTAssertEqual(model.previewRecipe.preset?.amount, 40)
        model.point(at: .none, isOver: true)
        XCTAssertTrue(model.previewRecipe.isDefault(.preset))
        model.point(at: one, isOver: true)
        XCTAssertEqual(model.previewRecipe.preset?.amount, 40)
        // After a click the photo shows the edit, also when that took the preset away.
        model.press(one)
        XCTAssertNil(model.previewRecipe.preset)
        // The original is the original, whatever is under the pointer.
        model.set(\.light.exposure, to: 1)
        model.point(at: two, isOver: true)
        model.showBefore(true)
        XCTAssertNil(model.previewRecipe.preset)
    }

    func testTheAmountIsOneStep() async {
        let model = await model()
        model.press(preset("One"))
        model.beginAdjusting()
        for amount in stride(from: 90.0, through: 30, by: -10) { model.setPresetAmount(amount) }
        model.endAdjusting()
        XCTAssertEqual(model.recipe.preset?.amount, 30)
        model.undo()
        XCTAssertEqual(model.recipe.preset?.amount, 100)
    }

    func testADeletedPresetStaysOnThePhoto() async throws {
        let mine = preset("My winter")
        try await store.savePresets([mine])
        let presets = await presets()
        let model = await model()
        model.press(mine)
        await presets.delete(mine)
        XCTAssertFalse(presets.groups.contains { $0.presets.contains(mine) })
        XCTAssertEqual(model.recipe.preset?.values, mine.values)
        XCTAssertEqual(toasts.current?.text, "\u{201C}My winter\u{201D} is deleted")
        XCTAssertTrue(toasts.undo())
        try await waitUntil("the preset") { presets.groups.first?.presets == [mine] }
    }

    /// The trash icon is only there under the pointer: VoiceOver has an action for it.
    func testVoiceOverCanDeleteAPreset() async throws {
        try await store.savePresets([preset("My winter")])
        let presets = await presets(), model = await model()
        let host = NSHostingView(rootView: ScrollViewReader { scroll in
            PresetList(model: model, presets: presets, isReady: false, scroll: scroll)
        })
        host.frame = CGRect(x: 0, y: 0, width: 300, height: 900)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = host
        window.orderBack(nil)
        // SwiftUI makes its elements only for somebody who asks for them, as VoiceOver does.
        NSApp.setValue(true, forKey: "accessibilityEnhancedUserInterface")
        defer {
            NSApp.setValue(false, forKey: "accessibilityEnhancedUserInterface")
            window.close()
        }
        host.layoutSubtreeIfNeeded()

        // Its elements answer to the names of `NSAccessibilityProtocol`, but they do not have the protocol.
        func value<T>(_ key: String, _ element: NSObject) -> T? {
            element.responds(to: Selector(key)) ? element.value(forKey: key) as? T : nil
        }
        func tile(_ name: String, in element: NSObject) -> NSObject? {
            if value("accessibilityLabel", element) == name, value("accessibilityRole", element) == NSAccessibility.Role.button.rawValue {
                return element
            }
            let children: [NSObject] = value("accessibilityChildren", element) ?? []
            return children.lazy.compactMap { tile(name, in: $0) }.first
        }
        func actions(_ name: String) throws -> [NSAccessibilityCustomAction] {
            value("accessibilityCustomActions", try XCTUnwrap(tile(name, in: host))) ?? []
        }
        try await waitUntil("the tiles") { tile("My winter", in: host) != nil }
        XCTAssertEqual(try actions("My winter").map(\.name), ["Delete preset"])
        XCTAssertEqual(try actions("None").map(\.name), [], "the ones of Album stay")
        XCTAssertEqual(try actions("My winter").first?.handler?(), true)
        try await waitUntil("the message") { toasts.current?.text == "\u{201C}My winter\u{201D} is deleted" }
        XCTAssertFalse(presets.groups.contains { $0.name == "Yours" })
    }

    // MARK: Saving

    func testSaveAsPresetIsOffWhenThereIsNothingToSave() async throws {
        let presets = await presets()
        let model = await model()
        XCTAssertNil(presets.values(toSave: model.recipe, info: nil))
        model.rotate(clockwise: true)
        model.set(\.optics.lensCorrection, to: false)
        model.change { $0.masks = [EditMask()] }
        XCTAssertNil(presets.values(toSave: model.recipe, info: nil), "a preset has no crop, mask or lens")

        // A preset that is used as it is, is in the list already.
        let film = try XCTUnwrap(presets.groups.last?.presets.last)
        model.press(film)
        XCTAssertNil(presets.values(toSave: model.recipe, info: nil))
        model.setPresetAmount(50)
        XCTAssertNotNil(presets.values(toSave: model.recipe, info: nil))
        model.press(film)
        model.press(film)
        XCTAssertEqual(model.recipe.preset?.amount, 100)
        model.set(\.light.contrast, to: 20)
        let values = try XCTUnwrap(presets.values(toSave: model.recipe, info: nil))
        XCTAssertEqual(values.light.contrast, 20)
        XCTAssertEqual(values.look, film.values.look, "the preset is a part of what the photo shows")
        XCTAssertEqual(values.saturation, film.values.saturation)

        await presets.save(name: "  ", values: values)
        XCTAssertEqual(presets.groups.count, 1, "a preset needs a name")
        await presets.save(name: " Quiet ", values: values)
        XCTAssertEqual(presets.groups.first?.name, "Yours")
        XCTAssertEqual(presets.groups.first?.presets.map(\.name), ["Quiet"])
        XCTAssertEqual(presets.groups.first?.presets.first?.values.light.contrast, 20)
        XCTAssertEqual(toasts.current?.text, "\u{201C}Quiet\u{201D} is in Yours")
        XCTAssertTrue(toasts.undo())
        try await waitUntil("the list of before") { presets.groups.count == 1 }
    }

    // MARK: Importing

    private func imported(_ files: [LightroomPreset?]) async throws -> (PresetsModel, String?) {
        await store.setFiles(files)
        let presets = await presets()
        await presets.importFiles([URL(filePath: "/tmp/folder")])
        return (presets, toasts.current?.text)
    }

    private func file(_ name: String, group: String? = "Winter pack", exposure: Double = 1, missing: [String] = []) -> LightroomPreset {
        var values = PresetValues()
        values.light.exposure = exposure
        return .preset(name: name, group: group, values: values, missing: missing)
    }

    func testImportSaysWhatCameIn() async throws {
        var (presets, text) = try await imported((1...12).map { file("Preset \($0)") })
        XCTAssertEqual(text, "12 presets are in")
        XCTAssertEqual(presets.groups.first?.presets.count, 12)
        XCTAssertTrue(toasts.undo())
        try await waitUntil("the list of before") { presets.groups.count == 1 }

        (presets, text) = try await imported([file("One", group: nil)])
        XCTAssertEqual(text, "1 preset is in")
        XCTAssertEqual(presets.groups.first?.name, "Imported")

        (_, text) = try await imported((1...12).map { file("Preset \($0)") } + [nil, nil, .profile(name: "Portra")])
        XCTAssertEqual(text, "12 presets are in. Album cannot use 3 others.")
        (_, text) = try await imported([file("One"), nil])
        XCTAssertEqual(text, "1 preset is in. Album cannot use 1 other.")
        (_, text) = try await imported([.profile(name: "Portra")])
        XCTAssertEqual(text, "This is an Adobe profile, not a preset. Only Adobe apps can read it.")
        XCTAssertNil(toasts.current?.undo)
        (_, text) = try await imported([nil])
        XCTAssertEqual(text, "This file is not a Lightroom preset.")
        (_, text) = try await imported([.preset(name: "Only a mask", group: nil, values: PresetValues(), missing: ["a mask"])])
        XCTAssertEqual(text, "This preset has only a mask. Album cannot use it.")
        (_, text) = try await imported([nil, .profile(name: "Portra")])
        XCTAssertEqual(text, "Album cannot use these 2 files.")
        (_, text) = try await imported([])
        XCTAssertEqual(text, "No Lightroom presets here")
    }

    /// The same files once more take the place of the first ones, and Undo gives those back.
    func testImportingTwiceDoesNotDoubleTheList() async throws {
        _ = try await imported([file("One", exposure: 1)])
        let (presets, _) = try await imported([file("One", exposure: 2), file("Two")])
        XCTAssertEqual(presets.groups.first?.presets.map(\.name), ["One", "Two"])
        XCTAssertEqual(presets.groups.first?.presets.first?.values.light.exposure, 2)
        XCTAssertTrue(toasts.undo())
        try await waitUntil("the first ones") {
            presets.groups.first?.presets.map(\.name) == ["One"] && presets.groups.first?.presets.first?.values.light.exposure == 1
        }
    }

    /// The Undo of an import that does not work loses nothing.
    func testTheUndoOfAnImportSavesTheFirstOnesBeforeItDeletes() async throws {
        _ = try await imported([file("One", exposure: 1)])
        let (presets, _) = try await imported([file("One", exposure: 2), file("Two")])
        await store.setFull(true)
        XCTAssertTrue(toasts.undo())
        try await waitUntil("the answer") { toasts.current?.text == "The presets could not be saved" }
        await presets.load()
        XCTAssertEqual(presets.groups.first?.presets.map(\.name), ["One", "Two"])
    }

    func testTheLineOfWhatIsMissing() async throws {
        let (presets, _) = try await imported([file("One", missing: ["an Adobe profile", "a mask", "point colour"]), file("Two")])
        let one = try XCTUnwrap(presets.groups.first?.presets.first), two = try XCTUnwrap(presets.groups.first?.presets.last)
        XCTAssertNil(presets.missing(in: nil))
        XCTAssertNil(presets.missing(in: AppliedPreset(two)))
        XCTAssertEqual(
            presets.missing(in: AppliedPreset(one)),
            "Lightroom also uses an Adobe profile, a mask and point colour here. Album leaves that out.")
    }

    // MARK: Pictures

    /// One after the other, only for what is on the screen, and again when the edit under them changed.
    func testThePictures() async throws {
        let one = preset("One"), two = preset("Two"), three = preset("Three")
        var drawn: [EditRecipe] = [], running = 0, most = 0
        let picture = try XCTUnwrap(SamplePictures.plain())
        let pictures = PresetPictures()
        var edit = EditRecipe()
        edit.light.exposure = 1
        pictures.start(edit: edit) { recipe in
            running += 1
            most = max(most, running)
            try? await Task.sleep(for: .milliseconds(5))
            running -= 1
            drawn.append(recipe)
            return picture
        }
        for preset in [one, two, three, .none] { pictures.show(preset) }
        // Away before its turn.
        pictures.hide(three)
        try await waitUntil("the pictures") { drawn.count == 3 }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(drawn.map { $0.preset?.name }, ["One", "Two", nil])
        XCTAssertEqual(most, 1)
        XCTAssertTrue(drawn.allSatisfy { $0.light.exposure == 1 }, "with the photo's own edit")
        XCTAssertNotNil(pictures[one])
        XCTAssertNil(pictures[three])

        // The preset that is used, and its amount, change no picture.
        edit.preset = AppliedPreset(two, amount: 40)
        pictures.edit = edit
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(drawn.count, 3)
        edit.light.exposure = 2
        pictures.edit = edit
        try await waitUntil("the new pictures") { drawn.count == 6 }
        XCTAssertNotNil(pictures[one], "the old one stays until the new one is there")
        XCTAssertEqual(drawn.last?.light.exposure, 2)

        pictures.show(three)
        pictures.stop()
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertNil(pictures[three], "the list is gone")
    }

    /// The same preset imported again, and the Undo of that: the same place in the list, another look.
    func testThePictureOfAPresetThatChanged() async throws {
        let first = preset("One", exposure: 1)
        var second = first
        second.values.light.exposure = 2
        var drawn: [Double?] = []
        let picture = try XCTUnwrap(SamplePictures.plain())
        let pictures = PresetPictures()
        pictures.start(edit: EditRecipe()) { recipe in
            drawn.append(recipe.preset?.values.light.exposure)
            return picture
        }
        pictures.show(first)
        try await waitUntil("the picture") { drawn == [1] }
        pictures.show(first)
        pictures.show(second)
        try await waitUntil("the new picture") { drawn == [1, 2] }
        pictures.show(first)
        try await waitUntil("the picture of before") { drawn == [1, 2, 1] }
        // Another edit draws it once: it is in the list once.
        var edit = EditRecipe()
        edit.light.contrast = 5
        pictures.edit = edit
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(drawn, [1, 2, 1, 1])
    }

    // MARK: The part of the panel

    func testPresetsLeavesTheMasksAndStaysForTheNextPhoto() async {
        let presets = await presets()
        let model = await model()
        model.presets = presets
        let mask = EditMask()
        model.change { $0.masks = [mask] }
        model.mask.selected = mask.id
        model.mask.tool = .brush
        XCTAssertFalse(model.showsPresets)
        model.show(.presets)
        XCTAssertTrue(model.showsPresets)
        XCTAssertNil(model.mask.selected)
        XCTAssertNil(model.mask.tool)
        // Crop mode has its own tools.
        model.beginCrop()
        XCTAssertFalse(model.showsPresets)
        model.applyCrop()
        XCTAssertTrue(model.showsPresets)

        let next = await self.model()
        next.presets = presets
        XCTAssertTrue(next.showsPresets)
        model.point(at: preset("One"), isOver: true)
        model.show(.edit)
        XCTAssertNil(model.previewPreset)
    }

    func testThePartIsRememberedLikeThePanel() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "PresetListTests"))
        defer { defaults.removePersistentDomain(forName: "PresetListTests") }
        let first = PresetsModel(store: store, toasts: toasts, defaults: defaults)
        XCTAssertEqual(first.part, .edit)
        first.part = .presets
        XCTAssertEqual(PresetsModel(store: store, toasts: toasts, defaults: defaults).part, .presets)
    }
}

enum SamplePictures {
    /// One colour, `size` pixels wide and high.
    static func plain(_ red: Double = 0.5, _ green: Double = 0.5, _ blue: Double = 0.5, size: Int = 32) -> CGImage? {
        let context = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        context?.setFillColor(red: red, green: green, blue: blue, alpha: 1)
        context?.fill(CGRect(x: 0, y: 0, width: size, height: size))
        return context?.makeImage()
    }
}

extension CGImage {
    var jpeg: Data? { NSBitmapImageRep(cgImage: self).representation(using: .jpeg, properties: [.compressionFactor: 0.95]) }
}
