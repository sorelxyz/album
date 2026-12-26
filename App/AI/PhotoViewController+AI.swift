import AppKit

/// The photo page under the black AI screen.
extension PhotoViewController: AIPage {
    var aiPhotoID: Int64? { state.isPhoto && state.details?.asset.id == state.assetID ? state.assetID : nil }
    var aiAssetID: Int64 { state.assetID }
    var aiCanOpen: Bool { state.isPhoto && state.edit?.holdsPhoto != true && imageView.image != nil }
    var aiShowsBox: Bool { state.shownTab == .edit && state.edit?.holdsPhoto != true }
    var aiShowsHold: Bool { aiShowsBox && state.edit?.hasBefore() == true }
    var aiShowsOriginal: Bool { state.edit?.showsBefore == true }
    var aiPanelIsOpen: Bool { state.shownTab != nil }
    var aiPanelLayer: CALayer? { panelHost?.layer }
    var aiPicture: CGImage? { imageView.image }
    var aiPictureSize: CGSize { imageView.zoom.contentSize }

    var aiStage: CGRect {
        let frame = imageView.frame
        return CGRect(x: frame.minX, y: view.bounds.height - frame.maxY, width: frame.width, height: frame.height)
    }

    var aiPhotoFrame: CGRect { imageView.zoom.imageFrame.offsetBy(dx: aiStage.minX, dy: aiStage.minY) }

    func aiWillOpen() -> Task<Void, Never>? {
        imageView.endHold()
        panelMotion?.stop()
        guard let edit = state.edit else { return nil }
        edit.showBefore(false)
        edit.mask.leave()
        return Task { await edit.flush() }
    }

    func aiShowOriginal(_ isShown: Bool) { state.edit?.showBefore(isShown, keepsCrop: !imageView.zoom.isFit) }

    func aiShowPhoto(_ isShown: Bool) { imageView.isHidden = !isShown }

    func aiShowControls(_ isShown: Bool) {
        controlsHost?.isHidden = !isShown
        panelHost?.isHidden = !isShown || state.shownTab == nil
    }

    func aiGo(to assetID: Int64) {
        environment.openPhoto(assetID, context: context)
        show(assetID: assetID, context: context)
    }

    func aiTakeKeyboard() { view.window?.makeFirstResponder(view) }

    func aiShows(_ assetID: Int64) -> Bool {
        guard state.assetID == assetID, state.details?.asset.id == assetID, let image = imageView.image else { return false }
        // The first picture from memory is small; the next one is on its way.
        let needed = min(CGFloat(imageView.zoom.fitLongEdgePixels), CGFloat(state.fullLongEdge), 2560)
        return CGFloat(max(image.width, image.height)) >= needed * 0.7
    }
}
