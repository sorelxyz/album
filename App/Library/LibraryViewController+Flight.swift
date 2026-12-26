import AppKit

// MARK: - A photo grows out of its tile and goes back into it (`PhotoPassage`)

extension LibraryViewController {
    /// Where the tile of a photo is in the window, and its picture; nil when it is not on the screen, has no picture, or is a
    /// video: its page has other things on the picture.
    func flightTile(of id: Int64, in root: NSView) -> (place: FlightPlace, picture: CGImage)? {
        guard view.window != nil, let item = content.assets.firstIndex(where: { $0.id == id }), content.assets[item].kind == .photo,
              let frame = layout.frame(of: item), scrollView.documentVisibleRect.intersects(frame)
        else { return nil }
        gridView.layoutSubtreeIfNeeded()
        guard let cell = gridView.item(at: IndexPath(item: item, section: 0)) as? PhotoCell, let picture = cell.shownPicture
        else { return nil }
        func inWindow(_ rect: CGRect, of view: NSView) -> CGRect {
            let rect = view.convert(rect, to: root)
            return CGRect(x: rect.minX, y: root.bounds.height - rect.maxY, width: rect.width, height: rect.height)
        }
        let tile = inWindow(picture.frame, of: cell.view), clip = scrollView.contentView
        let size = CGSize(width: picture.image.width, height: picture.image.height)
        return FlightPlace.tile(tile, in: inWindow(clip.bounds, of: clip), picture: size).map { ($0, picture.image) }
    }

    /// The photo stands in a group: there is a row under it on its page.
    func hasGroup(_ id: Int64) -> Bool { content.groups.byPhoto[id] != nil }
}
