import AppKit
import RollCore
import SwiftUI

/// The wall of small photos on the backup page. A photo is grey and pale until it is in both clouds; then its colours come
/// with a short fade. A click opens it.
struct BackupWallView: NSViewRepresentable {
    var wall: BackupWall
    var pictures: WallPictures
    var rowHeight: Double
    var open: (Int64) -> Void

    func makeNSView(context: Context) -> WallScrollView {
        WallScrollView(wall: wall, pictures: pictures)
    }

    func updateNSView(_ view: WallScrollView, context: Context) {
        view.content.open = open
        // Reading the numbers here makes SwiftUI call this again when they change.
        view.update(rowHeight: rowHeight, version: wall.version, changes: wall.changes, pictures: wall.pictures)
    }
}

/// Scrolls the wall. It stays at the place where the backup works, until the user scrolls away from it.
final class WallScrollView: NSScrollView {
    let content: WallContentView
    private let wall: BackupWall
    private var rowHeight = 0.0
    private var version = -1
    private var changes = -1
    private var pictures = 0
    private var laidOut = CGSize.zero
    private var follows = true

    init(wall: BackupWall, pictures: WallPictures) {
        self.wall = wall
        content = WallContentView(wall: wall, pictures: pictures)
        super.init(frame: .zero)
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        automaticallyAdjustsContentInsets = false
        contentInsets = NSEdgeInsets()
        documentView = content
        contentView.postsBoundsChangedNotifications = true
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(didScroll), name: NSView.boundsDidChangeNotification, object: contentView)
        center.addObserver(self, selector: #selector(userDidScroll), name: NSScrollView.didLiveScrollNotification, object: self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func update(rowHeight: Double, version: Int, changes: Int, pictures: Int) {
        let shape = version != self.version || rowHeight != self.rowHeight
        if shape {
            self.rowHeight = rowHeight
            self.version = version
            laidOut = .zero
            needsLayout = true
        } else if changes != self.changes {
            content.showStates(animated: true)
            follow(animated: true)
        }
        self.changes = changes
        if pictures != self.pictures {
            self.pictures = pictures
            content.loadPicturesAgain()
        }
    }

    override func layout() {
        super.layout()
        guard bounds.size != laidOut, bounds.width > 1, rowHeight > 0 else { return }
        laidOut = bounds.size
        content.lay(rows: wall.rows(width: bounds.width, rowHeight: rowHeight), width: bounds.width)
        follow(animated: false)
        content.showVisible()
    }

    @objc private func didScroll() { content.showVisible() }

    @objc private func userDidScroll() {
        guard let row = frontRow else { return }
        follows = contentView.bounds.intersects(row)
    }

    private var frontRow: CGRect? {
        wall.front.flatMap { content.frame(of: $0) }.map { CGRect(x: 0, y: $0.minY, width: bounds.width, height: $0.height) }
    }

    /// Keeps the row where the backup works in the upper half: done photos above it, the ones that wait below it.
    private func follow(animated: Bool) {
        guard follows, let row = frontRow else { return }
        let view = contentView.bounds
        let last = max(0, content.frame.height - view.height)
        if animated, row.minY >= view.minY, row.maxY <= view.minY + view.height * 0.65 { return }
        let target = min(last, max(0, row.midY - view.height * 0.4))
        guard abs(target - view.minY) > 0.5 else { return }
        let origin = NSPoint(x: 0, y: target.rounded())
        if animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.6
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                contentView.animator().setBoundsOrigin(origin)
            }
        } else {
            contentView.setBoundsOrigin(origin)
        }
        reflectScrolledClipView(contentView)
    }
}

/// The photos of the wall as layers. Only the rows on screen, and some around them, have one.
final class WallContentView: NSView {
    var open: (Int64) -> Void = { _ in }

    private let wall: BackupWall
    private let pictures: WallPictures
    private var rows = JustifiedRows(aspects: [], width: 1, targetHeight: 1, gap: 0)
    private var cells: [Int: WallCell] = [:]
    private var spare: [WallCell] = []
    private var pressed: Int?

    init(wall: BackupWall, pictures: WallPictures) {
        self.wall = wall
        self.pictures = pictures
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    /// The number of photos that have a layer now.
    var cellCount: Int { cells.count }

    // MARK: Rows

    func lay(rows: JustifiedRows, width: Double) {
        self.rows = rows
        setFrameSize(NSSize(width: width, height: max(rows.height, 1)))
        for cell in cells.values { recycle(cell) }
        cells = [:]
    }

    func frame(of index: Int) -> CGRect? {
        guard let row = row(where: { $0.range.upperBound > index }), rows.rows[row].range.contains(index) else { return nil }
        return rows.rows[row].frames[index - rows.rows[row].range.lowerBound]
    }

    /// The first row for which `passes` is true (it stays true for the rows after it).
    private func row(where passes: (JustifiedRows.Row) -> Bool) -> Int? {
        var low = 0, high = rows.rows.count
        while low < high {
            let middle = (low + high) / 2
            if passes(rows.rows[middle]) { high = middle } else { low = middle + 1 }
        }
        return low < rows.rows.count ? low : nil
    }

    private func photos(in rect: CGRect) -> Range<Int> {
        guard rect.height > 0, let first = row(where: { $0.y + $0.height > rect.minY }) else { return 0..<0 }
        let end = row { $0.y >= rect.maxY } ?? rows.rows.count
        guard end > first else { return 0..<0 }
        return rows.rows[first].range.lowerBound..<rows.rows[end - 1].range.upperBound
    }

    // MARK: Cells

    func showVisible() {
        guard let clip = superview as? NSClipView else { return }
        let wanted = photos(in: clip.bounds.insetBy(dx: 0, dy: -clip.bounds.height / 2)).clamped(to: 0..<wall.photos.count)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, cell) in cells where !wanted.contains(index) {
            recycle(cell)
            cells[index] = nil
        }
        for index in wanted where cells[index] == nil {
            guard let frame = frame(of: index) else { continue }
            let cell = spare.popLast() ?? WallCell()
            cells[index] = cell
            if cell.layer.superlayer == nil { layer?.addSublayer(cell.layer) }
            cell.layer.isHidden = false
            cell.layer.frame = frame
            cell.show(wall.photos[index], pictures: pictures, empty: emptyColour)
        }
        CATransaction.commit()
    }

    private func recycle(_ cell: WallCell) {
        cell.clear()
        cell.layer.isHidden = true
        spare.append(cell)
    }

    /// Gives the photos on screen the state that they have now.
    func showStates(animated: Bool) {
        let fades = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        for (index, cell) in cells where wall.photos.indices.contains(index) {
            cell.setDone(wall.photos[index].state == .inBothClouds, fades: fades)
        }
    }

    func loadPicturesAgain() {
        pictures.forget()
        for (index, cell) in cells where wall.photos.indices.contains(index) {
            cell.load(wall.photos[index].contentHash, pictures: pictures)
        }
    }

    private var emptyColour: CGColor {
        var colour = Theme.fill.cgColor
        effectiveAppearance.performAsCurrentDrawingAppearance { colour = Theme.fill.cgColor }
        return colour
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let colour = emptyColour
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for cell in cells.values { cell.layer.backgroundColor = colour }
        CATransaction.commit()
    }

    // MARK: Clicks

    private func photo(at event: NSEvent) -> Int? {
        let point = convert(event.locationInWindow, from: nil)
        return photos(in: CGRect(x: 0, y: point.y, width: 1, height: 0.5)).first { frame(of: $0)?.contains(point) == true }
    }

    override func mouseDown(with event: NSEvent) { pressed = photo(at: event) }

    override func mouseUp(with event: NSEvent) {
        defer { pressed = nil }
        guard let pressed, photo(at: event) == pressed, wall.photos.indices.contains(pressed) else { return }
        open(wall.photos[pressed].assetID)
    }

    // MARK: VoiceOver

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .list }
    override func accessibilityLabel() -> String? { "Photos" }

    /// AppKit does not keep the elements that it gets.
    private var elements: (key: ElementsKey, all: [WallPhotoElement])?

    private struct ElementsKey: Equatable {
        var photos: Range<Int>
        var version: Int
        var changes: Int
    }

    override func accessibilityChildren() -> [Any]? {
        guard let clip = superview as? NSClipView else { return [] }
        let shown = photos(in: clip.bounds).clamped(to: 0..<wall.photos.count)
        let key = ElementsKey(photos: shown, version: wall.version, changes: wall.changes)
        if elements?.key != key {
            elements = (key, shown.map { index in
                WallPhotoElement(view: self, index: index, photo: wall.photos[index], count: wall.photos.count)
            })
        }
        return elements?.all
    }

    fileprivate func screenFrame(of index: Int) -> NSRect {
        frame(of: index).map { NSAccessibility.screenRect(fromView: self, rect: $0) } ?? .zero
    }
}

/// One photo of the wall for VoiceOver.
private final class WallPhotoElement: NSAccessibilityElement {
    private let place: @MainActor @Sendable () -> NSRect
    private let press: @MainActor @Sendable () -> Void

    @MainActor
    init(view: WallContentView, index: Int, photo: BackupPhoto, count: Int) {
        place = { [weak view] in view?.screenFrame(of: index) ?? .zero }
        press = { [weak view] in view?.open(photo.assetID) }
        super.init()
        setAccessibilityParent(view)
        setAccessibilityRole(.button)
        setAccessibilityLabel("Photo \((index + 1).formatted()) of \(count.formatted()), \(BackupTexts.place(photo.state))")
    }

    // AppKit asks on the main thread.
    override func accessibilityFrame() -> NSRect {
        let place = place
        return MainActor.assumeIsolated { place() }
    }

    override func accessibilityPerformPress() -> Bool {
        let press = press
        MainActor.assumeIsolated { press() }
        return true
    }
}

/// One photo of the wall.
@MainActor
private final class WallCell {
    /// A photo that waits: grey, and this much of it.
    static let waiting: Float = 0.28

    let layer = CALayer()
    private var pair: WallPictures.Pair?
    private var isDone = false
    private var task: Task<Void, Never>?

    init() {
        layer.contentsGravity = .resizeAspectFill
        layer.masksToBounds = true
    }

    func show(_ photo: BackupPhoto, pictures: WallPictures, empty: CGColor) {
        isDone = photo.state == .inBothClouds
        layer.backgroundColor = empty
        layer.opacity = isDone ? 1 : Self.waiting
        if let pair = pictures.cached(photo.contentHash) { set(pair) } else { load(photo.contentHash, pictures: pictures) }
    }

    func load(_ hash: String, pictures: WallPictures) {
        task?.cancel()
        task = Task { [weak self] in
            guard let pair = await pictures.pair(hash), !Task.isCancelled else { return }
            self?.set(pair)
        }
    }

    private func set(_ pair: WallPictures.Pair) {
        self.pair = pair
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = isDone ? pair.colour : pair.grey
        CATransaction.commit()
    }

    func setDone(_ done: Bool, fades: Bool) {
        guard done != isDone else { return }
        let before = (contents: layer.contents, opacity: layer.presentation()?.opacity ?? layer.opacity)
        isDone = done
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = done ? 1 : Self.waiting
        if let pair { layer.contents = done ? pair.colour : pair.grey }
        CATransaction.commit()
        guard fades else { return }
        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = before.opacity
        opacity.toValue = layer.opacity
        let contents = CABasicAnimation(keyPath: "contents")
        contents.fromValue = before.contents
        contents.toValue = layer.contents
        let fade = CAAnimationGroup()
        fade.animations = pair == nil ? [opacity] : [opacity, contents]
        fade.duration = 0.9
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(fade, forKey: "state")
    }

    func clear() {
        task?.cancel()
        task = nil
        pair = nil
        layer.removeAllAnimations()
        layer.contents = nil
    }
}
