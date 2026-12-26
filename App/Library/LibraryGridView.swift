import AppKit

/// A photo of the grid and the part of its tile at a point.
struct GridHit: Equatable {
    enum Part {
        case photo, check, heart, number
    }

    var item: Int
    var part = Part.photo

    var onCheck: Bool { part == .check }
}

/// What the grid asks its controller.
@MainActor
protocol LibraryGridActions: AnyObject {
    func gridItem(at point: CGPoint) -> GridHit?
    func gridClicked(_ hit: GridHit, modifiers: NSEvent.ModifierFlags)
    /// A click on the page beside the photos.
    func gridClickedBeside(modifiers: NSEvent.ModifierFlags)
    /// The photo is held down long enough for a drag to take it; nil when it is let go or dragged.
    func gridHeld(_ item: Int?)
    /// A drag that begins on this photo takes it, held down or not.
    func gridTakes(_ item: Int) -> Bool
    func gridDragged(_ item: Int, with event: NSEvent)
    /// The selection box, from the point of the grid where the button went down. The other points are in the window: the
    /// grid moves below a pointer that stands still.
    func gridBoxBegan(at point: CGPoint, modifiers: NSEvent.ModifierFlags)
    func gridBoxMoved(to windowPoint: CGPoint)
    /// False: back to the photos that were chosen before.
    func gridBoxEnded(keeps: Bool)
    func gridHovered(_ hit: GridHit?)
    func gridMenu(_ item: Int) -> NSMenu?
    func gridKey(_ key: LibraryGridView.Key) -> Bool
    func gridChooseAll()
    /// The Undo of the message at the bottom of the window, else the last one of the window.
    var gridCanUndo: Bool { get }
    func gridUndo()
}

/// The grid view: it takes every click, drag and key itself. `NSCollectionView` only lays out and reuses the tiles; its
/// own selection has no check, and it opens or drags at other moments than the design wants.
///
/// A drag draws a selection box, wherever it begins. It takes the photo instead when the photo is chosen, or when it was
/// held down for `holdTime` first.
final class LibraryGridView: NSCollectionView, NSMenuItemValidation {
    enum Key: Equatable {
        case arrow(LibraryLayout.Direction, extends: Bool)
        case open, delete, escape, favourite
        case zoom(Int)
    }

    weak var actions: (any LibraryGridActions)?

    static let holdTime: TimeInterval = 0.25
    /// A press that moves less than this is a click.
    static let dragDistance: CGFloat = 6

    private struct Press {
        var hit: GridHit?
        var point: CGPoint
        var time: TimeInterval
    }

    private var pointerArea: NSTrackingArea?
    private var press: Press?
    private var hold: Task<Void, Never>?
    private(set) var isBoxing = false

    // MARK: Pointer

    /// The tiles only draw.
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        // The headline sends its presses here too: they begin at the top of what shows.
        var point = convert(event.locationInWindow, from: nil)
        point.y = max(point.y, visibleRect.minY)
        let hit = actions?.gridItem(at: point)
        press = Press(hit: hit, point: point, time: event.timestamp)
        guard let item = hit?.item else { return }
        // Only for the eye: `mouseDragged` looks at the times of the events.
        hold = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.holdTime))
            guard !Task.isCancelled else { return }
            self?.actions?.gridHeld(item)
        }
    }

    private func letGo() {
        hold?.cancel()
        hold = nil
        press = nil
        actions?.gridHeld(nil)
    }

    override func mouseDragged(with event: NSEvent) {
        if isBoxing {
            actions?.gridBoxMoved(to: event.locationInWindow)
            return
        }
        guard let press else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - press.point.x, point.y - press.point.y) > Self.dragDistance else { return }
        letGo()
        if let item = press.hit?.item, event.timestamp - press.time >= Self.holdTime || actions?.gridTakes(item) == true {
            actions?.gridDragged(item, with: event)
        } else {
            isBoxing = true
            actions?.gridBoxBegan(at: press.point, modifiers: event.modifierFlags)
            actions?.gridBoxMoved(to: event.locationInWindow)
        }
    }

    override func mouseUp(with event: NSEvent) {
        if isBoxing { return endBox(keeps: true) }
        guard let press else { return }
        letGo()
        let hit = actions?.gridItem(at: convert(event.locationInWindow, from: nil))
        guard hit?.item == press.hit?.item else { return }
        if let pressed = press.hit {
            actions?.gridClicked(pressed, modifiers: event.modifierFlags)
        } else {
            actions?.gridClickedBeside(modifiers: event.modifierFlags)
        }
    }

    func endBox(keeps: Bool) {
        guard isBoxing else { return }
        isBoxing = false
        actions?.gridBoxEnded(keeps: keeps)
    }

    /// Another page comes in the middle of a press or a box.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        guard newWindow == nil else { return }
        if press != nil { letGo() }
        endBox(keeps: true)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        actions?.gridItem(at: convert(event.locationInWindow, from: nil)).flatMap { actions?.gridMenu($0.item) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // `.inVisibleRect`: AppKit keeps its size.
        guard pointerArea == nil else { return }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(area)
        pointerArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        guard !isBoxing else { return }
        actions?.gridHovered(actions?.gridItem(at: convert(event.locationInWindow, from: nil)))
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }

    override func mouseExited(with event: NSEvent) { actions?.gridHovered(nil) }

    // MARK: Keys

    override func keyDown(with event: NSEvent) {
        if isBoxing {
            if Self.key(event) == .escape { endBox(keeps: false) }
            return
        }
        if let key = Self.key(event), actions?.gridKey(key) == true { return }
        switch event.keyCode {
        case 116: enclosingScrollView?.pageUp(nil)
        case 121: enclosingScrollView?.pageDown(nil)
        case 115: scroll(NSPoint(x: 0, y: 0))
        case 119: scroll(NSPoint(x: 0, y: frame.height))
        default: super.keyDown(with: event)
        }
    }

    static func key(_ event: NSEvent) -> Key? {
        if DeleteKey.matches(event) { return .delete }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control])
        guard modifiers.isEmpty else { return nil }
        let extends = event.modifierFlags.contains(.shift)
        switch event.keyCode {
        case 123: return .arrow(.left, extends: extends)
        case 124: return .arrow(.right, extends: extends)
        case 125: return .arrow(.down, extends: extends)
        case 126: return .arrow(.up, extends: extends)
        case 36, 76, 49: return .open
        case 53: return .escape
        default: break
        }
        switch event.charactersIgnoringModifiers {
        case "+", "=": return .zoom(1)
        case "-", "−", "_": return .zoom(-1)
        case "f", "F": return .favourite
        default: return nil
        }
    }

    override func selectAll(_ sender: Any?) { actions?.gridChooseAll() }

    @objc func undo(_ sender: Any?) { actions?.gridUndo() }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action == #selector(undo(_:)) ? actions?.gridCanUndo == true : true
    }
}
