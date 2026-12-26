import Foundation

/// A photo that the mouse drags towards a pile. Pure, for tests.
struct PhotoThrow: Equatable {
    /// Less than this is a click.
    static let slop: CGFloat = 6
    /// Released past this, the photo goes on the pile.
    static let limit: CGFloat = 110

    /// The way of the pointer, y down.
    var offset: CGSize

    var isDrag: Bool { abs(offset.width) > Self.slop }

    /// The photo follows the pointer sideways and only a little up and down.
    var translation: CGSize { CGSize(width: offset.width, height: offset.height * 0.25) }

    /// A small tilt, in degrees.
    var degrees: Double { Double(offset.width) * 0.012 }

    /// The pile that the photo moves to.
    var target: ImportSelection.Pile? {
        isDrag ? (offset.width > 0 ? .keep : .skip) : nil
    }

    /// How near the release is, 0 to 1: the pile grows with it.
    var pull: Double { min(1, Double(abs(offset.width) / Self.limit)) }

    /// The pile that takes the photo when the pointer is released here; nil: it springs back.
    var landing: ImportSelection.Pile? { abs(offset.width) > Self.limit ? target : nil }
}

/// A two-finger swipe as single steps through the photos. Pure, for tests.
struct SwipeSteps {
    /// The way of the fingers for one step.
    static let distance: CGFloat = 60
    /// The pause between two steps of one long swipe.
    static let pause: TimeInterval = 0.42

    private var sum: CGFloat = 0
    private var lastStep: TimeInterval = -.infinity

    /// One scroll event. Returns the step: 1 to the next photo (fingers to the left), -1 back, 0 none.
    mutating func scroll(_ delta: CGSize, began: Bool, at time: TimeInterval) -> Int {
        if began { sum = 0 }
        guard abs(delta.width) > abs(delta.height) else { return 0 }
        guard time - lastStep >= Self.pause else { return 0 }
        sum += delta.width
        guard abs(sum) >= Self.distance else { return 0 }
        let step = sum < 0 ? 1 : -1
        sum = 0
        lastStep = time
        return step
    }
}

/// Where the photo and the two piles are in the one-by-one view, y down. The SwiftUI piles and the flight of a photo
/// use the same numbers.
struct PilesLayout: Equatable {
    static let side: CGFloat = 26
    static let bottom: CGFloat = 24
    /// Between the photo and the piles.
    static let gap: CGFloat = 22

    /// The space without the edit and details panel.
    var size: CGSize

    /// Smaller piles when the panel takes the room in a small window.
    var isCompact: Bool { size.width < 620 }

    var stack: CGSize { isCompact ? CGSize(width: 96, height: 66) : CGSize(width: 150, height: 104) }

    var photo: CGRect {
        CGRect(
            x: Self.side, y: 0, width: max(0, size.width - Self.side * 2),
            height: max(0, size.height - Self.bottom - stack.height - Self.gap))
    }

    func stackFrame(_ pile: ImportSelection.Pile) -> CGRect {
        CGRect(
            x: pile == .skip ? Self.side : size.width - Self.side - stack.width,
            y: size.height - Self.bottom - stack.height, width: stack.width, height: stack.height)
    }
}
