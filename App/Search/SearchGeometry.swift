import SwiftUI

/// Where the pill of the top bar and the search panel are. Pure, for tests.
enum SearchGeometry {
    static let pillWidth: CGFloat = 320
    static let pillHeight: CGFloat = 36
    static let panelRadius: CGFloat = 20
    /// The first row of the panel: the pill, grown.
    static let fieldHeight: CGFloat = 58

    /// The panel: its top edge is the top edge of the pill, and it is centred on the window.
    static func panel(in window: CGSize) -> CGRect {
        let width = min(920, window.width * 0.93).rounded()
        let height = min(600, window.height * 0.86).rounded()
        return CGRect(
            x: ((window.width - width) / 2).rounded(), y: (Theme.topBarHeight - pillHeight) / 2, width: width, height: height)
    }

    static func listWidth(panel width: CGFloat) -> CGFloat {
        min(300, (width * 0.45).rounded())
    }

    /// The panel lies over the traffic lights, which are always in front of it.
    static func coversTrafficLights(window: CGSize) -> Bool {
        panel(in: window).minX < Theme.sidebarClosed
    }

    /// The pill in a top bar with page actions at the right: in the middle, narrower when the actions need the room. When
    /// that leaves too little, it is in the middle of the room before the actions.
    static func pill(bar: CGFloat, actions: CGFloat) -> (x: CGFloat, width: CGFloat) {
        let taken = actions > 0 ? actions + 12 : 0
        let centred = min(pillWidth, bar - 2 * taken)
        if centred >= 200 { return ((bar - centred) / 2, centred) }
        let width = max(120, min(pillWidth, bar - taken))
        return (max(0, (bar - taken - width) / 2), width)
    }
}

/// A moment between the pill (0) and the open panel (1). The width and the height have a number each: the pill gets wide
/// first and then tall, and it goes back the other way round.
struct SearchMotion: Equatable {
    var width: CGFloat
    var height: CGFloat

    static let panel = SearchMotion(width: 1, height: 1)

    /// The height starts this much later (seconds). Only from rest: a motion that turns around goes back at once.
    static let tallAfter = 0.1
    /// On the way back it is the width that waits.
    static let narrowAfter = 0.06
    /// A picked name leaves its row this much before the edge of the panel, so the edge does not overtake it.
    static let nameFirst = 0.05

    func across(_ pill: CGFloat, _ panel: CGFloat) -> CGFloat { pill + (panel - pill) * width }
    func down(_ pill: CGFloat, _ panel: CGFloat) -> CGFloat { pill + (panel - pill) * height }

    /// The one shape: the pill, the panel, and everything between them.
    func box(_ pill: CGRect, _ panel: CGRect) -> CGRect {
        CGRect(
            x: across(pill.minX, panel.minX), y: down(pill.minY, panel.minY),
            width: across(pill.width, panel.width), height: down(pill.height, panel.height))
    }

    /// The bar is black almost at once, and its words are gone before the field is there.
    var ink: CGFloat { Self.part(of: width, from: 0, to: 0.3) }
    var leaving: CGFloat { 1 - ink }
    var appearing: CGFloat { Self.part(of: width, from: 0.3, to: 0.7) }
    /// The rows and the photos go with the black ground, and before the last points of the height: what is left is the pill,
    /// without a strip of a photo at its lower edge.
    var content: CGFloat { min(ink, Self.part(of: height, from: 0.06, to: 0.2)) }
    var veil: CGFloat { Self.part(of: width, from: 0, to: 1) }

    /// A spring goes a little over its end; an opacity does not.
    private static func part(of value: CGFloat, from start: CGFloat, to end: CGFloat) -> CGFloat {
        min(1, max(0, (value - start) / (end - start)))
    }
}

/// The photos of the highlighted row: a large one, and up to six small ones below it. Edge to edge.
enum Mosaic {
    static let maximum = 7

    /// How many of the found photos are shown, so that the rows are always full.
    static func shown(of count: Int) -> Int {
        count >= maximum ? maximum : min(count, 4)
    }

    /// Where a picture is in its frame. It fills the frame; of a tall one the upper part shows, where the faces are.
    static func fill(_ picture: CGSize, in frame: CGSize) -> CGRect {
        guard picture.width > 0, picture.height > 0 else { return CGRect(origin: .zero, size: frame) }
        let scale = max(frame.width / picture.width, frame.height / picture.height)
        let size = CGSize(width: picture.width * scale, height: picture.height * scale)
        return CGRect(origin: CGPoint(x: (frame.width - size.width) / 2, y: (frame.height - size.height) / 4), size: size)
    }

    static func frames(count: Int, in size: CGSize, gap: CGFloat = Theme.gap) -> [CGRect] {
        // The photos of each row, and its height in units.
        let rows: [(photos: Int, units: Int)] = switch count {
        case ..<1: []
        case 1: [(1, 1)]
        case 2: [(1, 1), (1, 1)]
        case 3: [(1, 2), (2, 1)]
        case 4: [(1, 2), (3, 1)]
        default: [(1, 2), (3, 1), (3, 1)]
        }
        let units = rows.reduce(0) { $0 + $1.units }
        guard units > 0, size.width > 0, size.height > 0 else { return [] }
        let unit = (size.height + gap) / CGFloat(units)
        var frames: [CGRect] = []
        var top: CGFloat = 0
        for row in rows {
            let bottom = top + unit * CGFloat(row.units)
            let column = (size.width + gap) / CGFloat(row.photos)
            for index in 0..<row.photos {
                let left = (column * CGFloat(index)).rounded(), right = (column * CGFloat(index + 1)).rounded()
                frames.append(CGRect(
                    x: left, y: top.rounded(), width: right - left - gap, height: bottom.rounded() - top.rounded() - gap))
            }
            top = bottom
        }
        return frames
    }
}
