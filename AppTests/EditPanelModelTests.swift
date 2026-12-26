import Foundation
import RollCore
import RollEngine
import XCTest
@testable import Roll

@MainActor
final class EditPanelModelTests: XCTestCase {
    /// Records the edit calls.
    actor FakeEdits: EditService {
        var stored: EditRecipe?
        var saved: [EditRecipe] = []
        var reverts = 0
        /// Saves that started (a slow save can still be running).
        var started = 0
        /// How long each save takes; a cancelled save throws `CancellationError`, like a real call.
        let saveDelay: Duration?

        init(stored: EditRecipe? = nil, saveDelay: Duration? = nil) {
            self.stored = stored
            self.saveDelay = saveDelay
        }

        func edit(assetID: Int64) async -> EditRecipe? { stored }
        func store(_ recipe: EditRecipe?) { stored = recipe }

        func saveEdit(assetID: Int64, recipe: EditRecipe) async throws {
            started += 1
            if let saveDelay { try await Task.sleep(for: saveDelay) }
            saved.append(recipe)
            stored = recipe.isIdentity ? nil : recipe
        }

        func revertEdit(assetID: Int64) async throws {
            reverts += 1
            stored = nil
        }
    }

    private func waitUntil(
        timeout: Duration = .seconds(3), _ what: String, _ condition: () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("timed out waiting for \(what)")
    }

    func testSliderBurstSavesOncePer400Milliseconds() async throws {
        let edits = FakeEdits()
        var savedCallbacks = 0
        let model = EditPanelModel(assetID: 7, service: edits, onSaved: { savedCallbacks += 1 })
        await model.load()
        XCTAssertEqual(model.debounce, .milliseconds(400))

        model.beginAdjusting()
        for step in 1...10 {
            model.set(\.light.exposure, to: Double(step) / 10)
            try await Task.sleep(for: .milliseconds(20))
        }
        model.endAdjusting()
        let duringBurst = await edits.saved.count
        XCTAssertEqual(duringBurst, 0, "nothing is saved while the burst goes on")

        try await waitUntil("the save") { await edits.saved.count == 1 }
        try await Task.sleep(for: .milliseconds(500))
        var expected = EditRecipe()
        expected.light.exposure = 1
        let saved = await edits.saved
        XCTAssertEqual(saved, [expected], "one save with the last value")
        XCTAssertEqual(savedCallbacks, 1)
        XCTAssertTrue(model.hasEdits)

        // A second burst gives a second save.
        model.set(\.color.saturation, to: -20)
        model.set(\.color.saturation, to: -40)
        try await waitUntil("the second save") { await edits.saved.count == 2 }
        let last = await edits.saved.last
        XCTAssertEqual(last?.color.saturation, -40)
    }

    /// The library takes a paste back while the photo is open.
    func testAnEditFromOutsideShowsUnlessTheUserChangesIt() async throws {
        func exposure(_ value: Double) -> EditRecipe {
            var recipe = EditRecipe()
            recipe.light.exposure = value
            return recipe
        }
        let edits = FakeEdits(stored: exposure(1), saveDelay: .milliseconds(200))
        let model = EditPanelModel(assetID: 7, service: edits, debounce: .milliseconds(20))
        await model.load()
        await edits.store(nil)
        await model.loadAgain()
        XCTAssertEqual(model.recipe, EditRecipe())
        XCTAssertFalse(model.hasEdits)

        // A change that waits, and one that is being saved: the engine still has the old edit.
        model.set(\.light.exposure, to: 2)
        await model.loadAgain()
        XCTAssertEqual(model.recipe, exposure(2))
        try await waitUntil("the save starts") { await edits.started == 1 }
        await model.loadAgain()
        XCTAssertEqual(model.recipe, exposure(2))
        try await waitUntil("the save") { await edits.saved == [exposure(2)] }

        // Nor in crop mode.
        await model.flush()
        await edits.store(exposure(3))
        model.sourceSize = CGSize(width: 6000, height: 4000)
        model.beginCrop()
        await model.loadAgain()
        XCTAssertEqual(model.recipe, exposure(2))
    }

    /// The original is only in the backup and the Mac is offline: the engine saves the edit and says that its thumbnails wait.
    func testAnEditWithoutNewThumbnailsIsSaved() async throws {
        actor Offline: EditService {
            private(set) var stored: EditRecipe?
            func edit(assetID: Int64) async -> EditRecipe? { stored }
            func store(_ recipe: EditRecipe?) { stored = recipe }
            func saveEdit(assetID: Int64, recipe: EditRecipe) async throws {
                stored = recipe.isIdentity ? nil : recipe
                throw EditError.thumbnailsFailed("no network")
            }
            func revertEdit(assetID: Int64) async throws { try await saveEdit(assetID: assetID, recipe: EditRecipe()) }
        }
        let edits = Offline()
        var notices: [EditNotice] = []
        let model = EditPanelModel(
            assetID: 7, service: edits, debounce: .milliseconds(5), defaults: nil, tell: { notices.append($1) })
        await model.load()
        model.set(\.light.exposure, to: 1)
        await model.flush()
        XCTAssertEqual(model.errorText, "The edit is saved. Album updates the thumbnails when the original is available. (no network)")
        XCTAssertTrue(model.hasEdits)
        // So the library can take a paste back here too.
        var other = EditRecipe()
        other.light.contrast = 30
        await edits.store(other)
        await model.loadAgain()
        XCTAssertEqual(model.recipe, other)

        // "Reset" too: the edit is gone.
        await model.resetAll()
        XCTAssertEqual(model.recipe, EditRecipe())
        XCTAssertFalse(model.hasEdits)
        XCTAssertEqual(notices, [.reset(previous: other)])
        model.undo()
        XCTAssertEqual(model.recipe, other)
    }

    /// The steps of before lead to edits that nobody has any more.
    func testAnEditFromOutsideEndsTheSteps() async throws {
        let edits = FakeEdits(stored: nil)
        let model = EditPanelModel(assetID: 7, service: edits, debounce: .milliseconds(5))
        await model.load()
        model.set(\.light.contrast, to: 5)
        await model.flush()
        XCTAssertTrue(model.canUndo)
        await edits.store(nil)
        await model.loadAgain()
        XCTAssertEqual(model.recipe, EditRecipe())
        XCTAssertFalse(model.canUndo)
    }

    /// The engine keeps nothing for a preset with an amount of 0. The answer to that save is no edit from outside.
    func testAmountAtZeroKeepsThePresetAndTheSteps() async throws {
        let model = EditPanelModel(assetID: 7, service: FakeEdits(), debounce: .milliseconds(20))
        await model.load()
        let preset = try XCTUnwrap(AlbumPresets.all.first { !$0.values.isDefault })
        model.change { $0.preset = AppliedPreset(preset) }
        await model.flush()

        // In the middle of the drag, and after it.
        model.beginAdjusting()
        model.setPresetAmount(40)
        model.setPresetAmount(0)
        try await waitUntil("the save") { !model.hasEdits }
        await model.loadAgain()
        XCTAssertEqual(model.recipe.preset?.amount, 0)
        model.setPresetAmount(30)
        model.setPresetAmount(0)
        model.endAdjusting()
        await model.flush()
        await model.loadAgain()
        XCTAssertEqual(model.recipe.preset?.amount, 0)
        model.undo()
        XCTAssertEqual(model.recipe.preset?.amount, 100, "the drag is one step")
        model.undo()
        XCTAssertEqual(model.recipe, EditRecipe())
    }

    func testEyeToggleChangesPreviewButNotSavedRecipe() async throws {
        var stored = EditRecipe()
        stored.light.exposure = 1
        stored.color.vibrance = 30
        let edits = FakeEdits(stored: stored)
        let model = EditPanelModel(assetID: 7, service: edits)
        await model.load()
        XCTAssertEqual(model.recipe, stored)
        XCTAssertEqual(model.previewRecipe, stored)

        model.toggleVisibility(.light)
        XCTAssertTrue(model.isHidden(.light))
        XCTAssertFalse(model.previewRecipe.light.enabled)
        XCTAssertTrue(model.previewRecipe.color.enabled)
        XCTAssertEqual(model.recipe, stored, "the eye toggle changes only the preview")
        try await Task.sleep(for: .milliseconds(600))
        let saves = await edits.saved.count
        XCTAssertEqual(saves, 0, "the eye toggle never saves")

        model.toggleVisibility(.light)
        XCTAssertFalse(model.isHidden(.light))
        XCTAssertEqual(model.previewRecipe, stored)

        // A section reset saves, and the reset button goes away.
        XCTAssertTrue(model.isEdited(.color))
        model.reset(.color)
        XCTAssertFalse(model.isEdited(.color))
        try await waitUntil("the reset save") { await edits.saved.count == 1 }
        let saved = await edits.saved.first
        XCTAssertEqual(saved?.color, EditRecipe.Color())
        XCTAssertEqual(saved?.light.exposure, 1)
    }

    func testBeforeAfterShowsIdentity() async throws {
        let model = EditPanelModel(assetID: 7, service: FakeEdits())
        await model.load()
        model.set(\.light.exposure, to: 0.7)
        model.set(\.optics.lensCorrection, to: false)
        XCTAssertFalse(model.previewRecipe.isIdentity)

        model.toggleBefore()
        XCTAssertTrue(model.showsBefore)
        XCTAssertTrue(model.previewRecipe.isIdentity)
        XCTAssertEqual(model.recipe.light.exposure, 0.7, "Before changes only the preview")

        model.toggleBefore()
        XCTAssertFalse(model.showsBefore)
        XCTAssertEqual(model.previewRecipe, model.recipe)

        // Holding `\`: Before while the key is down, back to After when it goes up.
        model.beforeKey(down: true, at: .now)
        XCTAssertTrue(model.showsBefore)
        model.beforeKey(down: false, at: .now + .milliseconds(800))
        XCTAssertFalse(model.showsBefore)
        // A short press toggles.
        model.beforeKey(down: true, at: .now)
        model.beforeKey(down: false, at: .now + .milliseconds(100))
        XCTAssertTrue(model.showsBefore)
    }

    /// Reset asks nothing: the message has Undo.
    func testResetTakesEveryEditAwayAndUndoGivesThemBack() async throws {
        var stored = EditRecipe()
        stored.light.exposure = 1
        stored.crop.vertical = -20
        let edits = FakeEdits(stored: stored)
        var notices: [EditNotice] = []
        let model = EditPanelModel(assetID: 7, service: edits, tell: { _, notice in notices.append(notice) })
        await model.load()
        XCTAssertTrue(model.canReset)
        model.toggleVisibility(.color)
        model.set(\.light.contrast, to: 30)
        let edited = model.recipe

        await model.resetAll()
        var reverts = await edits.reverts
        XCTAssertEqual(reverts, 1)
        XCTAssertEqual(model.recipe, EditRecipe())
        XCTAssertTrue(model.previewRecipe.isIdentity)
        XCTAssertFalse(model.isHidden(.color))
        XCTAssertFalse(model.hasEdits)
        XCTAssertFalse(model.canReset, "nothing is left to take away")
        XCTAssertEqual(notices, [.reset(previous: edited)])

        // The pending slider save was cancelled: nothing is saved after the reset.
        try await Task.sleep(for: .milliseconds(600))
        let saves = await edits.saved.count
        XCTAssertEqual(saves, 0)

        // Undo: the whole recipe is back, also the change that was not saved yet.
        model.restore(edited)
        XCTAssertEqual(model.recipe, edited)
        await model.flush()
        let last = await edits.stored
        XCTAssertEqual(last, edited)

        // A photo without a change has nothing to reset.
        let plain = EditPanelModel(assetID: 8, service: edits)
        XCTAssertFalse(plain.canReset)
        await plain.resetAll()
        reverts = await edits.reverts
        XCTAssertEqual(reverts, 1)
    }

    func testUndoRightAfterResetIsWhatStays() async throws {
        var stored = EditRecipe()
        stored.light.exposure = 1
        let edits = FakeEdits(stored: stored, saveDelay: .milliseconds(80))
        let model = EditPanelModel(assetID: 7, service: edits, debounce: .milliseconds(10))
        await model.load()
        model.set(\.light.contrast, to: 30)
        let edited = model.recipe
        // A save runs already when the user resets, and Undo comes before the reset is through.
        try await waitUntil("the save to start") { await edits.started == 1 }
        let reset = Task { await model.resetAll() }
        try await waitUntil("the photo without edits") { model.recipe == EditRecipe() }
        model.restore(edited)
        await reset.value
        await model.flush()
        let last = await edits.stored
        XCTAssertEqual(last, edited)
        XCTAssertEqual(model.recipe, edited)
        XCTAssertTrue(model.hasEdits)
    }

    func testAResetThatFailsKeepsTheEdits() async throws {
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
        var last: EditNotice?
        let model = EditPanelModel(assetID: 7, service: Broken(), tell: { _, notice in last = notice })
        await model.load()
        await model.resetAll()
        XCTAssertEqual(model.recipe.light.exposure, 1)
        XCTAssertNotNil(model.errorText)
        XCTAssertEqual(last, .text("The edits could not be taken away"), "the message with Undo does not stay")
    }

    /// The message outlives the photo view: Undo works on the photo that is open now, or on the closed one.
    func testUndoOfAResetAfterThePhotoWasClosed() async throws {
        var stored = EditRecipe()
        stored.light.exposure = 1
        let edits = FakeEdits(stored: stored)
        let toasts = ToastCenter()
        var open: EditPanelModel?
        func make() -> EditPanelModel {
            EditPanelModel(assetID: 7, service: edits, tell: { model, notice in toasts.show(notice, of: model) { open } })
        }
        let first = make()
        await first.load()
        await first.resetAll()
        XCTAssertEqual(toasts.current?.text, "Back to the original")
        // Closed: the edit is saved at once.
        XCTAssertTrue(toasts.undo())
        try await waitUntil("the edit in the catalog") { await edits.stored == stored }

        await first.resetAll()
        // Opened again meanwhile: the new model shows the edit.
        let second = make()
        await second.load()
        open = second
        XCTAssertEqual(second.recipe, EditRecipe())
        XCTAssertTrue(toasts.undo())
        try await waitUntil("the edit on the screen") { second.recipe == stored }
        await second.flush()
        let last = await edits.stored
        XCTAssertEqual(last, stored)
    }

    /// An edit from before the new tone sliders keeps its look until the user asks, and Undo brings that look back.
    func testAnOlderEditGetsTheNewSlidersOnlyWhenAskedAndUndoGoesBack() async throws {
        let json = #"{"version": 1, "light": {"exposure": 0.5, "highlights": -60}}"#
        let stored = try JSONDecoder().decode(EditRecipe.self, from: Data(json.utf8))
        XCTAssertTrue(stored.usesOlderTone)
        let edits = FakeEdits(stored: stored)
        let toasts = ToastCenter()
        var open: EditPanelModel?
        let model = EditPanelModel(assetID: 7, service: edits, tell: { model, notice in
            toasts.show(notice, of: model) { open }
        })
        open = model
        await model.load()
        // Another change keeps the older sliders.
        model.set(\.light.shadows, to: 20)
        await model.flush()
        var last = await edits.stored
        XCTAssertEqual(last?.usesOlderTone, true)

        model.useCurrentTone()
        XCTAssertFalse(model.recipe.usesOlderTone)
        XCTAssertEqual(model.recipe.light.highlights, -60)
        XCTAssertEqual(toasts.current?.text, "This edit uses the new sliders")
        await model.flush()
        last = await edits.stored
        XCTAssertEqual(last?.version, EditRecipe.currentVersion)

        XCTAssertTrue(toasts.undo())
        try await waitUntil("the older look") { model.recipe.usesOlderTone }
        await model.flush()
        last = await edits.stored
        XCTAssertEqual(last?.usesOlderTone, true)
        XCTAssertEqual(last?.light.shadows, 20)
    }

    func testEnhancedCountsAsAChangeOfDetail() async {
        let model = EditPanelModel(assetID: 7, service: FakeEdits())
        await model.load()
        XCTAssertEqual(model.recipe.changeCount(.detail), 0)
        model.set(\.detail.enhanced, to: true)
        XCTAssertEqual(model.recipe.changeCount(.detail), 1)
        XCTAssertTrue(model.isEdited(.detail))
        XCTAssertTrue(model.canReset)
    }

    func testFlushSavesAPendingChangeAtOnce() async throws {
        let edits = FakeEdits()
        let model = EditPanelModel(assetID: 7, service: edits)
        await model.load()
        model.set(\.detail.sharpness, to: 40)
        await model.flush()
        let saved = await edits.saved
        XCTAssertEqual(saved.map(\.detail.sharpness), [40])
        try await Task.sleep(for: .milliseconds(500))
        let again = await edits.saved.count
        XCTAssertEqual(again, 1, "the debounced save does not run again after a flush")
    }

    func testSliderScalesAndTexts() {
        // Temperature uses a log scale: the middle of the slider is about 10 000 K.
        let temperature = EditSliderScale.temperature
        XCTAssertEqual(temperature.value(at: 0), 2000, accuracy: 0.5)
        XCTAssertEqual(temperature.value(at: 1), 50000, accuracy: 0.5)
        XCTAssertEqual(temperature.value(at: 0.5), 10000, accuracy: 1)
        XCTAssertEqual(temperature.position(of: 5000), 0.2847, accuracy: 0.001)
        XCTAssertEqual(EditSliderScale.linear(-100...100).position(of: 0), 0.5)

        XCTAssertEqual(EditSliderFormat.exposure(0.5), "+0.50")
        XCTAssertEqual(EditSliderFormat.exposure(-1.25), "−1.25")
        XCTAssertEqual(EditSliderFormat.exposure(0), "0.00")
        XCTAssertEqual(EditSliderFormat.signed(12), "+12")
        XCTAssertEqual(EditSliderFormat.signed(-7.4), "−7")
        XCTAssertEqual(EditSliderFormat.signed(0), "0")
        XCTAssertEqual(EditSliderFormat.kelvin(5203), "5,200 K")
    }

    func testAChangeDuringASaveDoesNotCancelIt() async throws {
        let edits = FakeEdits(saveDelay: .milliseconds(300))
        let model = EditPanelModel(assetID: 7, service: edits, debounce: .milliseconds(50))
        await model.load()
        model.set(\.light.exposure, to: 0.5)
        try await waitUntil("the first save to start") { await edits.started == 1 }
        // A new change while the first save runs: it must not cancel that save.
        model.set(\.light.exposure, to: 0.8)
        try await waitUntil("both saves") { await edits.saved.count == 2 }
        let saved = await edits.saved
        XCTAssertEqual(saved.map(\.light.exposure), [0.5, 0.8], "saves run in order, none is lost")
        XCTAssertNil(model.errorText, "no false error")
    }

    func testChangingAHiddenSectionShowsItAgain() async throws {
        let edits = FakeEdits()
        let model = EditPanelModel(assetID: 7, service: edits)
        await model.load()
        model.toggleVisibility(.light)
        model.toggleVisibility(.color)
        XCTAssertTrue(model.isHidden(.light))

        model.set(\.light.shadows, to: 25)
        XCTAssertFalse(model.isHidden(.light), "a slider move in a hidden section shows it again")
        XCTAssertTrue(model.previewRecipe.light.enabled)
        XCTAssertTrue(model.isHidden(.color), "other sections stay hidden")

        model.set(\.color.vibrance, to: 10)
        model.toggleVisibility(.color)
        XCTAssertTrue(model.isHidden(.color))
        model.reset(.color)
        XCTAssertFalse(model.isHidden(.color), "a reset of a hidden section shows it again")

        // A move to the same value changes nothing, and keeps the section hidden.
        model.toggleVisibility(.light)
        model.set(\.light.shadows, to: 25)
        XCTAssertTrue(model.isHidden(.light))
    }

    /// The photo is held down.
    func testHoldingThePhotoShowsItWithoutItsEdits() async throws {
        let model = EditPanelModel(assetID: 7, service: FakeEdits())
        await model.load()
        model.set(\.light.exposure, to: 1)
        model.showBefore(true)
        XCTAssertTrue(model.showsBefore)
        XCTAssertTrue(model.previewRecipe.isIdentity)
        XCTAssertEqual(model.recipe.light.exposure, 1)
        model.showBefore(false)
        XCTAssertFalse(model.showsBefore)
        XCTAssertEqual(model.previewRecipe, model.recipe)
    }

    func testThereIsABeforeOnlyWhenSomethingChanged() async throws {
        let model = EditPanelModel(assetID: 7, service: FakeEdits())
        await model.load()
        model.sourceSize = CGSize(width: 6000, height: 4000)
        XCTAssertFalse(model.hasBefore())
        model.beforeKey(down: true)
        XCTAssertFalse(model.showsBefore, "the key does nothing on a photo without edits")
        model.beforeKey(down: false)

        model.rotate(clockwise: true)
        XCTAssertTrue(model.hasBefore())
        XCTAssertFalse(model.hasBefore(keepsCrop: true), "zoomed in, the crop stays: nothing else to compare")
        model.set(\.light.exposure, to: 1)
        XCTAssertTrue(model.hasBefore(keepsCrop: true))
        model.showBefore(true, keepsCrop: true)
        XCTAssertEqual(model.previewRecipe.crop, model.recipe.crop, "a zoomed photo stays where it is")
        XCTAssertFalse(model.previewRecipe.light.enabled)

        // A change is not on the original: the photo shows its edit again.
        model.set(\.light.exposure, to: 0.5)
        XCTAssertFalse(model.showsBefore)
        model.beginCrop()
        XCTAssertFalse(model.hasBefore())
    }

    func testAFlipIsAChangeOfTheCropAndASecondOneTakesItBack() async throws {
        let model = EditPanelModel(assetID: 7, service: FakeEdits())
        await model.load()
        model.sourceSize = CGSize(width: 6000, height: 4000)
        model.beginCrop()
        model.flip()
        XCTAssertTrue(model.recipe.crop.flipped)
        XCTAssertEqual(model.recipe.changeCount(.crop), 1)
        model.flip()
        XCTAssertFalse(model.recipe.crop.flipped)
        model.applyCrop()
        XCTAssertFalse(model.isEdited(.crop))
    }

    func testAPartCountsItsChangedValues() {
        var recipe = EditRecipe()
        for section in EditSection.allCases { XCTAssertEqual(recipe.changeCount(section), 0) }
        recipe.light.exposure = 0.5
        recipe.light.blacks = -10
        recipe.color.tint = 4
        recipe.crop.angle = 2
        XCTAssertEqual(recipe.changeCount(.light), 2)
        XCTAssertEqual(recipe.changeCount(.color), 1)
        XCTAssertEqual(recipe.changeCount(.crop), 1)
        XCTAssertEqual(recipe.changeCount(.detail), 0)
    }

    func testVideoPanelShowsOnlyTheDetailsTab() async {
        let loader = ThumbnailLoader(directory: FileManager.default.temporaryDirectory)
        let video = PhotoSidePanel(
            tab: .constant(.edit), edit: nil, source: .loading, drawer: nil,
            drawerActions: .none, loader: loader)
        XCTAssertEqual(video.tabs, [.details])
        let model = EditPanelModel(assetID: 7, service: FakeEdits())
        let photo = PhotoSidePanel(
            tab: .constant(.edit), edit: model, source: .loading, drawer: nil,
            drawerActions: .none, loader: loader)
        XCTAssertEqual(photo.tabs, [.edit, .details])
        XCTAssertEqual(PhotoPanelTab.details.rawValue, "Details")
    }
}
