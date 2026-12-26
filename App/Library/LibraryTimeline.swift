import Foundation

/// The time line at the right edge: where each month starts in the grid, and which labels fit. Pure, for tests.
struct LibraryTimeline: Equatable, Sendable {
    /// The room that it takes from the grid.
    static let width: CGFloat = 84
    static let topInset: CGFloat = 12
    static let bottomInset: CGFloat = 18
    /// The height of a label. Labels closer than this do not both show.
    static let labelHeight = 22.0

    struct Entry: Equatable, Sendable {
        var month: Month
        /// Where the month starts: 0 is the first photo, 1 the end of the last.
        var position: Double
        /// The newest month of its year: its label is the year.
        var startsYear: Bool
    }

    struct Label: Equatable, Identifiable, Sendable {
        /// The index of the entry.
        var id: Int
        var text: String
        /// The middle of the label.
        var y: Double
        var isCurrent = false
        var isPointed = false
    }

    private(set) var entries: [Entry] = []

    init() {}

    /// - Parameter positions: the start of each month, in the order of `months` (newest first).
    init(months: [Month], positions: [Double]) {
        var year: Int?
        entries = zip(months, positions).map { month, position in
            defer { year = month.year }
            return Entry(month: month, position: min(max(position, 0), 1), startsYear: month.year != year)
        }
    }

    /// One month needs no time line, and a page that is not much longer than the window needs none.
    static func isUseful(months: Int, contentHeight: Double, viewHeight: Double) -> Bool {
        months > 1 && contentHeight > viewHeight * 1.5
    }

    // MARK: Places

    private static func track(_ height: Double) -> (top: Double, length: Double) {
        let top = topInset + labelHeight / 2
        return (top, max(1, height - bottomInset - labelHeight / 2 - top))
    }

    func y(of entry: Int, height: Double) -> Double {
        let track = Self.track(height)
        return track.top + entries[entry].position * track.length
    }

    /// The part of the grid at a height of the time line, 0 to 1.
    static func position(at y: Double, height: Double) -> Double {
        let track = track(height)
        return min(max((y - track.top) / track.length, 0), 1)
    }

    /// The month at a height: the one whose label is there, else the one whose photos are there.
    func entry(at y: Double, height: Double, labels: [Label]) -> Int? {
        if let label = labels.min(by: { abs($0.y - y) < abs($1.y - y) }), abs(label.y - y) <= Self.labelHeight / 2 {
            return label.id
        }
        return month(at: y, height: height)
    }

    private func month(at y: Double, height: Double) -> Int? {
        guard !entries.isEmpty else { return nil }
        let position = Self.position(at: y, height: height)
        return max(0, BinarySearch.first(in: entries.count) { entries[$0].position > position } - 1)
    }

    // MARK: Labels

    /// The labels to draw, from the top. Without a pointer: the years and the current month. With one: also the month
    /// at the pointer and every other month that has room.
    func labels(height: Double, current: Int, pointer: Double?) -> [Label] {
        let currentYear = entries.indices.contains(current) ? entries[current].month.year : nil
        var shown: [Label] = []

        func fits(_ y: Double) -> Bool { !shown.contains { abs($0.y - y) < Self.labelHeight } }
        func add(_ index: Int) {
            let entry = entries[index]
            let y = y(of: index, height: height)
            guard fits(y) else { return }
            shown.append(Label(
                id: index, text: entry.startsYear ? "\(entry.month.year)" : String(entry.month.name.prefix(3)), y: y,
                isCurrent: index == current))
        }

        if let pointer, let pointed = month(at: pointer, height: height) {
            let entry = entries[pointed]
            shown.append(Label(
                id: pointed, text: "\(entry.month.name.prefix(3)) \(entry.month.year)", y: y(of: pointed, height: height),
                isCurrent: pointed == current, isPointed: true))
        }
        for index in entries.indices where entries[index].startsYear { add(index) }
        if entries.indices.contains(current), !shown.contains(where: { $0.id == current }) { add(current) }
        // No room for the current month: its year stands for it.
        if !shown.contains(where: \.isCurrent),
           let year = shown.firstIndex(where: { entries[$0.id].startsYear && entries[$0.id].month.year == currentYear }) {
            shown[year].isCurrent = true
        }
        if pointer != nil {
            for index in entries.indices where !entries[index].startsYear && index != current { add(index) }
        }
        return shown.sorted { $0.y < $1.y }
    }
}
