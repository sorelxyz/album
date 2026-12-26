import Foundation
import RollCore

/// The photos of one library page, newest first, with their shapes and months. Made off the main thread.
struct LibraryContent: Sendable {
    /// Neighbours that were taken in the same month.
    struct MonthRun: Equatable, Sendable {
        var month: Month
        var range: Range<Int>
    }

    /// The tiles of the page: a closed group is only its top photo.
    private(set) var assets: [Asset] = []
    /// Everything that the query found, and the shapes that an edit changed.
    private var all: [Asset] = []
    private var edited: [Int64: Double] = [:]
    private var timeZone = TimeZone.current
    /// Only on the page of the whole library.
    private(set) var groups = LibraryGroups()
    /// The numbers of the groups, by the index of their tile.
    private(set) var numbers: [Int: LibraryGroups.Number] = [:]
    /// Width / height of each photo.
    private(set) var aspects: [Double] = []
    private var aspectSum = 0.0
    private(set) var months: [MonthRun] = []
    /// The indexes of the photos that are two rows high when there is room (`LibraryRows`): the favourites. None on a page
    /// that shows only favourites, where nothing would stand out.
    private(set) var tall: [Int] = []
    /// The page asks for favourites only.
    private var showsOnlyFavourites = false
    /// The names of the people in the query.
    var personNames: [Int64: String] = [:]
    /// Photos and videos with a small copy on this Mac: they open at once, also without their original.
    private(set) var withCopy: Set<Int64> = []

    /// Nothing of this file is here but its thumbnail: it needs the backup to open.
    func isAway(_ asset: Asset) -> Bool { asset.localPath == nil && asset.id.map(withCopy.contains) != true }

    init() {}

    /// - Parameter edited: the shape of photos with a crop or a turn, by asset id.
    init(
        assets: [Asset], edited: [Int64: Double] = [:], groups: [Int64: PhotoGroup] = [:], timeZone: TimeZone = .current
    ) {
        all = assets
        self.edited = edited
        self.groups = LibraryGroups(groups)
        self.timeZone = timeZone
        arrange()
    }

    /// Opens these groups and closes all others.
    mutating func setOpen(_ groupIDs: Set<Int64>) {
        if groups.setOpen(groupIDs) { arrange() }
    }

    /// The group of a photo on this page.
    func group(of asset: Asset) -> PhotoGroup? { asset.id.flatMap { groups.byPhoto[$0] } }

    private mutating func arrange() {
        // On the page of the favourites, one that is not one any more leaves at once, and has its old place when it is back.
        let tiles = groups.tiles(showsOnlyFavourites ? all.filter(\.isFavourite) : all)
        assets = tiles.map(\.asset)
        numbers = Dictionary(uniqueKeysWithValues: tiles.enumerated().compactMap { index, tile in tile.number.map { (index, $0) } })
        aspects = assets.map { Self.aspect($0, edited: edited) }
        aspectSum = aspects.reduce(0, +)
        findTall()
        months = []
        for (index, tile) in tiles.enumerated() {
            let month = Month(tile.place.captureDate, offsetSeconds: tile.place.timeZoneOffsetSeconds, timeZone: timeZone)
            // The order is by the moment of the capture. Around midnight on the first of a month, two time zones can
            // make a photo look newer than the one before it: it stays in the run.
            if let last = months.last, month >= last.month {
                months[months.count - 1].range = last.range.lowerBound..<(index + 1)
            } else {
                months.append(MonthRun(month: month, range: index..<(index + 1)))
            }
        }
    }

    static func load(_ query: SearchQuery, from catalog: Catalog) throws -> LibraryContent {
        var content = LibraryContent(
            assets: try catalog.search(query), edited: (try? catalog.editedAspectRatios()) ?? [:],
            groups: LibraryPage(query) == .library ? (try? catalog.groups()) ?? [:] : [:])
        content.showOnlyFavourites(query.tokens.contains(.favourites))
        if content.all.contains(where: { $0.localPath == nil }) { content.withCopy = (try? catalog.assetsWithCopy()) ?? [] }
        let asksForPeople = query.tokens.contains { if case .person = $0 { true } else { false } }
        if asksForPeople {
            // Hidden people have a page too.
            for person in ((try? catalog.people()) ?? []) + ((try? catalog.hiddenPeople()) ?? []) {
                content.personNames[person.id] = person.name
            }
        }
        return content
    }

    mutating func showOnlyFavourites(_ only: Bool) {
        guard only != showsOnlyFavourites else { return }
        showsOnlyFavourites = only
        arrange()
    }

    private mutating func findTall() {
        tall = showsOnlyFavourites ? [] : assets.indices.filter { assets[$0].isFavourite }
    }

    /// Before the engine has the change: the heart answers at once.
    mutating func setFavourite(_ ids: Set<Int64>, _ isFavourite: Bool) {
        for index in all.indices where all[index].id.map(ids.contains) == true { all[index].isFavourite = isFavourite }
        guard !showsOnlyFavourites else { return arrange() }
        for index in assets.indices where assets[index].id.map(ids.contains) == true { assets[index].isFavourite = isFavourite }
        findTall()
    }

    /// The grid looks the same: the same photos in the same order, places and groups. What stands on a tile can differ.
    func hasSameTiles(as other: LibraryContent) -> Bool {
        assets.count == other.assets.count && aspects == other.aspects && tall == other.tall && numbers == other.numbers
            && months == other.months
            && zip(assets, other.assets).allSatisfy {
                $0.id == $1.id && $0.contentHash == $1.contentHash && $0.durationSeconds == $1.durationSeconds
            }
    }

    /// The width of all tiles in one row of height 1. Two rows of a tall one take the room of four.
    var length: Double { aspectSum + 3 * tall.reduce(0) { $0 + aspects[$1] } }

    /// The index in `months` of the photo at `index`.
    func monthRun(of index: Int) -> Int? {
        guard assets.indices.contains(index) else { return nil }
        return BinarySearch.first(in: months.count) { months[$0].range.upperBound > index }
    }

    /// The aspect ratio of a photo's thumbnail; 3:2 or 16:9 when the size is unknown. A crop or a turn wins.
    static func aspect(_ asset: Asset, edited: [Int64: Double] = [:]) -> Double {
        if let id = asset.id, let aspect = edited[id], aspect.isFinite, aspect > 0 {
            return aspect
        }
        if let width = asset.pixelWidth, let height = asset.pixelHeight, width > 0, height > 0 {
            return Double(width) / Double(height)
        }
        return asset.kind == .video ? 16.0 / 9.0 : 3.0 / 2.0
    }
}

/// A month of a year.
struct Month: Hashable, Comparable, Sendable {
    var year: Int
    var month: Int

    init(year: Int, month: Int) {
        self.year = year
        self.month = month
    }

    /// The month of a capture in the time zone of the camera, or in `timeZone` when the camera did not record one.
    /// Plain arithmetic (days from civil): `Calendar` takes too long for a library of 50,000 photos.
    init(_ date: Date, offsetSeconds: Int?, timeZone: TimeZone = .current) {
        let offset = offsetSeconds ?? timeZone.secondsFromGMT(for: date)
        let days = Int(((date.timeIntervalSince1970 + Double(offset)) / 86_400).rounded(.down)) + 719_468
        let era = (days >= 0 ? days : days - 146_096) / 146_097
        let dayOfEra = days - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let shifted = (5 * dayOfYear + 2) / 153
        month = shifted < 10 ? shifted + 3 : shifted - 9
        year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
    }

    static func < (lhs: Month, rhs: Month) -> Bool {
        (lhs.year, lhs.month) < (rhs.year, rhs.month)
    }

    /// "December".
    var name: String { String(title.dropLast("\(year)".count + 1)) }
    /// "December 2026".
    var title: String { Formats.monthTitle(year: year, month: month) }
}

enum BinarySearch {
    /// The first index in `0..<count` for which `isAtOrAfter` is true, for a predicate that is false and then true.
    /// `count` when it is never true.
    static func first(in count: Int, where isAtOrAfter: (Int) -> Bool) -> Int {
        var low = 0
        var high = count
        while low < high {
            let mid = (low + high) / 2
            if isAtOrAfter(mid) { high = mid } else { low = mid + 1 }
        }
        return low
    }
}
