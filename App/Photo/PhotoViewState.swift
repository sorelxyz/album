import CoreGraphics
import Observation
import RollCore

/// What the photo screen shows.
@MainActor
@Observable
final class PhotoViewState {
    var assetID: Int64 = 0
    var details: PhotoDetails?
    var image: CGImage?
    var drawer: InfoDrawerModel?
    /// The 1-based place of the asset in its context, and the number of assets.
    var position: Int?
    var count = 0
    /// "12 of 6,204" (`PhotoTitle.place`).
    var place: String?
    var panel = PhotoPanel()
    /// Counts each time that the user opens, changes or closes the panel. The page moves with these, and not with the next
    /// photo or with the photo alone.
    private(set) var panelTurns = 0
    /// What the panel shows while it goes away.
    struct Leaving {
        var tab: PhotoPanelTab
        var export: ExportModel?
    }
    var leaving: Leaving?
    var chevrons: [PhotoEdge: ChevronTone] = [:]
    /// The photo is alone on black over the full screen (`FullScreen`): the panel comes back after it.
    var isAlone = false

    // MARK: Edits

    /// The open photo's edit; nil for videos.
    var edit: EditPanelModel?
    var editSource: EditPreviewController.SourceState = .loading
    /// The live render of the edit; shown instead of `image` once it exists.
    var editImage: CGImage?
    /// `editImage` is a crop-mode render: the whole turned photo, without the crop.
    var editImageWholeFrame = false
    /// `editImage` comes from a small copy that has too few pixels for it (`EditPreviewController.isShortOfPixels`).
    var editImageIsShort = false
    /// What the open small copy needs from the original (`EditPreviewController.onOriginal`).
    var original = EditPreviewController.OriginalState.notNeeded
    /// Photos and videos whose original the user asked for by hand and that are on their way.
    var downloading: Set<Int64> = []
    var isGettingOriginal: Bool { original == .coming || downloading.contains(assetID) }

    /// What the photo area shows. A small copy has few pixels for a deep crop, and the thumbnail of the crop was made from
    /// the original: then the thumbnail stays until the user changes something or the original is here.
    var picture: CGImage? {
        guard let editImage else { return image }
        guard editImageIsShort, let image, let edit, edit.isLoaded, edit.isUntouched,
              !editImageWholeFrame, edit.previewRecipe == edit.recipe, edit.recipe.optics.lensCorrection,
              Double(max(image.width, image.height)) > Double(max(editImage.width, editImage.height)) * 1.1
        else { return editImage }
        return image
    }

    /// "Save as JPG" for the open photo, while the panel shows it.
    var export: ExportModel?

    /// The long edge of the original in pixels, from the catalog.
    var fullLongEdge: Int { max(details?.asset.pixelWidth ?? 0, details?.asset.pixelHeight ?? 0) }

    /// The row under the photo: with Edit open its place belongs to the box for the AI.
    var showsRow: Bool {
        (details?.family.isEmpty == false || details?.group.isEmpty == false) && !isAlone && shownTab != .edit
    }

    var isPhoto: Bool { details?.asset.kind == .photo }

    /// The open part of the panel; nil when it is closed or nothing is loaded yet.
    var shownTab: PhotoPanelTab? { details == nil || isAlone ? nil : panel.shown(isPhoto: isPhoto) }

    /// An icon in the bar or its key. Leaving the edit list keeps the crop and what the lines did, as Done does, puts the
    /// mask away, and ends Before.
    func press(_ tab: PhotoPanelTab) {
        turn { $0.press(tab, isPhoto: isPhoto) }
        guard shownTab != .edit else { return }
        edit?.leaveModes()
        edit?.mask.leave()
        edit?.showBefore(false)
    }

    /// Crop mode needs the edit list.
    func showEdit() { turn { $0.show(.edit) } }

    private func turn(_ change: (inout PhotoPanel) -> Void) {
        let before = shownTab
        change(&panel)
        guard shownTab != before else { return }
        leaving = shownTab == nil ? before.map { Leaving(tab: $0, export: export) } : nil
        panelTurns += 1
    }

    func canStep(_ edge: PhotoEdge) -> Bool {
        guard let position, edit?.holdsPhoto != true, edit?.mask.tool == nil else { return false }
        return edge == .previous ? position > 1 : position < count
    }
}
