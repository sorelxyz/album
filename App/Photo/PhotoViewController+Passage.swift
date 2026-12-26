import AppKit
import SwiftUI

// MARK: - The way in and out (`PhotoPassage`)

extension PhotoViewController {
    /// Where the photo is in the window, with y down; nil while the page does not know it yet.
    func photoPlace(in root: NSView) -> FlightPlace? {
        guard state.details?.asset.id == state.assetID, imageView.zoom.canZoom else { return nil }
        let frame = imageView.convert(imageView.bounds, to: root)
        let area = CGRect(x: frame.minX, y: root.bounds.height - frame.maxY, width: frame.width, height: frame.height)
        return FlightPlace.page(imageView.zoom.imageFrame.offsetBy(dx: area.minX, dy: area.minY), in: area)
    }

    /// The picture of the open photo; nil while the page still has the one of the photo before it.
    var shownPicture: CGImage? { state.details?.asset.id == state.assetID ? state.picture : nil }

    /// Where a photo of this shape will be, before the page has read it.
    func expectedPlace(of picture: CGSize, hasRow: Bool, in root: NSView) -> FlightPlace? {
        let tab = state.panel.shown(isPhoto: true)
        let room = PhotoScreen.room(tab: tab, hasRow: hasRow), top = Theme.topBarHeight + room.top
        let area = CGRect(
            x: room.leading, y: top, width: root.bounds.width - room.leading - room.trailing,
            height: root.bounds.height - top - room.bottom)
        return FlightPlace.page(FlightPlace.fit(picture, in: area), in: area)
    }

    /// The page goes. From now on it is only a picture that fades: an edit is saved, a video stops, and the window and the
    /// messages are for the page below. The rest ends when the view leaves the window.
    func leave() {
        guard !isLeaving else { return }
        isLeaving = true
        (view as? PhotoKeyView)?.isLeaving = true
        view.setAccessibilityHidden(true)
        imageView.endHold()
        swap.finish()
        if video.phase == .playing { video.toggle() }
        if let edit = state.edit { Task { await edit.flush() } }
        ai.viewLeft()
        fullScreen.back()
        environment.shell.hasRowBelow = false
    }
}
