import CoreGraphics
import QuartzCore

/// Where everything is on the black AI screen, and the box under the photo while Edit is open. Points, y down.
///
/// From the top: the bar, the photo, the row of pictures, the box. The box has one place, whatever the shape of the
/// photo. The photo uses the place of the row until there is something for it, and never goes under the bar, the row or
/// the box. Under the photo of the page the box is smaller, and the button to see the original is beside it.
struct AIScreenLayout: Equatable {
    static let boxHeight: CGFloat = 50
    static let boxWidth: CGFloat = 640
    static let pageBoxHeight: CGFloat = 44
    static let pageBoxWidth: CGFloat = 420
    /// Between the box of the page and the round button at its right, which is as high.
    static let holdGap: CGFloat = 8
    /// Under the box, on both screens.
    static let boxBottom: CGFloat = 18
    /// The least room at the sides of the box.
    static let boxSide: CGFloat = 14
    /// Between the photo and what is under it.
    static let gap: CGFloat = 14
    static let icon: CGFloat = 32
    static let iconSide: CGFloat = 14

    /// What the photo page keeps free under the photo for the box.
    static let roomForPageBox = boxBottom + pageBoxHeight + gap
    static let roomForBox = boxBottom + boxHeight + gap
    static let roomForRow = roomForBox + FamilyRow.height

    var window: CGSize

    // MARK: The black screen

    var box: CGRect {
        let width = min(Self.boxWidth, max(0, window.width - 2 * Self.boxSide))
        return CGRect(
            x: (window.width - width) / 2, y: window.height - Self.boxBottom - Self.boxHeight, width: width, height: Self.boxHeight)
    }

    /// The full width: the pictures are centred in it.
    var row: CGRect {
        CGRect(
            x: Self.boxSide, y: box.minY - FamilyRow.height, width: max(0, window.width - 2 * Self.boxSide),
            height: FamilyRow.height)
    }

    /// What went wrong: one line directly above the box, at the height of the word "Original".
    var message: CGRect {
        CGRect(x: box.minX, y: box.minY - FamilyRow.wordHeight, width: box.width, height: FamilyRow.wordHeight)
    }

    /// The place of the last icon of the photo page.
    var close: CGRect { Self.lastIcon(barWidth: window.width) }

    /// "Getting the original", at the left of the close icon.
    func mark(beside close: CGRect) -> CGRect { CGRect(x: close.minX - 28, y: close.midY - 10, width: 20, height: 20) }

    /// The photo lies in this, centred.
    func photoArea(hasRow: Bool) -> CGRect {
        let top = Theme.topBarHeight + PhotoScreen.margins.top
        let bottom = window.height - (hasRow ? Self.roomForRow : Self.roomForBox)
        return CGRect(x: 0, y: top, width: window.width, height: max(0, bottom - top))
    }

    // MARK: The page

    /// At the bottom centre of what the panel leaves free, with room for the button at its right.
    static func box(in area: CGSize) -> CGRect {
        let width = min(pageBoxWidth, max(0, area.width - 2 * (boxSide + holdGap + pageBoxHeight)))
        return CGRect(
            x: (area.width - width) / 2, y: area.height - boxBottom - pageBoxHeight, width: width, height: pageBoxHeight)
    }

    /// The round button for the original, beside the box of the page.
    static func hold(beside box: CGRect) -> CGRect {
        CGRect(x: box.maxX + holdGap, y: box.minY, width: box.height, height: box.height)
    }

    // MARK: Both screens

    static func lastIcon(barWidth: CGFloat) -> CGRect {
        CGRect(x: barWidth - iconSide - icon, y: (Theme.topBarHeight - icon) / 2, width: icon, height: icon)
    }

    /// A picture of `size`, as large as it can be in `area`, in its middle.
    static func fit(_ size: CGSize, in area: CGRect) -> CGRect {
        guard size.width > 0, size.height > 0, area.width > 0, area.height > 0 else {
            return CGRect(x: area.midX, y: area.midY, width: 0, height: 0)
        }
        let scale = min(area.width / size.width, area.height / size.height)
        let width = size.width * scale, height = size.height * scale
        return CGRect(x: area.midX - width / 2, y: area.midY - height / 2, width: width, height: height)
    }
}

/// The one movement between the photo page and the black screen: every part goes from its place on one screen to its
/// place on the other, all at the same time and on the same curve.
enum AIMotion {
    static let duration: CFTimeInterval = 0.35
    /// With Reduce Motion nothing moves: the black screen fades in over the page.
    static let fadeDuration: CFTimeInterval = 0.2

    struct Curve: Equatable {
        var x1: Float, y1: Float, x2: Float, y2: Float

        var timing: CAMediaTimingFunction { CAMediaTimingFunction(controlPoints: x1, y1, x2, y2) }
        /// The same way back.
        var reversed: Curve { Curve(x1: 1 - x2, y1: 1 - y2, x2: 1 - x1, y2: 1 - y1) }

        /// The part of the way at `time` (0…1). Core Animation does the same between two frames; the development switch
        /// and the tests stop the movement with it.
        func part(at time: Double) -> Double {
            guard time > 0 else { return 0 }
            guard time < 1 else { return 1 }
            func bezier(_ t: Double, _ a: Float, _ b: Float) -> Double {
                3 * (1 - t) * (1 - t) * t * Double(a) + 3 * (1 - t) * t * t * Double(b) + t * t * t
            }
            var low = 0.0, high = 1.0
            for _ in 0..<40 {
                let middle = (low + high) / 2
                if bezier(middle, x1, x2) < time { low = middle } else { high = middle }
            }
            return bezier(low, y1, y2)
        }
    }

    /// Ease in and out.
    static let curve = Curve(x1: 0.42, y1: 0, x2: 0.58, y2: 1)
    /// The colours of the box. In light mode the box turns from a little darker than the window to a little lighter, and
    /// its words from dark to light. On the curve of the movement both would have the colour of what is behind them for a
    /// tenth of a second, in the middle, and the box would blink. So the box is dark first, and the window follows.
    static let tint = Curve(x1: 0.2, y1: 0.6, x2: 0.1, y2: 1)
    /// What only the black screen has: the row, its line and the close icon. They come when the photo has left their place
    /// and the icons of the page are gone, and they go first.
    static let late = 0.6...1.0

    /// Everything that moves, at one moment.
    struct Frame: Equatable {
        /// The part of the window that shows the photo; the photo is cut at its sides when it is zoomed.
        var stage: CGRect
        /// In the window.
        var photo: CGRect
        var box: CGRect
        /// 0 when the box is not on the page (the panel Edit is closed there).
        var boxOpacity: CGFloat = 1
        /// The button for the original beside the box of the page: 1 when it is there.
        var hold: CGFloat = 0
        var close: CGRect
        /// How far the panel is to the right of its place.
        var panelOffset: CGFloat
        /// 0 is the page, 1 is black.
        var black: CGFloat
        /// The same for the colours of the box (`AIMotion.tint`).
        var tint: CGFloat
        /// The same for the row and the close icon (`AIMotion.late`).
        var late: CGFloat

        /// The way to `other`, at a time from 0 to 1.
        func toward(_ other: Frame, at time: Double) -> Frame {
            let part = AIMotion.curve.part(at: time), tintPart = AIMotion.tint.part(at: time)
            let late = AIMotion.late
            let latePart = AIMotion.curve.part(at: (time - late.lowerBound) / (late.upperBound - late.lowerBound))
            func mix(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * part }
            func mix(_ a: CGRect, _ b: CGRect) -> CGRect {
                CGRect(
                    x: mix(a.minX, b.minX), y: mix(a.minY, b.minY), width: mix(a.width, b.width), height: mix(a.height, b.height))
            }
            return Frame(
                stage: mix(stage, other.stage), photo: mix(photo, other.photo), box: mix(box, other.box),
                boxOpacity: mix(boxOpacity, other.boxOpacity), hold: hold + (other.hold - hold) * tintPart,
                close: mix(close, other.close),
                panelOffset: mix(panelOffset, other.panelOffset), black: mix(black, other.black),
                tint: tint + (other.tint - tint) * tintPart, late: self.late + (other.late - self.late) * latePart)
        }
    }
}
