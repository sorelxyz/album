import RollCore

/// The edits of the open photo before each step, for ⌘Z and ⇧⌘Z. One drag of a slider, one stroke, one time in crop mode
/// and one click are one step each.
struct EditHistory {
    static let most = 200

    private var past: [EditRecipe] = []
    private var future: [EditRecipe] = []
    /// The edit at the start of a step that is not over: a drag, crop mode, or lines that the user draws.
    private var start: EditRecipe?

    /// The edit before the last step.
    var last: EditRecipe? { past.last }

    /// The edit changed. `goesOn`: more changes can belong to the same step, until `end`. True when a step is complete.
    mutating func changed(from before: EditRecipe, goesOn: Bool) -> Bool {
        guard goesOn else {
            add(before)
            return true
        }
        if start == nil { start = before }
        return false
    }

    /// The drag or the mode is over. Without a change it is no step.
    mutating func end(at now: EditRecipe) -> Bool {
        defer { start = nil }
        guard let start, start != now else { return false }
        add(start)
        return true
    }

    private mutating func add(_ before: EditRecipe) {
        past.append(before)
        if past.count > Self.most { past.removeFirst() }
        future = []
    }

    /// The last step did not work.
    mutating func forgetLast() { _ = past.popLast() }

    func canUndo(from now: EditRecipe) -> Bool { !past.isEmpty || start.map { $0 != now } == true }
    func canRedo(from now: EditRecipe) -> Bool { !future.isEmpty && start.map { $0 != now } != true }

    mutating func undo(from now: EditRecipe) -> EditRecipe? {
        guard let before = past.popLast() else { return nil }
        future.append(now)
        return before
    }

    mutating func redo(from now: EditRecipe) -> EditRecipe? {
        guard let after = future.popLast() else { return nil }
        past.append(now)
        return after
    }
}
