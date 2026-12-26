import CoreGraphics
import Foundation
import Observation
import RollCore
import RollEngine
import RollIngest

/// The edit calls the panel needs (the engine; a fake in tests).
protocol EditService: Sendable {
    func edit(assetID: Int64) async throws -> EditRecipe?
    func saveEdit(assetID: Int64, recipe: EditRecipe) async throws
    func revertEdit(assetID: Int64) async throws
}

/// `EditService` through the engine API.
struct EngineEditService: EditService {
    let engine: any RollEngineAPI

    func edit(assetID: Int64) async throws -> EditRecipe? { try await engine.edit(assetID: assetID) }
    func saveEdit(assetID: Int64, recipe: EditRecipe) async throws {
        try await engine.saveEdit(assetID: assetID, recipe: recipe)
    }
    func revertEdit(assetID: Int64) async throws { try await engine.revertEdit(assetID: assetID) }
}

/// The state of the Edit tab for one photo.
///
/// - `recipe` is the user's edit. A change saves it after `debounce` without further changes
///   (one `saveEdit` per burst of slider moves).
/// - The eye toggles and Before/After change only `previewRecipe`, never the saved recipe.
/// - A change to a section whose eye is off shows that section again.
/// - Reset takes every edit away at once; its message has Undo (`EditNotice.reset`).
/// - Saves run one after another; a new change never cancels a save that has started.
/// - Turn, flip and the sliders of the Crop part change the photo as it is shown. A shape needs a place in the photo, so
///   it starts crop mode (`beginCrop`): the whole photo with the crop overlay. The changes of crop mode save only when it
///   ends with `applyCrop` (Return, Done), and `cancelCrop` (Esc) gives back the crop it started with.
/// - Drawing lines (`beginDrawing`) works the same way: Return keeps what the lines did, Esc gives back the crop.
/// - `undo` and `redo` go through the steps since the photo was opened (`EditHistory`).
@MainActor
@Observable
final class EditPanelModel {
    let assetID: Int64
    let debounce: Duration

    /// The user's edit: what is saved.
    private(set) var recipe = EditRecipe()
    /// Sections whose eye toggle is off (shown without their edits).
    private(set) var hiddenSections: Set<EditSection> = []
    /// True while the photo shows the original (Before).
    private(set) var showsBefore = false
    /// True while a slider is being dragged.
    private(set) var isAdjusting = false
    /// True once the saved recipe was read. Until then nothing saves: a stand-in recipe would overwrite the
    /// saved edit.
    private(set) var isLoaded = false
    /// The saved recipe could not be read (`loadFailedText`); "Try again" calls `load` again.
    private(set) var loadFailed = false
    /// The catalog holds an edit for this photo (or a save of one is pending).
    private(set) var hasEdits = false
    /// Nothing was changed since the photo was opened: its thumbnail in the library shows this edit.
    private(set) var isUntouched = true
    /// The last save or revert failure, in plain words.
    private(set) var errorText: String?

    /// The size of the open photo, after its orientation; crop changes need it. The photo view sets
    /// it once the original is open.
    var sourceSize: CGSize?
    /// True in crop mode: the photo view shows the whole photo with the crop overlay.
    fileprivate(set) var isCropping = false
    /// The overlay drag or the Crop slider in progress; the thirds lines show while it is set.
    fileprivate(set) var cropInteraction: CropInteraction?
    /// The lines on the photo while the user draws them; nil otherwise.
    fileprivate(set) var drawnLines: DrawnLines?
    /// True while "Auto" looks at the photo.
    fileprivate(set) var isFindingLines = false
    /// The grid icon: the thirds lines stay, for every photo.
    var keepsThirds: Bool {
        didSet { defaults?.set(keepsThirds, forKey: Self.keepsThirdsKey) }
    }

    static let keepsThirdsKey = "keepsCropThirds"

    /// The row of masks: which one is chosen, and the tool for the photo.
    let mask = MaskState()
    /// The newest picture of the photo as it is shown, for the histogram; the owner of the preview sets it.
    var frame: CGImage?
    /// The presets and the part of the panel that is open; nil: only the edit list.
    var presets: PresetsModel?
    /// The preset under the pointer, in the list: only the photo shows it, the edit does not have it.
    var previewPreset: AppliedPreset?
    /// What a click on the photo picks (`EditPicker`).
    var picker: EditPicker?
    /// The colour whose sliders the mixer shows.
    var mixerHue = MixerHue.red
    /// What "Auto" set in Light and in Colour.
    var auto = EditAuto()

    var isDrawing: Bool { drawnLines != nil }
    /// Crop mode or drawing: the photo has the mouse, so there is no zoom, no next photo and no Before.
    var holdsPhoto: Bool { isCropping || isDrawing }

    /// ⌫ is not about the photo while something of the edit is open, and for one second after ⌫ or the bin took a mask or a
    /// line of this photo away.
    var takesDeleteKey: Bool {
        holdsPhoto || activePicker != nil || isAdjusting || tookAwayAt.map { .now - $0 < .seconds(1) } == true
    }

    /// What the photo shows: the recipe without hidden sections, or the original for Before. Crop
    /// mode always shows the crop section.
    var previewRecipe: EditRecipe {
        if showsBefore { return recipe.applying(sectionsVisible: beforeKeepsCrop ? [.crop] : []) }
        var visible = Set(EditSection.allCases).subtracting(hiddenSections)
        if isCropping { visible.insert(.crop) }
        var shown = recipe.applying(sectionsVisible: visible)
        if let previewPreset, !holdsPhoto { shown.preset = previewPreset }
        return shown
    }

    @ObservationIgnored private let service: any EditService
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let show: @MainActor (EditPanelModel, EditNotice) -> Void
    @ObservationIgnored private let onSaved: @MainActor () -> Void
    /// Renders the open photo, for "Auto"; the owner of the preview sets it.
    @ObservationIgnored var picture: (@MainActor (EditRecipe, Int) async -> CGImage?)?
    /// The area of a mask as the photo shows it (recipe, pixels of the long edge), and the white balance that makes a place
    /// grey. Nil in the importer, which then has no masks and no picker for the white balance.
    var maskArea: (@MainActor (EditMask, EditRecipe, Int) async -> CGImage?)?
    var whiteBalance: (@MainActor (CGPoint) async -> EditPreviewController.WhiteBalance?)?
    /// The wait before a save; a new change cancels and restarts it.
    @ObservationIgnored private var debounceTask: Task<Void, Never>?
    /// The last save that started; the next one waits for it. Never cancelled.
    @ObservationIgnored private var saveChain: Task<Void, Never>?
    @ObservationIgnored private var hasPendingChange = false { didSet { tellUnsaved() } }
    /// The saves and resets that did not end.
    @ObservationIgnored private var runningSaves = 0 { didSet { tellUnsaved() } }
    /// Has this edit while something of it is not saved.
    @ObservationIgnored var unsavedEdits: UnsavedEdits?
    /// The last change of the user, also in a step that is not over.
    @ObservationIgnored private var changedAt: ContinuousClock.Instant?
    /// When ⌫ or the bin took a mask or a line away (`takesDeleteKey`).
    @ObservationIgnored var tookAwayAt: ContinuousClock.Instant?
    /// Goes up when the photo is left: an answer that comes later is for nobody.
    @ObservationIgnored private(set) var flushCount = 0
    @ObservationIgnored private var history = EditHistory()
    /// Runs after each step of the user.
    @ObservationIgnored var onStep: (@MainActor () -> Void)?
    @ObservationIgnored private var beforeKeyDownAt: ContinuousClock.Instant?
    @ObservationIgnored private var beforeKeyWasOn = false
    /// The recipe the catalog holds (as far as this model knows).
    @ObservationIgnored fileprivate var savedRecipe = EditRecipe()
    /// The crop when crop mode started (Esc gives it back).
    @ObservationIgnored fileprivate var cropAtStart: EditRecipe.Crop?
    /// The crop section's eye was off when crop mode started (Esc turns it off again).
    @ObservationIgnored fileprivate var cropWasHidden = false
    /// Before keeps the crop: a zoomed photo stays where it is.
    private var beforeKeepsCrop = false
    /// The crop when the user started to draw lines (Esc gives it back).
    @ObservationIgnored fileprivate var cropBeforeLines: EditRecipe.Crop?
    /// The crop before the tilt changed (see `tilt(to:)`).
    @ObservationIgnored fileprivate var straightenBase: CropRect?

    /// - Parameters:
    ///   - defaults: remembers the grid icon; nil remembers nothing.
    ///   - tell: shows a message.
    ///   - onSaved: runs after each save or reset (the engine made new thumbnails).
    init(
        assetID: Int64, service: any EditService, debounce: Duration = .milliseconds(400),
        defaults: UserDefaults? = .standard, tell: @escaping @MainActor (EditPanelModel, EditNotice) -> Void = { _, _ in },
        onSaved: @escaping @MainActor () -> Void = {}
    ) {
        self.assetID = assetID
        self.service = service
        self.debounce = debounce
        self.defaults = defaults
        show = tell
        self.onSaved = onSaved
        keepsThirds = defaults?.bool(forKey: Self.keepsThirdsKey) ?? false
    }

    static let loadFailedText = "The edits of this photo could not be read."

    /// Reads the saved recipe. When the engine does not answer, the panel says so and nothing can be saved until a
    /// later load works.
    func load() async {
        let stored: EditRecipe?
        do {
            stored = try await service.edit(assetID: assetID)
        } catch {
            guard !isLoaded else { return }
            loadFailed = true
            errorText = Self.loadFailedText
            return
        }
        guard !hasPendingChange else { return }
        recipe = stored ?? EditRecipe()
        savedRecipe = recipe
        hasEdits = stored != nil
        isLoaded = true
        if loadFailed {
            loadFailed = false
            errorText = nil
        }
    }

    /// Reads the recipe again: the library can take a paste back while the photo is open. What the user changes here wins.
    func loadAgain() async {
        let before = recipe
        func isAtRest() -> Bool { isLoaded && !hasPendingChange && !holdsPhoto && recipe == before && savedRecipe == before }
        guard isAtRest(), let stored = try? await service.edit(assetID: assetID) ?? EditRecipe(), isAtRest(), stored != before,
              // The engine keeps nothing for an edit that changes nothing, such as a preset with an amount of 0.
              !(stored.isIdentity && before.isIdentity)
        else { return }
        (recipe, savedRecipe) = (stored, stored)
        // The steps of before lead to edits that nobody has any more.
        history = EditHistory()
        hasEdits = !stored.isIdentity
    }

    // MARK: Changes

    func set<Value: Equatable>(_ keyPath: WritableKeyPath<EditRecipe, Value>, to value: Value) {
        guard recipe[keyPath: keyPath] != value else { return }
        change { $0[keyPath: keyPath] = value }
    }

    /// One step that changes more than one value, such as a preset, "Auto" or a stroke of a mask.
    func change(_ body: (inout EditRecipe) -> Void) {
        guard isLoaded else { return }
        let before = recipe
        var changed = recipe
        body(&changed)
        guard changed != before else { return }
        take(changed)
        addStep(from: before)
    }

    /// Sets the section's values back to their defaults (and shows the section again).
    func reset(_ section: EditSection) {
        guard isLoaded, isEdited(section) else { return }
        if section == .crop {
            endDrawing()
            straightenBase = nil
        }
        change { $0.reset(section) }
    }

    /// Makes `next` the edit. A change shows: the photo is not the original any more, and a hidden section that changed is
    /// in view again.
    private func take(_ next: EditRecipe) {
        let before = recipe
        recipe = next
        showsBefore = false
        for section in hiddenSections where Self.values(of: section, in: before) != Self.values(of: section, in: next) {
            hiddenSections.remove(section)
        }
        leaveLostMask()
        scheduleSave()
    }

    /// The selected mask can go away with a step back.
    private func leaveLostMask() {
        func isLost(_ id: EditMask.ID?) -> Bool { id.map { id in !recipe.masks.contains { $0.id == id } } ?? false }
        if isLost(mask.selected) { mask.selected = nil }
        if isLost(mask.shown) { mask.shown = nil }
    }

    private static func values(of section: EditSection, in recipe: EditRecipe) -> AnyHashable {
        switch section {
        case .light: recipe.light
        case .color: recipe.color
        case .detail: recipe.detail
        case .optics: recipe.optics
        case .crop: recipe.crop
        case .mixer: recipe.mixer
        case .preset: recipe.preset
        case .masks: recipe.masks
        }
    }

    /// True when the section's values differ from the defaults (its reset button shows). For
    /// Crop this includes an aspect lock alone, which renders nothing but can be reset.
    func isEdited(_ section: EditSection) -> Bool {
        var reset = recipe
        reset.reset(section)
        return reset != recipe
    }

    func beginAdjusting() { isAdjusting = true }
    func endAdjusting() {
        isAdjusting = false
        endStep()
    }

    // MARK: Steps

    /// Not during a drag, of a slider or on the photo: the next move of the mouse would change the photo again.
    private var canGo: Bool { isLoaded && !isAdjusting && !mask.isPressed }
    var canUndo: Bool { canGo && history.canUndo(from: recipe) }
    var canRedo: Bool { canGo && history.canRedo(from: recipe) }

    /// ⌘Z. In crop mode, and while the user draws lines, it ends that and takes back what was done there.
    func undo() { go { $0.undo(from: $1) } }
    func redo() { go { $0.redo(from: $1) } }

    private func go(_ move: (inout EditHistory, EditRecipe) -> EditRecipe?) {
        guard canGo else { return }
        leaveModes()
        guard let next = move(&history, recipe) else { return }
        straightenBase = nil
        take(next)
    }

    /// ⌘Z is about this photo and not about something older: it changed after that, and the change can go back, or its drag
    /// is not over.
    func changed(after instant: ContinuousClock.Instant) -> Bool {
        guard let changedAt, changedAt > instant else { return false }
        return canUndo || !canGo
    }

    private func addStep(from before: EditRecipe) {
        changedAt = .now
        if history.changed(from: before, goesOn: isAdjusting || holdsPhoto) { onStep?() }
    }

    /// A drag or a mode is over.
    fileprivate func endStep() {
        guard !isAdjusting, !holdsPhoto else { return }
        if history.end(at: recipe) { onStep?() }
    }

    // MARK: Eye toggles and Before/After

    func toggleVisibility(_ section: EditSection) {
        if hiddenSections.contains(section) {
            hiddenSections.remove(section)
        } else {
            hiddenSections.insert(section)
        }
    }

    func isHidden(_ section: EditSection) -> Bool {
        hiddenSections.contains(section)
    }

    /// True when the original is not what the photo shows. `keepsCrop`: see `showBefore`.
    func hasBefore(keepsCrop: Bool = false) -> Bool {
        var recipe = recipe
        if keepsCrop { recipe.reset(.crop) }
        return !holdsPhoto && !recipe.isIdentity
    }

    /// Nothing in crop mode: the overlay needs the photo with its crop section (see `beginCrop`).
    func toggleBefore() {
        guard !holdsPhoto else { return }
        beforeKeepsCrop = false
        showsBefore.toggle()
    }

    /// The original while the photo is held. `keepsCrop`: only without the light and the colours, so that a zoomed photo
    /// stays where it is.
    func showBefore(_ isDown: Bool, keepsCrop: Bool = false) {
        guard !holdsPhoto else { return }
        if isDown { beforeKeepsCrop = keepsCrop }
        showsBefore = isDown
    }

    /// The `\` key: a press toggles Before/After; a key held longer than `holdThreshold` shows
    /// Before only while it is down.
    func beforeKey(down: Bool, keepsCrop: Bool = false, at instant: ContinuousClock.Instant = .now) {
        guard !holdsPhoto else { return }
        if down {
            guard beforeKeyDownAt == nil, showsBefore || hasBefore(keepsCrop: keepsCrop) else { return }
            beforeKeyDownAt = instant
            beforeKeyWasOn = showsBefore
            if !showsBefore { beforeKeepsCrop = keepsCrop }
            showsBefore.toggle()
        } else {
            guard let start = beforeKeyDownAt else { return }
            beforeKeyDownAt = nil
            if instant - start >= Self.holdThreshold {
                showsBefore = beforeKeyWasOn
            }
        }
    }

    static let holdThreshold: Duration = .milliseconds(350)

    // MARK: Saving

    /// "Reset": something is there to take away.
    var canReset: Bool { isLoaded && recipe != EditRecipe() }

    /// Takes every edit of the photo away, at once and without a question: the message has Undo.
    func resetAll() async {
        leaveModes()
        guard canReset else { return }
        let before = recipe
        isUntouched = false
        recipe = EditRecipe()
        hiddenSections = []
        showsBefore = false
        straightenBase = nil
        leaveLostMask()
        debounceTask?.cancel()
        debounceTask = nil
        hasPendingChange = false
        addStep(from: before)
        tell(.reset(previous: before))
        // A save that already started finishes first, so it cannot land after the reset.
        await chain { await $0.revert(from: before) }.value
    }

    private func revert(from before: EditRecipe) async {
        // Undo or a new change was faster: its save has the whole recipe.
        guard !hasPendingChange else { return }
        do {
            try await service.revertEdit(assetID: assetID)
            isSaved(EditRecipe())
            errorText = nil
            onSaved()
        } catch EditError.thumbnailsFailed(let detail) {
            isSaved(EditRecipe())
            errorText = EditError.thumbnailsFailed(detail).localizedDescription
        } catch {
            if !hasPendingChange {
                recipe = before
                history.forgetLast()
            }
            errorText = error.localizedDescription
            tell(.text("The edits could not be taken away"))
        }
    }

    func tell(_ notice: EditNotice) { show(self, notice) }

    /// "Use the new sliders" for an edit from before them: the same values, another look. The message has Undo.
    func useCurrentTone() {
        guard isLoaded, recipe.usesOlderTone else { return }
        let before = recipe
        hiddenSections.remove(.light)
        change { $0.useCurrentTone() }
        tell(.newTone(previous: before))
    }

    /// The Undo of a message. What goes on at the moment ends first, as a step of its own. That step, or a photo that is
    /// open for the second time and does not know the older one, makes `previous` a new step.
    func takeBack(to previous: EditRecipe) {
        guard isLoaded else { return }
        // A drag in crop mode ends with the mode. Another one goes on while the button is down: the rest is one more step.
        betweenDrags { if history.last == previous { undo() } else { restore(previous) } }
    }

    /// A step in the middle of a drag: the drag ends before it, and the rest of the drag is one more step.
    private func betweenDrags(_ step: () -> Void) {
        let goesOn = isAdjusting && !isCropping, interaction = cropInteraction
        leaveModes()
        step()
        guard goesOn else { return }
        cropInteraction = interaction
        beginAdjusting()
    }

    func restore(_ previous: EditRecipe) {
        guard isLoaded else { return }
        leaveModes()
        straightenBase = nil
        change { $0 = previous }
    }

    // MARK: Copy and paste

    /// What ⌘C takes: everything but the crop and the masks. Nil when there is nothing else.
    var copiedEdit: EditRecipe? {
        let copy = recipe.copied
        return copy.isIdentity ? nil : copy
    }

    /// ⌘V. The photo keeps its own crop and masks.
    func paste(_ edit: EditRecipe) {
        guard isLoaded else { return }
        var before = recipe
        betweenDrags {
            before = recipe
            change { $0 = $0.pasting(edit) }
        }
        tell(recipe == before ? .text(EditNotice.pastedText) : .pasted(previous: before))
    }

    /// Another photo, another part of the panel or no panel: crop mode and the drawn lines end as Return ends them, and so
    /// does a drag, whose own end may never come.
    func leaveModes() {
        picker = nil
        cropInteraction = nil
        if isAdjusting { endAdjusting() }
        applyCrop()
        endDrawing()
    }

    /// Saves a pending change now (the photo view calls it before it shows another asset).
    func flush() async {
        // What "Auto" finds after this is too late.
        flushCount += 1
        // Leaving the photo in crop mode keeps the crop.
        leaveModes()
        debounceTask?.cancel()
        debounceTask = nil
        if hasPendingChange {
            await startSave().value
        } else {
            await saveChain?.value
        }
    }

    /// Restarts the wait; only the wait is cancelled, never a save.
    private func scheduleSave() {
        isUntouched = false
        hasPendingChange = true
        hasEdits = true
        debounceTask?.cancel()
        // Crop mode and drawing save when they end.
        guard !holdsPhoto else { return }
        let delay = debounce
        debounceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            self?.startSave()
        }
    }

    /// Starts a save after the one that runs now.
    @discardableResult
    private func startSave() -> Task<Void, Never> { chain { await $0.save() } }

    private func chain(_ body: @escaping @MainActor (EditPanelModel) async -> Void) -> Task<Void, Never> {
        let previous = saveChain
        runningSaves += 1
        let task = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await body(self)
            runningSaves -= 1
        }
        saveChain = task
        return task
    }

    private func tellUnsaved() {
        if hasPendingChange || runningSaves > 0 { unsavedEdits?.add(self) } else { unsavedEdits?.remove(self) }
    }

    /// The catalog has the recipe: also when the engine could not make its thumbnails (`EditError.thumbnailsFailed`).
    private func isSaved(_ recipe: EditRecipe) {
        savedRecipe = recipe
        if !hasPendingChange { hasEdits = !recipe.isIdentity }
    }

    private func save() async {
        guard hasPendingChange else { return }
        hasPendingChange = false
        let recipe = recipe
        do {
            try await service.saveEdit(assetID: assetID, recipe: recipe)
            isSaved(recipe)
            errorText = nil
            onSaved()
        } catch EditError.thumbnailsFailed(let detail) {
            isSaved(recipe)
            errorText = EditError.thumbnailsFailed(detail).localizedDescription
        } catch is CancellationError {
            // Not a failure of the edit; the next change saves again.
        } catch {
            errorText = error.localizedDescription
        }
    }
}

/// What the edit tells the user in a short message.
enum EditNotice: Equatable {
    case text(String)
    /// Every edit is gone; Undo gives `previous` back (`EditPanelModel.restore`).
    case reset(previous: EditRecipe)
    /// The edit renders with the new tone sliders; Undo gives `previous` back.
    case newTone(previous: EditRecipe)
    /// ⌘V; Undo gives `previous` back.
    case pasted(previous: EditRecipe)

    static let resetText = "Back to the original"
    static let newToneText = "This edit uses the new sliders"
    static let pastedText = "Edit pasted"
    static let copiedText = "Edit copied"
    static let nothingToCopy = "This photo has no edit to copy"
    static let noLines = EditNotice.text("No straight lines found")
    static let straightAlready = EditNotice.text("The lines are straight already")
}

extension ToastCenter {
    /// Shows a notice of `model`. `open` is the model of the same photo when that is on the screen now: Undo
    /// changes the photo that the user sees, also when it was closed and opened again meanwhile.
    func show(_ notice: EditNotice, of model: EditPanelModel, open: @escaping @MainActor () -> EditPanelModel?) {
        switch notice {
        case .text(let text): show(text)
        case .reset(let previous): showUndo(EditNotice.resetText, previous, model, open)
        case .newTone(let previous): showUndo(EditNotice.newToneText, previous, model, open)
        case .pasted(let previous): showUndo(EditNotice.pastedText, previous, model, open)
        }
    }

    private func showUndo(
        _ text: String, _ previous: EditRecipe, _ model: EditPanelModel, _ open: @escaping @MainActor () -> EditPanelModel?
    ) {
        show(text, isAboutEdit: true) { [weak self] in
            let target = open() ?? model
            // In the middle of a stroke nothing goes back, and the message stays.
            guard !target.mask.isPressed else { self?.showUndo(text, previous, model, open); return }
            Task {
                if !target.isLoaded { await target.load() }
                target.takeBack(to: previous)
                // Nobody looks at a closed photo: its save does not wait.
                if open() !== target { await target.flush() }
            }
        }
    }
}

// MARK: - Crop and rotate

extension EditPanelModel {
    /// True when crop changes can start: the edit is loaded and the original's size is known.
    var canCrop: Bool { isLoaded && sourceSize != nil }

    /// Shows the whole photo with the crop overlay (a shape, `R`).
    func beginCrop() {
        guard canCrop, !isCropping else { return }
        picker = nil
        endDrawing()
        cropAtStart = recipe.crop
        cropWasHidden = hiddenSections.contains(.crop)
        isCropping = true
        // A change from before waits too: crop mode saves everything when it ends.
        debounceTask?.cancel()
        debounceTask = nil
        showsBefore = false
        hiddenSections.remove(.crop)
    }

    /// Return and Done: keeps the crop and saves.
    func applyCrop() {
        guard isCropping else { return }
        endCropMode()
    }

    /// Esc: the crop as it was when crop mode started.
    func cancelCrop() {
        guard isCropping else { return }
        if let start = cropAtStart, recipe.crop != start {
            recipe.crop = start
            straightenBase = nil
        }
        if cropWasHidden { hiddenSections.insert(.crop) }
        endCropMode()
    }

    func rotate(clockwise: Bool) {
        straightenBase = nil
        changeCrop { $0.rotate(clockwise: clockwise, sourceSize: $1) }
    }

    func flip() {
        straightenBase = nil
        changeCrop { crop, _ in crop.flip() }
    }

    func flipUpsideDown() {
        straightenBase = nil
        changeCrop { crop, _ in crop.flipUpsideDown() }
    }

    /// A shape of the Crop part. The frame shows, so that the user can put it on the photo. The chosen shape once more
    /// turns it: 4:5 is 5:4 then.
    func pressShape(_ aspect: CropAspect) {
        guard canCrop else { return }
        let isChosen = recipe.crop.aspect.isSameShape(as: aspect)
        if isChosen, !isCropping { return beginCrop() }
        beginCrop()
        if isChosen, aspect != .original {
            guard case .ratio(let width, let height) = aspect, width != height else { return }
            toggleCropOrientation()
        } else {
            straightenBase = nil
            changeCrop { $0.setShape(aspect, sourceSize: $1) }
        }
    }

    func setCropAspect(_ aspect: CropAspect) {
        beginCrop()
        straightenBase = nil
        changeCrop { $0.setAspect(aspect, sourceSize: $1) }
    }

    func toggleCropOrientation() {
        beginCrop()
        straightenBase = nil
        changeCrop { $0.toggleOrientation(sourceSize: $1) }
    }

    /// A crop from the overlay, in pixels of the turned photo (constrained to the photo).
    func setCropPixelRect(_ rect: CGRect) {
        straightenBase = nil
        changeCrop { $0.setPixelRect(rect, sourceSize: $1) }
    }

    func straighten(to angle: Double) {
        var tilt = recipe.crop.tilt
        tilt.angle = angle
        self.tilt(to: tilt)
    }

    /// "Up and down".
    func setVertical(_ value: Double) {
        var tilt = recipe.crop.tilt
        tilt.vertical = value
        self.tilt(to: tilt)
    }

    /// "Left and right".
    func setHorizontal(_ value: Double) {
        var tilt = recipe.crop.tilt
        tilt.horizontal = value
        self.tilt(to: tilt)
    }

    /// The three sliders. The crop is the one from before the first of these changes, fitted to the new
    /// tilt, so turning back gives the crop back (until the crop is changed some other way).
    ///
    /// In a new session the crop to start from is `Crop.straightenBase`: a crop that the tilt shrank
    /// gets its full size back at 0°.
    func tilt(to tilt: CropTilt) {
        guard let size = sourceSize else { return }
        endDrawing()
        let base = straightenBase ?? recipe.crop.straightenBase(sourceSize: size)
        straightenBase = base
        changeCrop { $0.tilt(to: tilt, base: base, sourceSize: $1) }
    }

    /// A drag of the overlay or of a slider of the Crop part starts: the thirds lines show until it ends.
    func beginCropInteraction(_ interaction: CropInteraction) {
        guard canCrop else { return }
        endDrawing()
        cropInteraction = interaction
        beginAdjusting()
    }

    func endCropInteraction() {
        guard cropInteraction != nil else { return }
        cropInteraction = nil
        endAdjusting()
    }

    /// Applies a crop change, in crop mode and outside it.
    private func changeCrop(_ change: (inout EditRecipe.Crop, CGSize) -> Void) {
        guard let size = sourceSize, isLoaded else { return }
        endDrawing()
        setCrop {
            var crop = recipe.crop
            change(&crop, size)
            return crop
        }
    }

    private func setCrop(_ make: () -> EditRecipe.Crop) {
        let crop = make()
        change { $0.crop = crop }
    }

    /// Leaves crop mode and saves what changed in it (nothing when the recipe is the saved one).
    fileprivate func endCropMode() {
        guard isCropping else { return }
        isCropping = false
        cropInteraction = nil
        cropAtStart = nil
        cropWasHidden = false
        if isAdjusting { endAdjusting() }
        endStep()
        saveWhatChanged()
    }

    /// After crop mode and after drawing.
    private func saveWhatChanged() {
        guard hasPendingChange else { return }
        // Nothing to save: the same recipe, or two that both render the original (an aspect lock
        // alone is no edit).
        if recipe == savedRecipe || (recipe.isIdentity && savedRecipe.isIdentity) {
            hasPendingChange = false
            hasEdits = !recipe.isIdentity
        } else {
            scheduleSave()
        }
    }
}

// MARK: - Lines

extension EditPanelModel {
    /// The lines icon: the user draws on the photo along edges that should be straight. From the second line on, the photo
    /// follows each time the button goes up.
    func beginDrawing() {
        guard canCrop, !isDrawing else { return }
        picker = nil
        applyCrop()
        debounceTask?.cancel()
        debounceTask = nil
        cropBeforeLines = recipe.crop
        showsBefore = false
        drawnLines = DrawnLines()
    }

    /// Return, or the icon again: the sliders stay as the lines set them.
    func endDrawing() {
        guard isDrawing else { return }
        drawnLines = nil
        cropBeforeLines = nil
        endStep()
        saveWhatChanged()
    }

    /// Esc: the crop as it was before the first line.
    func cancelDrawing() {
        guard isDrawing else { return }
        if let start = cropBeforeLines, recipe.crop != start {
            recipe.crop = start
            straightenBase = nil
        }
        endDrawing()
    }

    /// The button went down on the photo, at a point in pixels of the crop frame. `reach`: how near an end of a line is.
    func pressLine(at point: CGPoint, reach: Double) {
        guard let geometry = lineGeometry else { return }
        _ = drawnLines?.press(at: point, reach: reach, geometry: geometry)
    }

    func dragLine(to point: CGPoint) {
        guard let geometry = lineGeometry else { return }
        drawnLines?.drag(to: point, geometry: geometry)
    }

    func releaseLine() {
        guard let geometry = lineGeometry else { return }
        drawnLines?.release(geometry: geometry)
        followLines()
    }

    /// ⌫ while drawing.
    func removeLastLine() {
        drawnLines?.removeLast()
        tookAwayAt = .now
        followLines()
    }

    /// The crop frame that the photo is shown in; nil when nothing can be drawn.
    var lineGeometry: CropGeometry? {
        guard isDrawing, let size = sourceSize else { return nil }
        return recipe.crop.geometry(sourceSize: size)
    }

    private func followLines() {
        guard let drawnLines, let start = cropBeforeLines, let size = sourceSize else { return }
        setCrop {
            guard drawnLines.lines.count >= 2,
                  let tilt = PerspectiveSolver.tilt(lines: drawnLines.lines, frame: start.turnedSize(sourceSize: size))
            else { return start }
            let base = straightenBase ?? start.straightenBase(sourceSize: size)
            straightenBase = base
            var crop = start
            crop.tilt(to: tilt, base: base, sourceSize: size)
            return crop
        }
    }

    /// "Auto": finds the lines in the photo and sets the three sliders, or says why not.
    func straightenByLines() async {
        guard canCrop, !isFindingLines, let picture else { return }
        endDrawing()
        isFindingLines = true
        defer { isFindingLines = false }
        // The photo as it is turned now, without its crop and tilt.
        var plain = EditRecipe()
        plain.crop.flipped = recipe.crop.flipped
        plain.crop.quarterTurns = recipe.crop.quarterTurns
        let flushes = flushCount
        let image = await picture(plain, LineDetector.workingEdge)
        let found = await Task.detached(priority: .userInitiated) { image.flatMap { LineDetector.tilt(in: $0) } }.value
        // The photo was left, or turned: the answer is for another picture.
        guard flushCount == flushes, recipe.crop.flipped == plain.crop.flipped, recipe.crop.quarterTurns == plain.crop.quarterTurns
        else { return }
        guard let found else { return tell(.noLines) }
        let now = recipe.crop.tilt
        if abs(found.angle - now.angle) < 0.15, abs(found.vertical - now.vertical) < 2, abs(found.horizontal - now.horizontal) < 2 {
            return tell(.straightAlready)
        }
        tilt(to: found)
    }
}

// MARK: - Slider scales and texts

/// Maps a slider value to the 0…1 position of its thumb.
struct EditSliderScale: Sendable {
    var range: ClosedRange<Double>
    var logarithmic = false

    static func linear(_ range: ClosedRange<Double>) -> EditSliderScale {
        EditSliderScale(range: range)
    }

    /// 2000 to 50 000 K on a log scale, so the usual daylight values get most of the track.
    static let temperature = EditSliderScale(range: EditRecipe.temperatureRange, logarithmic: true)

    func position(of value: Double) -> Double {
        let clamped = min(max(value, range.lowerBound), range.upperBound)
        if logarithmic {
            return log(clamped / range.lowerBound) / log(range.upperBound / range.lowerBound)
        }
        return (clamped - range.lowerBound) / (range.upperBound - range.lowerBound)
    }

    func value(at position: Double) -> Double {
        let p = min(max(position, 0), 1)
        if logarithmic {
            return range.lowerBound * pow(range.upperBound / range.lowerBound, p)
        }
        return range.lowerBound + p * (range.upperBound - range.lowerBound)
    }
}

/// Value texts of the sliders.
enum EditSliderFormat {
    /// "+0.50", "−1.25", "0.00".
    static func exposure(_ value: Double) -> String {
        let rounded = (value * 100).rounded() / 100
        let text = String(format: "%.2f", abs(rounded))
        return rounded > 0 ? "+" + text : rounded < 0 ? "−" + text : text
    }

    /// "+12", "−7", "0".
    static func signed(_ value: Double) -> String {
        let rounded = Int(value.rounded())
        return rounded > 0 ? "+\(rounded)" : rounded < 0 ? "−\(-rounded)" : "0"
    }

    /// "40".
    static func amount(_ value: Double) -> String {
        "\(Int(value.rounded()))"
    }

    /// "5,200 K", to the nearest 10 K: a typed value shows as it was typed.
    static func kelvin(_ value: Double) -> String {
        let rounded = Int((value / 10).rounded()) * 10
        return rounded.formatted(.number.locale(Locale(identifier: "en_GB"))) + " K"
    }
}
