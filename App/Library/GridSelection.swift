/// The chosen photos of a grid, by asset id, so that they stay chosen when the photos around them change.
struct GridSelection: Equatable {
    private(set) var ids: Set<Int64> = []
    /// Where a ⇧-click or a ⇧-arrow starts from.
    private var anchor: Int64?
    /// The end that moves with the arrows.
    private(set) var focus: Int64?
    /// What was chosen before the range from `anchor`.
    private var base: Set<Int64> = []

    var isEmpty: Bool { ids.isEmpty }
    var count: Int { ids.count }

    func contains(_ id: Int64) -> Bool { ids.contains(id) }

    /// A click on the check, a ⌘-click, or a plain click while photos are chosen.
    mutating func toggle(_ id: Int64) {
        if ids.remove(id) == nil { ids.insert(id) }
        (anchor, focus, base) = (id, id, ids)
    }

    /// Only this photo (the arrow keys).
    mutating func choose(_ id: Int64) {
        ids = [id]
        (anchor, focus, base) = (id, id, [])
    }

    /// Everything between the last clicked photo and this one, in the order of the grid. A second range from the same
    /// photo takes the place of the first.
    mutating func extend(to id: Int64, order: [Int64]) {
        guard let end = order.firstIndex(of: id) else { return }
        let start = anchor.flatMap { order.firstIndex(of: $0) } ?? end
        if anchor == nil { (anchor, base) = (id, ids) }
        ids = base.union(order[min(start, end)...max(start, end)])
        focus = id
    }

    /// The photos that a selection box touches, in the order of the grid, and what was chosen before it.
    mutating func box(_ touched: [Int64], adding before: Set<Int64>) {
        ids = before.union(touched)
        (anchor, focus, base) = (touched.first, touched.last, before)
    }

    mutating func chooseAll(_ order: [Int64]) {
        ids = Set(order)
        (anchor, focus, base) = (nil, nil, [])
    }

    mutating func clear() { self = GridSelection() }

    /// Photos that are no longer shown are no longer chosen.
    mutating func keep(_ shown: Set<Int64>) {
        ids.formIntersection(shown)
        base.formIntersection(shown)
        if let anchor, !shown.contains(anchor) { self.anchor = nil }
        if let focus, !shown.contains(focus) { self.focus = nil }
    }
}
