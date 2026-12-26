import AppKit

/// A selection box that is being drawn.
struct GridBox {
    /// The corner where the button went down, in the grid.
    var start: CGPoint
    /// The photo nearest `start`, and `start` from its corner: the box stays on it when the photos move (a refresh, a zoom).
    var anchor: (id: Int64, offset: CGPoint)?
    /// The pointer, in the window.
    var pointer: CGPoint
    /// The photos that stay chosen beside the ones in the box (⇧ and ⌘).
    var added: Set<Int64>
    /// The selection before the box, for Esc.
    var before: GridSelection
    /// Scrolls while the pointer stands at an edge of the page.
    var scrolling: Task<Void, Never>?
}

/// How fast the page scrolls while the pointer of a box is at its edge.
enum BoxScroll {
    /// The page begins to scroll this far inside its top and bottom edge.
    static let edge: CGFloat = 44
    /// Points in a second, at most.
    static let fastest: CGFloat = 1_500

    /// The speed for a pointer at `y` in a page of `height`, both from the top: negative is up, 0 is no scrolling.
    static func speed(y: CGFloat, height: CGFloat) -> CGFloat {
        // In a very low page the two edges leave a third in the middle.
        let edge = min(edge, height / 3)
        let depth = y < edge ? y - edge : max(0, y - (height - edge))
        // From slow at the edge to the fastest one and a half edges further.
        return min(max(depth / (edge * 1.5), -1), 1) * fastest
    }
}

/// The box: a flat grey fill over the photos, without a line around it.
final class GridBoxView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { layer?.backgroundColor = NSColor(white: 0.5, alpha: 0.34).cgColor }
    override func isAccessibilityElement() -> Bool { false }
}

// MARK: - The selection box

extension LibraryViewController {
    func gridBoxBegan(at point: CGPoint, modifiers: NSEvent.ModifierFlags) {
        gridHovered(nil)
        var made = GridBox(
            start: point, pointer: gridView.convert(point, to: nil),
            added: modifiers.isDisjoint(with: [.shift, .command]) ? [] : selection.ids, before: selection)
        if let item = layout.item(nearest: point), let frame = layout.frame(of: item), let id = content.assets[item].id {
            made.anchor = (id, CGPoint(x: point.x - frame.minX, y: point.y - frame.minY))
        }
        made.scrolling = Task { [weak self] in
            var last = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(12))
                guard let self, !Task.isCancelled else { return }
                let now = ContinuousClock.now
                self.scrollAtTheEdge(min(last.duration(to: now) / .seconds(1), 0.05))
                last = now
            }
        }
        box = made
    }

    func gridBoxMoved(to windowPoint: CGPoint) {
        box?.pointer = windowPoint
        updateBox()
    }

    func gridBoxEnded(keeps: Bool) {
        guard let ended = box else { return }
        ended.scrolling?.cancel()
        box = nil
        boxView.isHidden = true
        if !keeps, selection != ended.before {
            selection = ended.before
            selectionChanged()
        }
        guard view.window != nil else { return }
        hover(at: ended.pointer)
    }

    /// The box in the grid: from its start to the pointer, inside the page.
    private var boxRect: CGRect? {
        guard let box else { return nil }
        let pointer = gridView.convert(box.pointer, from: nil)
        let rect = CGRect(
            x: min(box.start.x, pointer.x), y: min(box.start.y, pointer.y), width: abs(pointer.x - box.start.x),
            height: abs(pointer.y - box.start.y))
        // Not the photos behind the headline or below the window: the page scrolls to them first.
        let visible = scrollView.documentVisibleRect
        let page = CGRect(
            x: 0, y: min(box.start.y, visible.minY), width: visible.width,
            height: max(box.start.y, visible.maxY) - min(box.start.y, visible.minY))
        return rect.intersection(page)
    }

    /// Chooses the photos in the box and draws it.
    func updateBox() {
        guard let box, let rect = boxRect else { return }
        let touched = rect.isNull ? [] : layout.items(touching: rect).compactMap { content.assets[$0].id }
        let before = selection.ids
        selection.box(touched, adding: box.added)
        if selection.ids != before { selectionChanged() }

        boxView.isHidden = false
        boxView.frame = view.convert(rect, from: gridView).intersection(scrollView.frame)
    }

    /// The photos moved in the grid: the corner of the box goes with the photo that it was at.
    func anchorBox() {
        guard let anchor = box?.anchor, let item = content.assets.firstIndex(where: { $0.id == anchor.id }),
              let frame = layout.frame(of: item) else { return updateBox() }
        box?.start = CGPoint(
            x: frame.minX + min(anchor.offset.x, frame.width + Theme.gap),
            y: frame.minY + min(anchor.offset.y, frame.height + Theme.gap))
        updateBox()
    }

    private func scrollAtTheEdge(_ time: TimeInterval) {
        guard let box else { return }
        let visible = scrollView.documentVisibleRect
        let y = gridView.convert(box.pointer, from: nil).y - visible.minY
        let speed = BoxScroll.speed(y: y, height: visible.height)
        guard speed != 0 else { return }
        scroll(toY: visible.minY + speed * time)
        // `visibleAreaChanged` updates the box.
    }
}
