import AppKit
import RollCore
import RollEngine
import XCTest
@testable import Roll

/// ⌘Z and ⇧⌘Z on the open photo, and an edit that goes to another photo.
@MainActor
final class EditHistoryTests: XCTestCase {
    private let toasts = ToastCenter()

    private func model(_ stored: EditRecipe? = nil, id: Int64 = 7) async -> EditPanelModel {
        let model = EditPanelModel(
            assetID: id, service: EditPanelModelTests.FakeEdits(stored: stored), defaults: nil,
            tell: { [toasts] model, notice in toasts.show(notice, of: model) { model } })
        model.onStep = { [toasts] in toasts.dismissEdit() }
        await model.load()
        model.sourceSize = CGSize(width: 6000, height: 4000)
        return model
    }

    private func waitUntil(_ what: String, _ condition: () async -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(5)
        while await !condition() {
            guard ContinuousClock.now < end else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testOneDragIsOneStep() async {
        let model = await model()
        XCTAssertFalse(model.canUndo)
        model.beginAdjusting()
        for step in 1...20 { model.set(\.light.exposure, to: Double(step) / 10) }
        XCTAssertFalse(model.canUndo, "the drag goes on")
        model.undo()
        XCTAssertEqual(model.recipe.light.exposure, 2, "⌘Z during a drag does nothing")
        model.endAdjusting()
        XCTAssertTrue(model.canUndo)
        model.undo()
        XCTAssertEqual(model.recipe, EditRecipe())
        XCTAssertFalse(model.canUndo)
        model.redo()
        XCTAssertEqual(model.recipe.light.exposure, 2)

        // A slider that is held and not moved is no step.
        model.beginAdjusting()
        model.endAdjusting()
        model.undo()
        XCTAssertEqual(model.recipe, EditRecipe())
    }

    /// Each way to change a photo is one step, and the way back ends at the first edit.
    func testUndoAndRedoGoThroughEverything() async {
        var stored = EditRecipe()
        stored.light.exposure = 1
        let model = await model(stored)
        var states = [model.recipe]
        func step(_ what: String, _ body: () -> Void) {
            body()
            XCTAssertNotEqual(model.recipe, states.last, what)
            states.append(model.recipe)
        }
        step("a value") { model.set(\.light.contrast, to: 30) }
        step("a turn") { model.rotate(clockwise: true) }
        step("one crop mode with two changes") {
            model.beginCrop()
            model.pressShape(.ratio(width: 1, height: 1))
            model.setCropPixelRect(CGRect(x: 100, y: 100, width: 900, height: 900))
            model.applyCrop()
        }
        step("a slider of the crop") {
            model.beginCropInteraction(.straightening)
            model.straighten(to: 2)
            model.straighten(to: 4)
            model.endCropInteraction()
        }
        step("lines") {
            model.beginDrawing()
            for x in [500.0, 700] {
                model.pressLine(at: CGPoint(x: x, y: 200), reach: 1)
                model.dragLine(to: CGPoint(x: x + 60, y: 900))
                model.releaseLine()
            }
            model.endDrawing()
        }
        step("one change of several values") {
            model.change {
                $0.color.temperature = 4000
                $0.masks = [EditMask()]
            }
        }
        step("a part") { model.reset(.light) }
        XCTAssertEqual(states.count, 8)

        for state in states.dropLast().reversed() {
            model.undo()
            XCTAssertEqual(model.recipe, state)
        }
        XCTAssertFalse(model.canUndo)
        for state in states.dropFirst() {
            model.redo()
            XCTAssertEqual(model.recipe, state)
        }
        XCTAssertFalse(model.canRedo)
    }

    func testANewStepEmptiesRedo() async {
        let model = await model()
        model.set(\.light.exposure, to: 1)
        model.set(\.light.contrast, to: 20)
        model.undo()
        XCTAssertTrue(model.canRedo)
        model.set(\.light.shadows, to: 5)
        XCTAssertFalse(model.canRedo)
        model.redo()
        XCTAssertEqual(model.recipe.light.shadows, 5)
        XCTAssertEqual(model.recipe.light.contrast, 0)
        model.undo()
        model.undo()
        XCTAssertEqual(model.recipe, EditRecipe())
    }

    func testItKeepsTheLast200Steps() async {
        let model = await model()
        for step in 1...250 { model.set(\.light.exposure, to: Double(step) / 100) }
        var steps = 0
        while model.canUndo {
            model.undo()
            steps += 1
        }
        XCTAssertEqual(steps, 200)
        XCTAssertEqual(model.recipe.light.exposure, 0.5)
    }

    func testCropModeIsOneStepAndEscIsNone() async {
        let model = await model()
        model.set(\.light.exposure, to: 1)
        model.beginCrop()
        model.setCropPixelRect(CGRect(x: 0, y: 0, width: 3000, height: 3000))
        model.cancelCrop()
        model.undo()
        XCTAssertEqual(model.recipe, EditRecipe(), "a crop that was dropped is no step")

        // ⌘Z in crop mode takes back what was done in it.
        model.redo()
        model.beginCrop()
        model.setCropPixelRect(CGRect(x: 0, y: 0, width: 3000, height: 3000))
        XCTAssertTrue(model.canUndo)
        model.undo()
        XCTAssertFalse(model.isCropping)
        XCTAssertTrue(model.recipe.isDefault(.crop))
        XCTAssertEqual(model.recipe.light.exposure, 1)
        model.redo()
        XCTAssertFalse(model.recipe.isDefault(.crop))
    }

    func testUndoAfterResetWithAndWithoutItsMessage() async throws {
        var stored = EditRecipe()
        stored.light.exposure = 1
        let model = await model(stored)
        // With its message.
        await model.resetAll()
        XCTAssertEqual(toasts.current?.text, EditNotice.resetText)
        XCTAssertTrue(toasts.undo())
        try await waitUntil("the edit") { model.recipe == stored }
        XCTAssertFalse(model.canUndo, "the message took back the step itself")
        XCTAssertTrue(model.canRedo)

        // Without: the message went away.
        await model.resetAll()
        toasts.dismiss()
        model.undo()
        XCTAssertEqual(model.recipe, stored)

        // A newer step takes the message away: ⌘Z is about the newest one.
        await model.resetAll()
        model.set(\.light.shadows, to: 10)
        XCTAssertNil(toasts.current)
        model.undo()
        XCTAssertEqual(model.recipe, EditRecipe())
        model.undo()
        XCTAssertEqual(model.recipe, stored)
        await model.flush()
    }

    /// The Undo of a message is about its own step, also when something else is going on by then.
    func testTheUndoOfAMessageDuringCropModeLinesAndADrag() async throws {
        var stored = EditRecipe()
        stored.light.exposure = 1
        let square = CGRect(x: 0, y: 0, width: 3000, height: 3000)
        typealias Later = (what: String, isStep: Bool, start: (EditPanelModel) -> Void)
        let all: [Later] = [
            ("crop mode", true, {
                $0.beginCrop()
                $0.setCropPixelRect(square)
            }),
            ("crop mode without a change", false, { $0.beginCrop() }),
            ("a drag in crop mode", true, {
                $0.beginCrop()
                $0.beginCropInteraction(.resizing)
                $0.setCropPixelRect(square)
            }),
            ("lines", true, { model in
                model.beginDrawing()
                for x in [500.0, 700] {
                    model.pressLine(at: CGPoint(x: x, y: 200), reach: 1)
                    model.dragLine(to: CGPoint(x: x + 60, y: 900))
                    model.releaseLine()
                }
            }),
            ("a slider", true, {
                $0.beginAdjusting()
                $0.set(\.light.contrast, to: 20)
            }),
            ("a slider of the crop", true, {
                $0.beginCropInteraction(.straightening)
                $0.straighten(to: 3)
            }),
            ("a slider that did not move", false, { $0.beginAdjusting() }),
        ]
        for later in all {
            let model = await model(stored)
            await model.resetAll()
            later.start(model)
            let changed = model.recipe
            XCTAssertEqual(changed != EditRecipe(), later.isStep, later.what)
            XCTAssertTrue(toasts.undo(), "\(later.what) goes on, so the message is still there")
            try await waitUntil("the edit after \(later.what)") { model.recipe == stored }
            XCTAssertFalse(model.holdsPhoto, later.what)
            // The button goes up.
            model.endCropInteraction()
            model.endAdjusting()
            XCTAssertFalse(model.isAdjusting, later.what)
            XCTAssertNil(model.cropInteraction, later.what)
            // What was done after the message is a step of its own, and it is not lost.
            if later.isStep {
                model.undo()
                XCTAssertEqual(model.recipe, changed, later.what)
                model.undo()
                XCTAssertEqual(model.recipe, EditRecipe(), later.what)
                model.undo()
            }
            XCTAssertEqual(model.recipe, stored, later.what)
            XCTAssertFalse(model.canUndo, later.what)
            await model.flush()
        }
    }

    /// The message is taken back while the button is still down: what the drag does after that is one more step.
    func testTheRestOfADragAfterTheUndoOfAMessageIsOneStep() async throws {
        var stored = EditRecipe()
        stored.light.exposure = 1
        for isCrop in [false, true] {
            let model = await model(stored)
            func move(to value: Double) { if isCrop { model.straighten(to: value) } else { model.set(\.light.contrast, to: value) } }
            await model.resetAll()
            if isCrop { model.beginCropInteraction(.straightening) } else { model.beginAdjusting() }
            move(to: 2)
            XCTAssertTrue(toasts.undo())
            try await waitUntil("the edit") { model.recipe == stored }
            for value in 3...9 { move(to: Double(value)) }
            if isCrop { model.endCropInteraction() } else { model.endAdjusting() }
            XCTAssertFalse(model.isAdjusting)
            XCTAssertNil(model.cropInteraction)
            XCTAssertNotEqual(model.recipe, stored)
            model.undo()
            XCTAssertEqual(model.recipe, stored)
            await model.flush()
        }
    }

    /// A newer step takes away only the messages of the edit: the others are the way back for something else.
    func testAStepLeavesTheOtherMessages() async {
        let model = await model()
        for text in ["12 presets are in", "\u{201C}Quiet\u{201D} is deleted", "2 photos deleted"] {
            toasts.show(text) {}
            model.set(\.light.exposure, to: model.recipe.light.exposure + 0.1)
            XCTAssertEqual(toasts.current?.text, text)
        }
        var other = EditRecipe()
        other.light.contrast = 10
        model.paste(other)
        XCTAssertEqual(toasts.current?.text, EditNotice.pastedText)
        model.set(\.light.shadows, to: 5)
        XCTAssertNil(toasts.current)
    }

    /// The next photo cuts a drag off: its end never comes.
    func testADragEndsWithItsPhoto() async {
        let model = await model()
        model.beginAdjusting()
        model.set(\.light.exposure, to: 1)
        await model.flush()
        XCTAssertFalse(model.isAdjusting)
        model.beginCropInteraction(.straightening)
        model.straighten(to: 2)
        await model.flush()
        XCTAssertFalse(model.isAdjusting)
        XCTAssertNil(model.cropInteraction)
        // Two steps, and the next drag is one again.
        model.beginAdjusting()
        for value in 1...9 { model.set(\.light.contrast, to: Double(value)) }
        model.endAdjusting()
        var steps = 0
        while model.canUndo {
            model.undo()
            steps += 1
        }
        XCTAssertEqual(steps, 3)
    }

    func testAResetThatFailsIsNoStep() async {
        actor Broken: EditService {
            struct No: Error {}
            func edit(assetID: Int64) async throws -> EditRecipe? {
                var recipe = EditRecipe()
                recipe.light.exposure = 1
                return recipe
            }
            func saveEdit(assetID: Int64, recipe: EditRecipe) async throws {}
            func revertEdit(assetID: Int64) async throws { throw No() }
        }
        let model = EditPanelModel(assetID: 7, service: Broken(), defaults: nil)
        await model.load()
        await model.resetAll()
        XCTAssertEqual(model.recipe.light.exposure, 1)
        XCTAssertFalse(model.canUndo)
    }

    func testUndoSavesAndShowsWhatItChanged() async {
        let edits = EditPanelModelTests.FakeEdits()
        let model = EditPanelModel(assetID: 7, service: edits, defaults: nil)
        await model.load()
        let mask = EditMask()
        model.set(\.light.exposure, to: 1)
        model.change { $0.masks = [mask] }
        model.mask.selected = mask.id
        model.undo()
        XCTAssertNil(model.mask.selected, "the mask is gone")
        model.toggleVisibility(.light)
        model.undo()
        XCTAssertFalse(model.isHidden(.light))
        model.redo()
        await model.flush()
        let saved = await edits.stored
        XCTAssertEqual(saved?.light.exposure, 1)
    }

    // MARK: ⌘Z in the window

    /// A photo was deleted, and the next one is changed while the message is still there.
    func testCommandZIsAboutTheNewerOfTheMessageAndTheChange() async {
        let window = MainWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.toasts = toasts
        let model = await model()
        model.sourceSize = CGSize(width: 600, height: 400)
        window.undoTarget = { .photo(model) }
        var undone = 0
        func delete() { toasts.show("1 photo deleted") { undone += 1 } }
        func undo() { XCTAssertTrue(window.tryToPerform(Selector(("undo:")), with: nil)) }

        delete()
        model.set(\.light.exposure, to: 1)
        undo()
        XCTAssertEqual(model.recipe, EditRecipe())
        XCTAssertEqual(undone, 0, "the photo stays deleted")
        XCTAssertNotNil(toasts.current?.undo, "the arrow is still there")
        // Nothing of the photo is left to take back.
        undo()
        XCTAssertEqual(undone, 1)
        XCTAssertNil(toasts.current)

        // A crop that is not done is a change too.
        delete()
        model.pressShape(.ratio(width: 1, height: 1))
        undo()
        XCTAssertEqual(model.recipe, EditRecipe())
        XCTAssertFalse(model.isCropping)
        XCTAssertEqual(undone, 1)

        // While the button is down on a slider nothing goes back.
        delete()
        model.beginAdjusting()
        model.set(\.light.exposure, to: 0.5)
        undo()
        XCTAssertEqual(model.recipe.light.exposure, 0.5)
        XCTAssertEqual(undone, 1)
        model.endAdjusting()

        // The arrow is about the photo that was deleted.
        XCTAssertTrue(toasts.undo())
        XCTAssertEqual(undone, 2)
        XCTAssertEqual(model.recipe.light.exposure, 0.5)
    }

    func testCommandZIsTypingThenTheMessageThenThePhoto() async {
        let window = MainWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.toasts = toasts
        let model = await model()
        window.undoTarget = { .photo(model) }
        let undoItem = NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        func undo() { XCTAssertTrue(window.tryToPerform(Selector(("undo:")), with: nil)) }
        func redo() { XCTAssertTrue(window.tryToPerform(Selector(("redo:")), with: nil)) }
        XCTAssertFalse(window.validateMenuItem(undoItem))
        XCTAssertFalse(window.validateMenuItem(redoItem))

        model.set(\.light.exposure, to: 1)
        XCTAssertTrue(window.validateMenuItem(undoItem))
        var undone = 0
        toasts.show("2 photos deleted") { undone += 1 }
        undo()
        XCTAssertEqual(undone, 1, "the message is first")
        XCTAssertEqual(model.recipe.light.exposure, 1)

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 22))
        window.contentView?.addSubview(field)
        window.makeFirstResponder(field)
        undo()
        XCTAssertEqual(model.recipe.light.exposure, 1, "typing keeps ⌘Z")
        window.makeFirstResponder(nil)
        undo()
        XCTAssertEqual(model.recipe.light.exposure, 0)
        XCTAssertFalse(window.validateMenuItem(undoItem))
        XCTAssertTrue(window.validateMenuItem(redoItem))
        redo()
        XCTAssertEqual(model.recipe.light.exposure, 1)
    }

    /// In the importer the edits of the photo come before the piles: K and S go on to the next photo.
    func testCommandZInTheImporterTakesTheEditBackBeforeThePile() async throws {
        let environment = AppEnvironment(engine: PreviewEngine())
        environment.presets = PresetsModel(store: SamplePresetStore(), toasts: environment.toasts, defaults: nil)
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.orderBack(nil)
        let controller = ImportReviewController(environment: environment, cardID: PreviewEngine.cardID)
        window.contentView = controller.view
        defer {
            window.contentView = nil
            window.close()
        }
        func press(_ key: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags = []) throws {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: key, charactersIgnoringModifiers: key,
                isARepeat: false, keyCode: code)))
        }
        try await waitUntil("the photo") { controller.openEdit?.isLoaded == true }
        let selection = try XCTUnwrap(controller.state.selection)
        // Two photos after each other: a video has no edit.
        let index = try XCTUnwrap(selection.items.indices.dropLast().first { index in
            selection.items[index...(index + 1)].allSatisfy { $0.kind == .photo }
        })
        let first = selection.items[index].id
        selection.show(first)
        try await waitUntil("the first photo") { selection.current?.id == first && controller.openEdit?.isLoaded == true }
        try press("k", 40)
        try await waitUntil("the next photo") { selection.current?.id != first && controller.openEdit?.isLoaded == true }
        let edit = try XCTUnwrap(controller.openEdit)
        edit.set(\.light.exposure, to: 1)
        try press("z", 6, .command)
        XCTAssertEqual(edit.recipe.light.exposure, 0)
        XCTAssertNotEqual(selection.current?.id, first)
        try press("Z", 6, [.command, .shift])
        XCTAssertEqual(edit.recipe.light.exposure, 1)
        try press("z", 6, .command)
        // A message that is older than the change comes after it.
        var undone = 0
        environment.toasts.show("A message") { undone += 1 }
        edit.set(\.light.exposure, to: 1)
        try press("z", 6, .command)
        XCTAssertEqual(edit.recipe.light.exposure, 0)
        XCTAssertEqual(undone, 0)
        try press("z", 6, .command)
        XCTAssertEqual(undone, 1)
        XCTAssertNotEqual(selection.current?.id, first)
        // During a drag the keys do nothing: not the edit, and not the pile.
        edit.beginAdjusting()
        edit.set(\.light.exposure, to: 2)
        try press("z", 6, .command)
        try press("Z", 6, [.command, .shift])
        XCTAssertEqual(edit.recipe.light.exposure, 2)
        XCTAssertNotEqual(selection.current?.id, first)
        edit.endAdjusting()
        try press("z", 6, .command)
        XCTAssertEqual(edit.recipe.light.exposure, 0)
        try press("z", 6, .command)
        XCTAssertEqual(selection.current?.id, first, "then the pile")
    }

    // MARK: Copy and paste

    /// ⌘V while the button is still down: what the drag does after that is one more step.
    func testAPasteInADragLeavesOneStepForTheRest() async throws {
        var copy = EditRecipe()
        copy.color.saturation = 30
        for isCrop in [false, true] {
            let model = await model()
            func move(to value: Double) { if isCrop { model.straighten(to: value) } else { model.set(\.light.contrast, to: value) } }
            if isCrop { model.beginCropInteraction(.straightening) } else { model.beginAdjusting() }
            move(to: 2)
            model.paste(copy)
            let pasted = model.recipe
            XCTAssertEqual(pasted.color.saturation, 30)
            for value in 3...9 { move(to: Double(value)) }
            if isCrop { model.endCropInteraction() } else { model.endAdjusting() }
            XCTAssertFalse(model.isAdjusting)
            XCTAssertNotEqual(model.recipe, pasted)
            model.undo()
            XCTAssertEqual(model.recipe, pasted)
            await model.flush()
        }
    }

    func testCopyLeavesCropAndMasks() async throws {
        let mask = EditMask()
        let one = await model()
        XCTAssertNil(one.copiedEdit, "nothing to copy")
        one.rotate(clockwise: true)
        one.change { $0.masks = [mask] }
        XCTAssertNil(one.copiedEdit, "a crop and a mask alone are nothing to copy")
        one.set(\.light.exposure, to: 1)
        one.set(\.mixer[.blue].saturation, to: 40)
        let copy = try XCTUnwrap(one.copiedEdit)
        XCTAssertTrue(copy.isDefault(.crop))
        XCTAssertTrue(copy.masks.isEmpty)

        let own = EditMask()
        let other = await model(id: 8)
        other.set(\.crop.flipped, to: true)
        other.set(\.light.shadows, to: 50)
        other.change { $0.masks = [own] }
        let before = other.recipe
        other.paste(copy)
        XCTAssertEqual(other.recipe.light.exposure, 1)
        XCTAssertEqual(other.recipe.light.shadows, 0, "the copied edit takes the place of the old one")
        XCTAssertEqual(other.recipe.mixer[.blue].saturation, 40)
        XCTAssertTrue(other.recipe.crop.flipped)
        XCTAssertEqual(other.recipe.masks, [own])
        XCTAssertEqual(toasts.current?.text, "Edit pasted")
        XCTAssertTrue(toasts.undo())
        try await waitUntil("the edit of before") { other.recipe == before }

        // The same edit once more changes nothing, so there is nothing to take back.
        other.redo()
        other.paste(copy)
        XCTAssertEqual(toasts.current?.text, "Edit pasted")
        XCTAssertNil(toasts.current?.undo)
    }
}
