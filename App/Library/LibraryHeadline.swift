import Foundation
import RollCore

/// What a library page is about. The query says it: the whole library, one person, one album, or a search.
enum LibraryPage: Equatable {
    case library
    case person(Int64)
    case album(String)
    case search

    init(_ query: SearchQuery) {
        let hasText = !query.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        switch (query.tokens.count, query.tokens.first, hasText) {
        case (0, _, false): self = .library
        case (1, .person(let id), false): self = .person(id)
        case (1, .collection(let name), false): self = .album(name)
        default: self = .search
        }
    }

    var albumName: String? {
        if case .album(let name) = self { name } else { nil }
    }
}

extension LibraryViewController {
    /// The big line above the photos: what the page shows, and a muted detail.
    struct Headline: Equatable {
        var title = ""
        var detail = ""

        /// The line of a page that does not follow the scrolling: a person, an album or a filter. The bar above says what a
        /// filter is ("Photos of Nora"), so the line has what the bar does not say: how many, and from when.
        static func page(_ query: SearchQuery, content: LibraryContent, isFilter: Bool) -> Headline {
            let count = LibraryWords.count(content.assets), dates = LibraryWords.dates(content.months.map(\.month))
            switch LibraryPage(query) {
            case .library:
                return Headline(title: "Library")
            case .person(let id) where !isFilter:
                return Headline(title: content.personNames[id] ?? "No name yet", detail: count)
            case .album(let name) where !isFilter:
                return Headline(title: name, detail: dates.isEmpty ? count : "\(count), \(dates)")
            case .person, .album, .search:
                return Headline(title: count, detail: dates)
            }
        }

        /// The line of the library: the month at the top of the view, and the places of its photos that are in view.
        static func live(_ content: LibraryContent, run: Int, visible: Range<Int>) -> Headline {
            guard content.months.indices.contains(run) else { return Headline(title: "Library") }
            let month = content.months[run]
            var places: [String] = []
            for asset in content.assets[visible.clamped(to: month.range)] {
                guard let place = asset.place, !places.contains(place) else { continue }
                places.append(place)
                if places.count == 3 { break }
            }
            return Headline(title: month.month.title, detail: places.joined(separator: ", "))
        }
    }
}

/// The words of the library pages. Pure, for tests.
enum LibraryWords {
    /// "7 photos", "1 video", "12 photos and videos".
    static func count(_ assets: some Sequence<Asset>) -> String {
        var photos = 0, videos = 0
        for asset in assets {
            if asset.kind == .video { videos += 1 } else { photos += 1 }
        }
        if videos == 0 { return Formats.count(photos, "photo") }
        if photos == 0 { return Formats.count(videos, "video") }
        return "\((photos + videos).formatted()) photos and videos"
    }

    /// The time of an album, from its months (newest first): "June 2026", "June to December 2026", "2024 to 2026".
    static func dates(_ months: [Month]) -> String {
        guard let last = months.max(), let first = months.min() else { return "" }
        if first == last { return last.title }
        if first.year == last.year { return "\(first.name) to \(last.title)" }
        return "\(first.year) to \(last.year)"
    }

    /// The words of a search: "Sinaia, December 2026, dog".
    static func search(_ query: SearchQuery, names: [Int64: String] = [:]) -> String {
        let text = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = query.tokens.map { word($0, names: names) } + (text.isEmpty ? [] : [text])
        return words.joined(separator: ", ")
    }

    private static func word(_ token: SearchToken, names: [Int64: String]) -> String {
        switch token {
        case .person(let id): names[id] ?? "No name yet"
        case .collection(let name): name
        case .subject(let label): label.prefix(1).uppercased() + label.dropFirst()
        case .place(let place): place
        case .month(let year, let month): Formats.monthTitle(year: year, month: month)
        case .kind(let kind): kind == .photo ? "Photos" : "Videos"
        case .lens(let lens): lens
        case .camera(let camera): camera
        case .favourites: "Favourites"
        }
    }

    /// While an old catalog waits for the engine (`AppEnvironment.catalogWaits`).
    static let waiting = "Getting your library ready"

    /// The quiet words of a page without photos.
    static func empty(_ query: SearchQuery, names: [Int64: String] = [:]) -> (title: String, message: String?) {
        switch LibraryPage(query) {
        case .library: (EmptyLibraryView.title, EmptyLibraryView.message)
        case .person: ("No photos of this person", nil)
        case .album: ("This album is empty", "Drag photos onto it in the sidebar.")
        case .search: ("Nothing matches “\(search(query, names: names))”", nil)
        }
    }

    /// What the heart does.
    static func heart(isFavourite: Bool) -> String {
        isFavourite ? "Remove from Favourites" : "Add to Favourites"
    }

    /// "20 December 2026, Sinaia": what VoiceOver says for a photo.
    static func spoken(_ asset: Asset) -> String {
        let day = Formats.date(asset.captureDate, pattern: "d MMMM yyyy", offsetSeconds: asset.timeZoneOffsetSeconds)
        let words = [
            asset.isAIEdit ? "AI edit" : asset.kind == .video ? "Video" : "Photo", day, asset.place,
            asset.isFavourite ? "favourite" : nil, asset.localPath == nil ? "not on this Mac" : nil,
        ]
        return words.compactMap(\.self).joined(separator: ", ")
    }
}
