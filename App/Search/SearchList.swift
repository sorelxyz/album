import CoreGraphics
import Foundation
import RollCore

/// One row of the search panel: a person, an album, a place…, or every photo that matches.
struct SearchRow: Identifiable, Hashable, Sendable {
    enum Target: Hashable, Sendable {
        case token(SearchToken)
        /// Every photo with the words in the field and this text.
        case all(text: String)
    }

    enum Picture: Hashable, Sendable {
        case face(Int64?, photo: String?)
        case photo(String?)
        case glyph(Glyph)
    }

    var target: Target
    var title: String
    var count: Int
    var picture: Picture

    var id: Target { target }
}

struct SearchGroup: Identifiable, Hashable, Sendable {
    var title: String
    var rows: [SearchRow]

    var id: String { title }
}

/// The rows for the words and the text in the field, read from the catalog.
struct SearchList: Sendable {
    var groups: [SearchGroup]
    /// The names of the people, for the words in the field.
    var names: [Int64: String]

    /// What the panel shows before anything is typed.
    static let whenEmpty: [FacetKind: Int] = [.favourites: 1, .person: 4, .subject: 6, .collection: 4, .place: 2, .month: 2]
    static let order: [FacetKind] = [.favourites, .person, .subject, .collection, .place, .month, .kind, .lens, .camera]

    static func title(_ kind: FacetKind) -> String {
        switch kind {
        // One row, and its name says it.
        case .favourites: ""
        case .person: "People"
        case .collection: "Albums"
        case .subject: "In the photo"
        case .place: "Places"
        case .month: "Dates"
        case .kind: "Type"
        case .lens: "Lenses"
        case .camera: "Cameras"
        }
    }

    /// - Parameter covers: the picture of each album, by name.
    @concurrent
    static func load(_ query: SearchQuery, catalog: Catalog, covers: [String: String]) async -> SearchList? {
        guard !Task.isCancelled,
              let facets = try? catalog.suggestions(
                prefix: query.text, excluding: query.tokens, limitPerKind: .max, within: query.tokens, whenEmpty: whenEmpty),
              let people = try? catalog.people()
        else { return nil }
        var pictures: [SearchToken: SearchRow.Picture] = [:]
        for person in people {
            // A person that the face scan did not make has no face picture: a photo of them is in its place.
            let photo = person.coverFaceID == nil
                ? person.coverAssetID.flatMap { try? catalog.asset(id: $0)?.contentHash } : nil
            pictures[.person(person.id)] = .face(person.coverFaceID, photo: photo)
        }
        var names = people.reduce(into: [Int64: String]()) { $0[$1.id] = $1.name }
        // The People page leaves out a person with one or two faces; a search finds them by name.
        for facet in facets {
            guard case .person(let id) = facet.token, names[id] == nil else { continue }
            names[id] = facet.label
            let photo = try? catalog.search(SearchQuery(tokens: [facet.token]), limit: 1).first?.contentHash
            pictures[facet.token] = .face(nil, photo: photo)
        }
        for (name, hash) in covers { pictures[.collection(name)] = .photo(hash) }
        let all = query.isSearch ? (try? catalog.count(query)) ?? 0 : 0
        return SearchList(groups: groups(query, facets: facets, all: all, names: names, pictures: pictures), names: names)
    }

    /// The groups in the order of the panel. "All with …" is the last row for a typed text. Without a text it is the
    /// first one, because it is what the words in the field say.
    static func groups(
        _ query: SearchQuery, facets: [Facet], all: Int, names: [Int64: String] = [:],
        pictures: [SearchToken: SearchRow.Picture] = [:]
    ) -> [SearchGroup] {
        var groups = order.compactMap { kind -> SearchGroup? in
            let rows = facets.filter { $0.kind == kind }.map { facet in
                SearchRow(
                    target: .token(facet.token), title: kind == .subject ? label(facet.token, names: names) : facet.label,
                    count: facet.count, picture: pictures[facet.token] ?? .glyph(glyph(facet.token)))
            }
            return rows.isEmpty ? nil : SearchGroup(title: title(kind), rows: rows)
        }
        guard all > 0 else { return groups }
        let text = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = text.isEmpty
            ? query.tokens.map { token in
                if case .subject(let subject) = token { SubjectWords.inSentence(subject) } else { label(token, names: names) }
            }.formatted(.list(type: .and).locale(Locale(identifier: "en_GB")))
            : "“\(text)”"
        let row = SearchRow(target: .all(text: text), title: "All with \(words)", count: all, picture: .glyph(.library))
        groups.insert(SearchGroup(title: "Photos", rows: [row]), at: text.isEmpty ? 0 : groups.count)
        return groups
    }

    static func label(_ token: SearchToken, names: [Int64: String]) -> String {
        switch token {
        case .person(let id): names[id] ?? "Person"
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

    static func glyph(_ token: SearchToken) -> Glyph {
        switch token {
        case .person: .people
        case .collection: .albums
        case .subject(let label): .subject(label)
        case .place: .pin
        case .month: .calendar
        case .kind(let kind): kind == .photo ? .library : .play
        case .lens: .lens
        case .camera: .camera
        case .favourites: .heart
        }
    }
}

extension SearchQuery {
    /// The query narrows the library: it has words, or a text with a letter or a number.
    var isSearch: Bool {
        !tokens.isEmpty || text.contains { $0.isLetter || $0.isNumber }
    }
}

/// A photo of the highlighted row, with its picture already read, so that the photos change without an empty moment.
struct SearchPhoto: Identifiable, Sendable {
    var asset: Asset
    var image: CGImage?

    var id: String { asset.contentHash }

    @concurrent
    static func load(_ query: SearchQuery, catalog: Catalog, loader: ThumbnailLoader) async -> [SearchPhoto]? {
        guard !Task.isCancelled, let found = try? catalog.search(query, limit: Mosaic.maximum) else { return nil }
        var assets = Array(found.prefix(Mosaic.shown(of: found.count)))
        // The large place is wide: the newest wide photo goes there, when there is one.
        if assets.count > 2, let wide = assets.firstIndex(where: { ($0.pixelWidth ?? 0) > ($0.pixelHeight ?? 0) }) {
            assets.insert(assets.remove(at: wide), at: 0)
        }
        var photos = assets.map { SearchPhoto(asset: $0) }
        await withTaskGroup(of: (Int, CGImage?).self) { group in
            for (index, asset) in assets.enumerated() {
                let tier = index > 0 ? 512 : (assets.count == 1 ? 2560 : 1024)
                group.addTask { (index, await loader.image(hash: asset.contentHash, tier: tier)) }
            }
            for await (index, image) in group { photos[index].image = image }
        }
        return Task.isCancelled ? nil : photos
    }
}
