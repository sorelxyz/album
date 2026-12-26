import AppKit

extension LibraryViewController {
    /// Drags the photo, or all chosen photos when it is one of them, to an album in the sidebar. A photo that is not chosen
    /// must be held down first (`LibraryGridView.holdTime`).
    func gridDragged(_ item: Int, with event: NSEvent) {
        guard content.assets.indices.contains(item), let id = content.assets[item].id, let frame = layout.frame(of: item)
        else { return }
        let dragsChosen = selection.contains(id)
        let ids = dragsChosen ? chosen.compactMap(\.id) : [id]
        let environment = environment
        gridHovered(nil)
        let first = content.assets.first { $0.id == ids.first } ?? content.assets[item]
        let picture = environment.thumbnails.cachedImage(hash: first.contentHash, tier: ThumbnailLoader.tiers[0])
        let image = DragPicture.image(picture, aspect: Double(frame.width / max(frame.height, 1)), count: ids.count)
        let pasteboard = NSPasteboardItem()
        pasteboard.setString("\(ids.count)", forType: AssetDrag.pasteboardType)
        let dragging = NSDraggingItem(pasteboardWriter: pasteboard)
        let point = gridView.convert(event.locationInWindow, from: nil)
        dragging.setDraggingFrame(
            CGRect(x: point.x - image.size.width / 2, y: point.y - image.size.height / 2, width: image.size.width,
                   height: image.size.height), contents: image)
        dragSource.ended = { [weak self] dropped in
            environment.draggedAssets = []
            if dropped, dragsChosen { self?.clearSelection() }
        }
        environment.draggedAssets = ids
        let session = gridView.beginDraggingSession(with: [dragging], event: event, source: dragSource)
        session.animatesToStartingPositionsOnCancelOrFail = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }
}

/// The source of a drag of photos. It stays inside the app.
final class AssetDragSource: NSObject, NSDraggingSource {
    /// True when an album took the photos.
    var ended: (Bool) -> Void = { _ in }

    func draggingSession(
        _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
    ) -> NSDragOperation {
        context == .withinApplication ? .copy : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        ended(!operation.isEmpty)
    }
}

/// The picture under the pointer during a drag: the first photo, small, with the number of photos.
@MainActor
enum DragPicture {
    static let side: CGFloat = 120
    /// The number sticks out of the photo by this much.
    static let margin: CGFloat = 9

    static func image(_ photo: CGImage?, aspect: Double, count: Int) -> NSImage {
        let size = aspect >= 1
            ? CGSize(width: side, height: (side / aspect).rounded()) : CGSize(width: (side * aspect).rounded(), height: side)
        return NSImage(size: CGSize(width: size.width + 2 * margin, height: size.height + 2 * margin), flipped: false) { bounds in
            let frame = bounds.insetBy(dx: margin, dy: margin)
            Theme.fill.setFill()
            frame.fill()
            if let photo { NSImage(cgImage: photo, size: frame.size).draw(in: frame) }
            guard count > 1 else { return true }
            let text = NSAttributedString(string: count.formatted(), attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold), .foregroundColor: Theme.onInk,
            ])
            let words = text.size()
            let width = max(24, words.width + 14)
            let badge = CGRect(x: bounds.maxX - width, y: bounds.maxY - 24, width: width, height: 24)
            Theme.ink.setFill()
            NSBezierPath(roundedRect: badge, xRadius: 12, yRadius: 12).fill()
            text.draw(at: CGPoint(x: badge.midX - words.width / 2, y: badge.midY - words.height / 2))
            return true
        }
    }
}
