import Foundation
import Observation
import RollCore
import RollEngine

/// The decisions of an import review: which new files stay on the card, which are selected in the
/// grid, which albums they go to, and the current file of the one-by-one view.
///
/// Every new file is imported unless it is in the Skip pile. The Keep pile only shows which files the
/// user looked at and kept; a file in no pile is imported too.
///
/// Files that are already in the library are not reviewed (`alreadyInLibrary`): the engine
/// skips them. The review order is by day, newest day first, and by capture time inside a day.
@MainActor
@Observable
final class ImportSelection {
    /// One day of the review: its key and its items in review order.
    struct Day: Equatable, Identifiable {
        var key: SectionKey
        var itemIDs: [String]
        var id: SectionKey { key }
    }

    /// The two piles of the one-by-one view.
    enum Pile: CaseIterable {
        case skip, keep
    }

    /// The files that "Go again" goes through.
    enum Again: Hashable {
        case all
        /// Everything that is imported: the Keep pile and the files in no pile.
        case coming
        case pile(Pile)
        /// The files in no pile.
        case open
    }

    /// One decision, so that ⌘Z can take it back: the file and the pile it was in before.
    private struct Step {
        var id: String
        var before: Pile?
    }

    /// The new files, in review order.
    let items: [ReviewItem]
    /// Files on the card that are already in the library.
    let alreadyInLibrary: [ReviewItem]
    let days: [Day]
    let timeZone: TimeZone

    /// The Skip pile: these files stay on the card. The last one is on top.
    private(set) var skipped: [String] = []
    /// The Keep pile, the last one on top. Files in no pile are imported too (see `keep`).
    private(set) var kept: [String] = []
    /// `kept`, for quick lookups on a card with thousands of files.
    private var keptIDs: Set<String> = []
    /// The ids of the files to import: every new file that is not skipped.
    private(set) var keep: Set<String>
    /// The ids of the files selected in the grid (for the words below it).
    private(set) var selected: Set<String> = []
    /// Collection names by item id, in the order they were added.
    private(set) var collections: [String: [String]] = [:]
    /// The files that the one-by-one view goes through, as indexes in `items`: all, or the ones of `again`.
    private var round: [Int]
    /// Nil the first time through the card.
    private(set) var again: Again?
    /// The place in the round of the file on screen, from 0.
    private(set) var place = 0
    /// After the last file of the round. The view says what happens now; it never starts again by itself.
    private(set) var isAtEnd = false
    private var history: [Step] = []

    @ObservationIgnored private var anchor: String?
    /// True while an import starts: it has read the decisions, so a later one would be lost without a word.
    @ObservationIgnored var isLocked = false
    @ObservationIgnored private let indexByID: [String: Int]

    init(items: [ReviewItem], timeZone: TimeZone = .current) {
        self.timeZone = timeZone
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let fresh = items.filter { !$0.alreadyBackedUp }
        alreadyInLibrary = items.filter(\.alreadyBackedUp)

        // Group by calendar day. Files without a date go last, under a day with no date.
        var grouped: [SectionKey: [ReviewItem]] = [:]
        for item in fresh {
            grouped[Self.dayKey(item.captureDate, calendar: calendar), default: []].append(item)
        }
        let undated = SectionKey(year: 0, month: 0, day: 0)
        let keys = grouped.keys.sorted { lhs, rhs in
            if lhs == undated { return false }
            if rhs == undated { return true }
            return (lhs.year, lhs.month, lhs.day ?? 0) > (rhs.year, rhs.month, rhs.day ?? 0)
        }
        var ordered: [ReviewItem] = []
        var days: [Day] = []
        for key in keys {
            let dayItems = (grouped[key] ?? []).sorted { lhs, rhs in
                switch (lhs.captureDate, rhs.captureDate) {
                case let (l?, r?) where l != r: return l < r
                default: return lhs.fileName.localizedStandardCompare(rhs.fileName) == .orderedAscending
                }
            }
            ordered.append(contentsOf: dayItems)
            days.append(Day(key: key, itemIDs: dayItems.map(\.id)))
        }
        self.items = ordered
        self.days = days
        round = Array(ordered.indices)
        keep = Set(ordered.map(\.id))
        indexByID = Dictionary(uniqueKeysWithValues: ordered.enumerated().map { ($1.id, $0) })
    }

    /// Takes over the decisions, the albums and the place of an earlier review of the same card, for the files that
    /// are still in it.
    func resume(_ earlier: ImportSelection) {
        guard earlier !== self else { return }
        put(earlier.skipped, .skip)
        put(earlier.kept, .keep)
        collections = earlier.collections.filter { indexByID[$0.key] != nil }
        history = earlier.history.filter { indexByID[$0.id] != nil }
        let files = earlier.round.compactMap { indexByID[earlier.items[$0].id] }
        if let which = earlier.again, which != .all, !files.isEmpty { (round, again) = (files, which) }
        if earlier.round.indices.contains(earlier.place) { look(at: earlier.items[earlier.round[earlier.place]].id) }
        if earlier.isAtEnd, items.allSatisfy({ earlier.indexByID[$0.id] != nil }) { finish() }
    }

    private static func dayKey(_ date: Date?, calendar: Calendar) -> SectionKey {
        guard let date else { return SectionKey(year: 0, month: 0, day: 0) }
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return SectionKey(year: parts.year ?? 0, month: parts.month ?? 0, day: parts.day ?? 0)
    }

    // MARK: Counts

    var keptCount: Int { keep.count }

    /// The files in no pile. They are imported too.
    var openCount: Int { items.count - skipped.count - kept.count }

    var keptBytes: Int64 {
        items.reduce(0) { $0 + (keep.contains($1.id) ? $1.byteSize : 0) }
    }

    func item(id: String) -> ReviewItem? {
        indexByID[id].map { items[$0] }
    }

    func items(of day: Day) -> [ReviewItem] {
        day.itemIDs.compactMap(item(id:))
    }

    /// Every collection name used in this review, sorted.
    var collectionNames: [String] {
        Array(Set(collections.values.joined())).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    // MARK: Piles

    /// The pile of a file; nil while nobody decided.
    func pile(of id: String) -> Pile? {
        guard indexByID[id] != nil else { return nil }
        if !keep.contains(id) { return .skip }
        return keptIDs.contains(id) ? .keep : nil
    }

    func ids(in pile: Pile) -> [String] {
        pile == .skip ? skipped : kept
    }

    /// Puts files on top of a pile, or in no pile.
    private func put(_ ids: some Sequence<String>, _ pile: Pile?) {
        guard !isLocked else { return }
        let known = ids.filter { indexByID[$0] != nil }
        let moved = Set(known)
        skipped.removeAll(where: moved.contains)
        kept.removeAll(where: moved.contains)
        switch pile {
        case .skip: skipped += known
        case .keep: kept += known
        case nil: break
        }
        if pile == .keep { keptIDs.formUnion(moved) } else { keptIDs.subtract(moved) }
        if pile == .skip { keep.subtract(moved) } else { keep.formUnion(moved) }
    }

    /// A click on a photo in the grid: leaves it on the card, or brings it back.
    func toggleKeep(_ id: String) {
        put([id], keep.contains(id) ? .skip : nil)
    }

    /// Leaves files on the card, or brings them back. Files that are there already do not move.
    func setKeep(_ ids: some Sequence<String>, _ value: Bool) {
        put(ids.filter { keep.contains($0) != value }, value ? nil : .skip)
    }

    /// The words "Skip" and "Keep" of the selection.
    func setKeepForSelection(_ value: Bool) {
        setKeep(items.map(\.id).filter(selected.contains), value)
    }

    // MARK: Selection

    /// A click on a tile: adds it to the selection or removes it.
    func toggleSelection(_ id: String) {
        guard indexByID[id] != nil else { return }
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
        anchor = id
    }

    /// A Shift-click: selects every file from the last clicked file to `id`, in review order.
    func extendSelection(to id: String) {
        guard let end = indexByID[id] else { return }
        guard let anchor, let start = indexByID[anchor] else { return toggleSelection(id) }
        let range = min(start, end)...max(start, end)
        selected.formUnion(items[range].map(\.id))
    }

    /// "Select day": the selection becomes the files of that day.
    func select(day key: SectionKey) {
        guard let day = days.first(where: { $0.key == key }) else { return }
        selected = Set(day.itemIDs)
        anchor = day.itemIDs.last
    }

    /// ⌘A.
    func selectAll() {
        selected = Set(items.map(\.id))
        anchor = items.last?.id
    }

    func clearSelection() {
        selected = []
        anchor = nil
    }

    // MARK: Collections

    /// Adds the selected files to a collection. Blank names do nothing.
    func applyCollection(_ name: String) {
        for id in items.map(\.id) where selected.contains(id) {
            addCollection(name, to: id)
        }
    }

    /// Adds one file to a collection (the details panel of the one-by-one view).
    func addCollection(_ name: String, to id: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isLocked, !trimmed.isEmpty, indexByID[id] != nil, !(collections[id] ?? []).contains(trimmed) else { return }
        collections[id, default: []].append(trimmed)
    }

    /// The number of files of this review in a collection.
    func count(inCollection name: String) -> Int {
        collections.values.reduce(0) { $0 + ($1.contains(name) ? 1 : 0) }
    }

    // MARK: One by one

    /// The file on screen; nil after the last one.
    var current: ReviewItem? {
        isAtEnd ? nil : item(inRound: place)
    }

    /// How many files the one-by-one view goes through now.
    var roundCount: Int { round.count }

    /// The file before or after the one on screen.
    func neighbour(_ delta: Int) -> ReviewItem? {
        item(inRound: place + delta)
    }

    private func item(inRound place: Int) -> ReviewItem? {
        round.indices.contains(place) ? items[round[place]] : nil
    }

    private func finish() {
        guard !round.isEmpty else { return }
        place = round.count - 1
        isAtEnd = true
    }

    /// ← and →: looks at another file and decides nothing. → on the last file goes to the end, and ← comes back to it.
    func move(by delta: Int) {
        guard !round.isEmpty else { return }
        if isAtEnd {
            if delta < 0 { isAtEnd = false }
        } else if delta > 0, place == round.count - 1 {
            finish()
        } else {
            place = min(max(place + delta, 0), round.count - 1)
        }
    }

    /// Opens a file, with all the others around it.
    func show(_ id: String) {
        guard let index = indexByID[id] else { return }
        round = Array(items.indices)
        again = nil
        place = index
        isAtEnd = false
    }

    /// Shows a file and stays in the round when the file is in it.
    private func look(at id: String) {
        guard let index = indexByID[id], let found = round.firstIndex(of: index) else { return show(id) }
        place = found
        isAtEnd = false
    }

    /// S and K: puts the current file on a pile and goes on.
    ///
    /// The first time through, it goes on to the next file without a pile. In a round of "Go again", and when no such
    /// file comes after this one, a new decision goes on by one. After the last file is the end, also when files before
    /// it have no pile.
    func decide(_ pile: Pile) {
        guard !isLocked, let current else { return }
        let before = self.pile(of: current.id)
        if before != pile {
            history.append(Step(id: current.id, before: before))
            put([current.id], pile)
        }
        let after = round.indices.suffix(from: place + 1)
        if again == nil, let next = after.first(where: { self.pile(of: items[round[$0]].id) == nil }) {
            place = next
        } else if again != nil || before != nil, !after.isEmpty {
            place += 1
        } else {
            finish()
        }
    }

    var canUndo: Bool { !history.isEmpty }

    /// ⌘Z: takes the last decision back and shows that file.
    func undo() {
        guard !isLocked, let step = history.popLast() else { return }
        put([step.id], step.before)
        look(at: step.id)
    }

    /// "Go again": from the first of these files, with every decision as it is. A file that changes its pile meanwhile
    /// stays in the round. Without such files nothing happens.
    func goAgain(_ which: Again = .all) {
        let files = items.indices.filter { index in
            let pile = self.pile(of: items[index].id)
            return switch which {
            case .all: true
            case .coming: pile != .skip
            case .pile(let wanted): pile == wanted
            case .open: pile == nil
            }
        }
        guard !files.isEmpty else { return }
        round = files
        again = which
        place = 0
        isAtEnd = false
    }

    // MARK: Result

    /// One decision per new file, in review order.
    func decisions() -> [ReviewDecision] {
        items.map { ReviewDecision(itemID: $0.id, keep: keep.contains($0.id), collections: collections[$0.id] ?? []) }
    }
}
