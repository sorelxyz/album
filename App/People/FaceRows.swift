import CoreGraphics
import Foundation

/// The people of a large library in rows: the first row has the largest faces, each next one is lower, down to
/// `lowest`; from there every row is the same and the page grows downwards. All faces of a row have one size, so nobody
/// gets smaller towards the right side. Pure, for tests.
struct FaceRows: Equatable {
    /// More people than this are in rows; up to here they are on the wall (`FaceWall`).
    static let from = 13
    static let lowest: CGFloat = 110
    /// About the widest face, in a wide window too.
    private static let widest: CGFloat = 480

    var size: CGSize
    /// In the order of the people, those with the most photos first.
    var tiles: [CGRect]
    /// How large the tile is for its name: 1 in the first row, 0 at the lowest height.
    var scales: [Double]

    init(count: Int, width: CGFloat, gap: CGFloat = Theme.gap) {
        tiles = []
        scales = []
        size = .zero
        guard count > 0, width > 0 else { return }
        /// The width of each of `columns` faces.
        func side(_ columns: Int) -> CGFloat { (width - gap * CGFloat(columns - 1)) / CGFloat(columns) }
        let most = max(1, Int((width + gap) / (Self.lowest + gap)))
        var columns = min(max(2, Int((width / Self.widest).rounded())), most)
        let first = side(columns), last = side(most)
        var y: CGFloat = 0, height = CGFloat.infinity, above = 0
        while tiles.count < count {
            let left = count - tiles.count
            // The last people fill their row when that keeps the faces no larger than in the row above.
            if above > 0, (above..<columns).contains(left) { columns = left }
            let wide = side(columns)
            let scale = first > last ? Double((wide - last) / (first - last)) : 0
            // Large faces are a little wider than high, the smallest ones are squares.
            height = min(height, max(min(Self.lowest, wide), wide / (1 + 0.25 * scale))).rounded()
            for column in 0..<min(columns, left) {
                let x = (CGFloat(column) * (wide + gap)).rounded()
                let end = column == columns - 1 ? width : (CGFloat(column) * (wide + gap) + wide).rounded()
                tiles.append(CGRect(x: x, y: y, width: end - x, height: height))
                scales.append(min(max(scale, 0), 1))
            }
            y += height + gap
            above = columns
            columns = min(most, max(columns + 1, Int((Double(columns) * 1.4).rounded())))
        }
        size = CGSize(width: width, height: y - gap)
    }
}
