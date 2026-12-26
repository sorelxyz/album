import CoreGraphics
import RollCore

/// The lines that the user draws along edges that should be straight: two set the sliders of the Crop part, four are the
/// most. They stay on the photo, so they turn with it when the sliders move. Points are in pixels of the crop frame.
struct DrawnLines: Equatable {
    static let most = 4
    /// A shorter line is a click, or a slip of the hand (part of the long edge of the frame).
    static let shortest = 0.05

    private(set) var lines: [StraightLine] = []
    /// The end that follows the pointer while the button is down.
    private(set) var held: Held?

    struct Held: Equatable {
        var index: Int
        var isStart: Bool
    }

    /// Takes the end of a line within `reach`, or starts a new line. False when four are there.
    mutating func press(at point: CGPoint, reach: Double, geometry: CropGeometry) -> Bool {
        held = nil
        var nearest = reach
        for (index, line) in lines.enumerated() {
            for isStart in [true, false] {
                let end = geometry.framePoint(ofPhoto: isStart ? line.start : line.end)
                let distance = hypot(end.x - point.x, end.y - point.y)
                if distance <= nearest { (nearest, held) = (distance, Held(index: index, isStart: isStart)) }
            }
        }
        if held != nil { return true }
        guard lines.count < Self.most else { return false }
        lines.append(StraightLine(point, point, in: geometry))
        held = Held(index: lines.count - 1, isStart: false)
        return true
    }

    mutating func drag(to point: CGPoint, geometry: CropGeometry) {
        guard let held else { return }
        let line = lines[held.index]
        let other = geometry.framePoint(ofPhoto: held.isStart ? line.end : line.start)
        lines[held.index] = held.isStart
            ? StraightLine(point, other, in: geometry) : StraightLine(other, point, in: geometry)
    }

    /// The button went up. A line that is only a dot goes.
    mutating func release(geometry: CropGeometry) {
        guard let held else { return }
        let line = lines[held.index]
        let from = geometry.framePoint(ofPhoto: line.start), to = geometry.framePoint(ofPhoto: line.end)
        if hypot(to.x - from.x, to.y - from.y) < Self.shortest * max(geometry.frame.width, geometry.frame.height) {
            lines.remove(at: held.index)
        }
        self.held = nil
    }

    mutating func removeLast() {
        held = nil
        _ = lines.popLast()
    }
}
