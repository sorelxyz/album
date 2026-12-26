import AppKit

/// The library grid layout: one run of justified rows over all photos, in which a favourite is two rows high (`LibraryRows`).
///
/// `arrange()` computes every frame once per change; lookups use binary search over the rows, which are sorted by y, so
/// scrolling costs O(log n) per pass. A row with a tall favourite counts as one row here: it holds two lines of photos.
final class LibraryLayout: NSCollectionViewLayout {
    /// Aspect ratios (width / height), one per photo.
    var aspects: [Double] = [] {
        didSet { needsArranging() }
    }

    /// The indexes of the photos that are two rows high when there is room beside them, sorted.
    var tall: [Int] = [] {
        didSet { if tall != oldValue { needsArranging() } }
    }

    var rowHeight: Double = Theme.rowHeightDefault {
        didSet { if rowHeight != oldValue { needsArranging() } }
    }

    var insets = NSEdgeInsets(top: 0, left: Theme.pageLeading, bottom: 90, right: Theme.pageTrailing) {
        didSet { if insets.right != oldValue.right { needsArranging() } }
    }

    struct Row {
        var minY: CGFloat
        var maxY: CGFloat
        var items: Range<Int>
    }

    private(set) var rows: [Row] = []
    private var frames: [CGRect] = []
    private var contentSize: NSSize = .zero
    private var arrangedWidth: CGFloat = -1
    private var isStale = true

    private func needsArranging() {
        isStale = true
        invalidateLayout()
    }

    override func prepare() {
        super.prepare()
        arrange()
    }

    /// Computes the frames for the current width, unless they are up to date.
    func arrange() {
        let boundsWidth = collectionView?.enclosingScrollView?.contentView.bounds.width ?? collectionView?.bounds.width ?? 0
        guard isStale || boundsWidth != arrangedWidth else { return }
        isStale = false
        arrangedWidth = boundsWidth
        let width = max(boundsWidth - insets.left - insets.right, 100)
        let layout = LibraryRows(
            aspects: aspects, favourites: tall, width: Double(width), targetHeight: rowHeight, gap: Double(Theme.gap))
        frames = layout.frames.map { $0.offsetBy(dx: insets.left, dy: insets.top) }
        rows = layout.rows.map { Row(minY: insets.top + $0.minY, maxY: insets.top + $0.maxY, items: $0.items) }
        contentSize = NSSize(width: boundsWidth, height: insets.top + layout.height + insets.bottom)
    }

    override var collectionViewContentSize: NSSize { contentSize }

    /// The height of the photos, without the space below them.
    var photosHeight: CGFloat { max(contentSize.height - insets.bottom, 1) }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        newBounds.width != arrangedWidth
    }

    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        items(in: rect).map(attributes)
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        frames.indices.contains(indexPath.item) ? attributes(indexPath.item) : nil
    }

    private func attributes(_ item: Int) -> NSCollectionViewLayoutAttributes {
        let attributes = NSCollectionViewLayoutAttributes(forItemWith: IndexPath(item: item, section: 0))
        attributes.frame = frames[item]
        return attributes
    }

    // MARK: Queries

    func frame(of item: Int) -> CGRect? {
        frames.indices.contains(item) ? frames[item] : nil
    }

    /// The first row that ends below `y`; the last row when none does, nil without photos.
    func row(at y: CGFloat) -> Int? {
        guard !rows.isEmpty else { return nil }
        return min(BinarySearch.first(in: rows.count) { rows[$0].maxY > y }, rows.count - 1)
    }

    /// The photo at a point, or nil in a gap.
    func item(at point: CGPoint) -> Int? {
        guard let row = row(at: point.y) else { return nil }
        return rows[row].items.first { frames[$0].contains(point) }
    }

    /// The photo at a point, or the nearest one in the row at that height.
    func item(nearest point: CGPoint) -> Int? {
        guard let row = row(at: point.y) else { return nil }
        // Points between two rows count as in the one below.
        let point = CGPoint(x: point.x, y: min(max(point.y, rows[row].minY), rows[row].maxY - 0.5))
        return rows[row].items.min { distance(point, $0) < distance(point, $1) }
    }

    private func distance(_ point: CGPoint, _ item: Int) -> CGFloat {
        let frame = frames[item]
        return hypot(max(frame.minX - point.x, point.x - frame.maxX, 0), max(frame.minY - point.y, point.y - frame.maxY, 0))
    }

    /// The first photo that is still to be seen when everything above `y` is scrolled away.
    func firstItem(below y: CGFloat) -> Int? {
        row(at: y).flatMap { row in rows[row].items.first { frames[$0].maxY > y } ?? rows[row].items.last }
    }

    /// The photos that a box touches, in the order of the grid.
    func items(touching box: CGRect) -> [Int] {
        items(in: box).filter { frames[$0].intersects(box) }
    }

    /// The photos of the rows that cross `rect`.
    func items(in rect: CGRect) -> Range<Int> {
        let first = BinarySearch.first(in: rows.count) { rows[$0].maxY >= rect.minY }
        let end = BinarySearch.first(in: rows.count) { rows[$0].minY > rect.maxY }
        guard first < end else { return 0..<0 }
        return rows[first].items.lowerBound..<rows[end - 1].items.upperBound
    }

    enum Direction {
        case left, right, up, down
    }

    /// The photo that an arrow key goes to; nil at the edges of the grid.
    func item(_ direction: Direction, of item: Int) -> Int? {
        guard let frame = frame(of: item) else { return nil }
        // Up and down go to the photo behind the middle of the edge, so into, out of and beside a tall favourite too.
        let gap = Theme.gap
        switch direction {
        case .left: return item > 0 ? item - 1 : nil
        case .right: return item + 1 < frames.count ? item + 1 : nil
        case .up: return frame.minY > insets.top ? self.item(nearest: CGPoint(x: frame.midX, y: frame.minY - gap - 1)) : nil
        case .down:
            guard let last = rows.last, frame.maxY < last.maxY else { return nil }
            return self.item(nearest: CGPoint(x: frame.midX, y: frame.maxY + gap + 1))
        }
    }
}
