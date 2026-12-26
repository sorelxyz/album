import AppKit
import ImageIO
import Observation
import RollCore
import RollEngine
import Synchronization

/// The edits of card photos that the engine does not have yet, by item id. `EditPanelModel` gives up a save that
/// failed; this keeps the edit, so that the photo shows it again and the import can try once more or stop.
final class UnsavedReviewEdits: Sendable {
    private let recipes = Mutex<[String: EditRecipe]>([:])

    var all: [String: EditRecipe] { recipes.withLock { $0 } }

    func recipe(_ itemID: String) -> EditRecipe? { recipes.withLock { $0[itemID] } }

    func willSave(_ recipe: EditRecipe, _ itemID: String) {
        recipes.withLock { $0[itemID] = recipe }
    }

    /// The engine has `recipe` now. A newer edit of the same photo still waits.
    func didSave(_ recipe: EditRecipe, _ itemID: String) {
        recipes.withLock { if $0[itemID] == recipe { $0[itemID] = nil } }
    }

    func forget(_ itemID: String) {
        recipes.withLock { $0[itemID] = nil }
    }
}

/// `EditService` for one card photo: the engine's card session holds the recipe until the import. The service
/// is bound to its file; `assetID` means nothing here (the photo has no asset yet).
struct ReviewEditService: EditService {
    let engine: any RollEngineAPI
    let cardID: String
    let itemID: String
    let unsaved: UnsavedReviewEdits

    func edit(assetID: Int64) async throws -> EditRecipe? {
        if let recipe = unsaved.recipe(itemID) { return recipe }
        return try await engine.reviewRecipe(cardID: cardID, itemID: itemID)
    }
    func saveEdit(assetID: Int64, recipe: EditRecipe) async throws {
        unsaved.willSave(recipe, itemID)
        try await engine.saveReviewRecipe(cardID: cardID, itemID: itemID, recipe: recipe)
        unsaved.didSave(recipe, itemID)
    }
    /// When this fails, the photo still shows its edit, so nothing changes here.
    func revertEdit(assetID: Int64) async throws {
        try await engine.saveReviewRecipe(cardID: cardID, itemID: itemID, recipe: EditRecipe())
        unsaved.forget(itemID)
    }
}

/// Frames of a card photo: the engine reads the card and renders, the app only decodes.
struct ReviewPreviewSource: EditPreviewSource {
    let engine: any RollEngineAPI
    let cardID: String
    let itemID: String

    func open() async throws -> EditPreviewRenderer.Info {
        let info = try await engine.reviewEditSource(cardID: cardID, itemID: itemID)
        return EditPreviewRenderer.Info(
            isRAW: info.isRAW, size: CGSize(width: info.width, height: info.height),
            asShotTemperature: info.asShotTemperature, asShotTint: info.asShotTint,
            supportsLensCorrection: info.supportsLensCorrection, supportsEnhanced: info.supportsEnhanced)
    }

    func render(recipe: EditRecipe, maxPixel: Int, wholeFrame: Bool) async -> CGImage? {
        guard let data = try? await engine.renderReviewItem(
            cardID: cardID, itemID: itemID, recipe: recipe, maxPixel: maxPixel, wholeFrame: wholeFrame)
        else { return nil }
        return await Task.detached(priority: .userInitiated) { () -> CGImage? in
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            return CGImageSourceCreateImageAtIndex(
                source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }.value
    }

    /// The engine keeps one original and drops it by itself.
    func close() async {}
}

/// The edit and the live render of the photo in the importer's one-by-one view, with the same
/// `EditPanelModel` and `EditPreviewController` as the library's photo view.
///
/// It starts to render when the Edit tab opens or the photo is zoomed past its preview. Browsing
/// opens the original after a short stop, so fast ← → does not read every file from the card.
/// The review owns it (not the one-by-one view), so "Import" can wait for the last save in the
/// grid too.
@MainActor
@Observable
final class ImportPhotoEditor {
    /// The long edge to assume until the original is open (24 megapixels, the LUMIX S5IIX).
    static let assumedLongEdge = 6000
    /// The largest frame while a slider moves: it crosses XPC.
    static let adjustingMaxPixel = 1600

    private(set) var itemID: String?
    /// The current photo's edit; nil for a video.
    private(set) var model: EditPanelModel?
    private(set) var source: EditPreviewController.SourceState = .loading
    /// The last live render; shown instead of the preview once it exists.
    private(set) var image: CGImage?
    /// `image` is a crop-mode render: the whole turned photo.
    private(set) var imageIsWholeFrame = false

    @ObservationIgnored private let engine: any RollEngineAPI
    @ObservationIgnored private let cardID: String
    @ObservationIgnored private let settle: Duration
    @ObservationIgnored private let toasts: ToastCenter?
    @ObservationIgnored private let presets: PresetsModel?
    @ObservationIgnored private let unsavedEdits: UnsavedEdits?
    @ObservationIgnored private let onEdited: @MainActor (String) -> Void
    @ObservationIgnored private let preview = EditPreviewController()
    @ObservationIgnored private var settleTask: Task<Void, Never>?
    /// The saves of photos that were left.
    @ObservationIgnored private var flushes: Task<Void, Never>?
    @ObservationIgnored private let unsaved = UnsavedReviewEdits()
    /// The picture before the photo was held.
    @ObservationIgnored private var imageBeforeHold: CGImage?

    /// `onEdited` runs after each save or reset, with the item's id. `toasts` shows the messages of the edit.
    init(
        engine: any RollEngineAPI, cardID: String, settle: Duration = .milliseconds(250), toasts: ToastCenter? = nil,
        presets: PresetsModel? = nil, unsavedEdits: UnsavedEdits? = nil, onEdited: @escaping @MainActor (String) -> Void
    ) {
        self.engine = engine
        self.cardID = cardID
        self.settle = settle
        self.toasts = toasts
        self.presets = presets
        self.unsavedEdits = unsavedEdits
        self.onEdited = onEdited
        preview.onSource = { [weak self] state in
            guard let self else { return }
            source = state
            if case .ready(let info) = state { model?.sourceSize = info.size }
        }
        preview.onImage = { [weak self] image, wholeFrame in
            guard let self else { return }
            self.image = image
            model?.frame = image
            imageIsWholeFrame = wholeFrame
        }
    }

    /// Starts with another item (nil: none); saves a pending change of the last one.
    func show(_ item: ReviewItem?) {
        guard item?.id != itemID else { return }
        leave()
        guard let item else { return }
        itemID = item.id
        guard item.kind == .photo else { return }
        let id = item.id
        let model = EditPanelModel(
            assetID: 0, service: service(id),
            tell: { [weak self, toasts] model, notice in
                toasts?.show(notice, of: model) { self?.itemID == id ? self?.model : nil }
            },
            onSaved: { [onEdited] in onEdited(id) })
        model.picture = { [weak self] recipe, maxPixel in await self?.preview.picture(recipe, maxPixel: maxPixel) }
        model.presets = presets
        model.unsavedEdits = unsavedEdits
        model.onStep = { [toasts] in toasts?.dismissEdit() }
        self.model = model
        Task { await model.load() }
        settleTask = Task { [weak self, settle] in
            guard (try? await Task.sleep(for: settle)) != nil else { return }
            self?.openOriginal()
        }
    }

    /// The photo is held down, then let go: the edited picture is back at once, also for a throw that starts with the same
    /// press.
    func hold(_ isDown: Bool, keepsCrop: Bool) {
        if isDown { imageBeforeHold = image }
        model?.showBefore(isDown, keepsCrop: keepsCrop)
        if !isDown {
            image = imageBeforeHold
            imageBeforeHold = nil
        }
    }

    /// Closes the photo and saves a pending change.
    func leave() {
        settleTask?.cancel()
        if let model {
            let earlier = flushes
            flushes = Task {
                await earlier?.value
                await model.flush()
            }
        }
        itemID = nil
        model = nil
        source = .loading
        image = nil
        imageBeforeHold = nil
        imageIsWholeFrame = false
        preview.close()
    }

    private func service(_ itemID: String) -> ReviewEditService {
        ReviewEditService(engine: engine, cardID: cardID, itemID: itemID, unsaved: unsaved)
    }

    /// Saves every change and tries failed saves once more. Returns the ids of the photos whose edit the engine still
    /// does not have.
    @discardableResult
    func flush() async -> Set<String> {
        await flushes?.value
        await model?.flush()
        for (id, recipe) in unsaved.all where (try? await service(id).saveEdit(assetID: 0, recipe: recipe)) != nil {
            onEdited(id)
        }
        return Set(unsaved.all.keys)
    }

    private func openOriginal() {
        guard let itemID, model != nil else { return }
        settleTask?.cancel()
        preview.open(
            key: itemID, source: ReviewPreviewSource(engine: engine, cardID: cardID, itemID: itemID))
    }

    /// Asks for the frame the view needs, if it needs one. `editing`: the Edit tab is open.
    /// `shownLongEdge`: the pixels of the image on screen.
    func requestRender(editing: Bool, zoom: PhotoZoom, viewSize: CGSize, backingScale: CGFloat, shownLongEdge: Int) {
        guard let model else { return }
        let needsSharper = !zoom.isFit && zoom.sharpLongEdgePixels > shownLongEdge
        // Once there is a live render it follows the edit, also after the Edit tab closed (a crop that just ended). The
        // original of a photo that is held needs one too.
        guard editing || needsSharper || image != nil || model.showsBefore else { return }
        openOriginal()
        // Before the recipe is known, a render would show the photo without its edit.
        guard model.isLoaded else { return }
        var request = EditPreviewController.request(
            for: model, source: source, zoom: zoom, viewSize: viewSize, backingScale: backingScale)
        if model.isAdjusting { request.maxPixel = min(request.maxPixel, Self.adjustingMaxPixel) }
        preview.request(request)
    }
}
