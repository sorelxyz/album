import AppKit

/// A two-finger swipe to the previous or the next photo: one step for each swipe, however long it is.
struct SwipeStep {
    /// How far the fingers move before it counts.
    static let distance: CGFloat = 50

    private enum State { case idle, undecided, sideways, ignored }
    private var state = State.idle
    private var moved = CGSize.zero
    private var hasStepped = false

    /// True while a sideways swipe goes on: its events belong to it.
    var isSideways: Bool { state == .sideways }

    /// The step to take now: 1 for the next photo, −1 for the previous one.
    mutating func add(_ delta: CGSize, phase: NSEvent.Phase) -> Int? {
        if phase.contains(.began) {
            self = SwipeStep()
            state = .undecided
        }
        // A mouse wheel has no phase, and the roll after the fingers left has none either.
        guard state != .idle, !phase.isEmpty else { return nil }
        if phase.contains(.ended) || phase.contains(.cancelled) {
            state = .idle
            return nil
        }
        moved.width += delta.width
        moved.height += delta.height
        if state == .undecided, hypot(moved.width, moved.height) > 8 {
            state = abs(moved.width) > abs(moved.height) * 1.5 ? .sideways : .ignored
        }
        guard state == .sideways, !hasStepped, abs(moved.width) >= Self.distance else { return nil }
        hasStepped = true
        return moved.width < 0 ? 1 : -1
    }
}
