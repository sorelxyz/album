import CoreGraphics
import RollCore
import RollEngine

/// The lines of the grid of all photos, with their places. Every height is known before anything is drawn, so a point
/// under the mouse gives its photo also when the row is not on screen. Pure, for tests.
struct ImportGridLayout {
    static let rowHeight = 170.0
    static let titleHeight: CGFloat = 46
    /// The order of the photos that are not new.
    static let olderPiles: [DeletedPhoto?] = [nil, .inRecentlyDeleted, .forGood]

    enum Content {
        case day(ImportSelection.Day)
        case row([ReviewItem], widths: [CGFloat])
        /// The photos of the card that are in the library already, or that the user deleted.
        case olderTitle(DeletedPhoto?, Int)
        case olderRow([ReviewItem], widths: [CGFloat])
    }

    struct Line: Identifiable {
        var id: String
        var content: Content
        var y: CGFloat
        var height: CGFloat
    }

    let lines: [Line]
    let height: CGFloat

    /// Day titles only help when there is more than one day.
    init(days: [(day: ImportSelection.Day, items: [ReviewItem])], older: [ReviewItem], width: CGFloat) {
        var lines: [Line] = []
        var y: CGFloat = 0
        func add(_ id: String, _ content: Content, _ height: CGFloat, gap: CGFloat = 0) {
            lines.append(Line(id: id, content: content, y: y, height: height))
            y += height + gap
        }
        func addRows(_ items: [ReviewItem], older: Bool) {
            let layout = JustifiedRows(
                aspects: items.map(Self.aspect), width: Double(width), targetHeight: Self.rowHeight, gap: Double(Theme.gap))
            for row in layout.rows {
                let rowItems = Array(items[row.range])
                let widths = row.frames.map(\.width)
                add(
                    (older ? "o-" : "r-") + (rowItems.first?.id ?? ""),
                    older ? .olderRow(rowItems, widths: widths) : .row(rowItems, widths: widths), CGFloat(row.height),
                    gap: Theme.gap)
            }
        }
        for (day, items) in days {
            if days.count > 1 { add("d-\(day.key.year)-\(day.key.month)-\(day.key.day ?? 0)", .day(day), Self.titleHeight) }
            addRows(items, older: false)
        }
        for deleted in Self.olderPiles {
            let items = older.filter { $0.deleted == deleted }
            guard !items.isEmpty else { continue }
            add("older\(deleted.map { "-\($0.rawValue)" } ?? "")", .olderTitle(deleted, items.count), Self.titleHeight + 14)
            addRows(items, older: true)
        }
        self.lines = lines
        height = y
    }

    /// The new photo at a point; nil between photos, on titles, and on photos that are in the library already.
    func photo(at point: CGPoint) -> String? {
        guard let line = lines.last(where: { $0.y <= point.y }), point.y < line.y + line.height,
              case .row(let items, let widths) = line.content
        else { return nil }
        var x: CGFloat = 0
        for (item, width) in zip(items, widths) {
            if point.x >= x, point.x < x + width { return item.id }
            x += width + Theme.gap
        }
        return nil
    }

    /// The photos on the way of the pointer, also when it moved over some of them between two events.
    func photos(from start: CGPoint, to end: CGPoint) -> [String] {
        let steps = max(1, Int((hypot(end.x - start.x, end.y - start.y) / 12).rounded(.up)))
        var found: [String] = []
        for step in 0...steps {
            let share = CGFloat(step) / CGFloat(steps)
            let point = CGPoint(x: start.x + (end.x - start.x) * share, y: start.y + (end.y - start.y) * share)
            if let id = photo(at: point), found.last != id { found.append(id) }
        }
        return found
    }

    /// The engine gives no pixel size before import: camera photos are 3:2, videos 16:9.
    static func aspect(_ item: ReviewItem) -> Double {
        item.kind == .video ? 16.0 / 9.0 : 1.5
    }
}
