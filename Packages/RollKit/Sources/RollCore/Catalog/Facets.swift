import Foundation
import GRDB

/// The groups of search suggestions, in display order.
public enum FacetKind: String, Sendable, Hashable, CaseIterable {
    case person, collection, favourites, subject, place, month, kind, lens, camera
}

/// One search suggestion: a token, its display label and the number of matching assets.
public struct Facet: Hashable, Sendable {
    public var kind: FacetKind
    public var token: SearchToken
    public var label: String
    public var count: Int

    public init(kind: FacetKind, token: SearchToken, label: String, count: Int) {
        self.kind = kind
        self.token = token
        self.label = label
        self.count = count
    }
}

extension Catalog {
    /// Search suggestions grouped by `FacetKind`, in `FacetKind` order. A label matches when
    /// it, or one of its words, starts with `prefix` (case and diacritics are ignored). Each
    /// group holds at most `limitPerKind` facets, most assets first (months newest first).
    /// An empty prefix returns the first of each kind in `whenEmpty`: the top 3 people, top 3
    /// collections and top 6 subjects. Tokens in `excluding` are never suggested. With `within`,
    /// only assets that match all of those tokens count, so every suggestion can be added to them.
    public func suggestions(
        prefix: String, excluding: [SearchToken], limitPerKind: Int, within tokens: [SearchToken] = [],
        whenEmpty: [FacetKind: Int] = [.person: 3, .collection: 3, .subject: 6]
    ) throws -> [Facet] {
        let needle = Self.fold(prefix.trimmingCharacters(in: .whitespacesAndNewlines))
        let excluded = Set(excluding)
        return try database.read { db in
            func facets(_ kind: FacetKind, limit: Int, where matches: (Facet) -> Bool) throws -> [Facet] {
                Array(try Self.allFacets(db, kind: kind, within: tokens)
                    .filter { !excluded.contains($0.token) && matches($0) }
                    .prefix(max(limit, 0)))
            }
            if needle.isEmpty {
                return try FacetKind.allCases.flatMap { kind in
                    guard let limit = whenEmpty[kind] else { return [Facet]() }
                    return try facets(kind, limit: limit) { _ in true }
                }
            }
            return try FacetKind.allCases.flatMap { kind in
                try facets(kind, limit: limitPerKind) {
                    // Both spellings find the favourites.
                    Self.label($0.label, matches: needle) || (kind == .favourites && "favorites".hasPrefix(needle))
                }
            }
        }
    }

    /// Every value of one kind with its asset count, in display order. Only assets that match `tokens` count.
    static func allFacets(_ db: Database, kind: FacetKind, within tokens: [SearchToken] = []) throws -> [Facet] {
        let (scope, arguments) = conditions(for: SearchQuery(tokens: tokens))
        switch kind {
        case .person:
            return try Row.fetchAll(db, sql: """
                SELECT p.id, p.name, COUNT(*) AS count FROM person p
                JOIN assetPerson ap ON ap.personID = p.id
                JOIN asset ON asset.id = ap.assetID AND \(scope)
                WHERE p.name IS NOT NULL AND p.hidden = 0
                GROUP BY p.id ORDER BY count DESC, p.name COLLATE NOCASE
                """, arguments: arguments)
                .map { Facet(kind: .person, token: .person($0["id"]), label: $0["name"], count: $0["count"]) }
        case .collection:
            return try Row.fetchAll(db, sql: """
                SELECT c.name, COUNT(*) AS count FROM collection c
                JOIN assetCollection ac ON ac.collectionID = c.id
                JOIN asset ON asset.id = ac.assetID AND \(scope)
                GROUP BY c.id ORDER BY count DESC, c.name
                """, arguments: arguments)
                .map { Facet(kind: .collection, token: .collection($0["name"]), label: $0["name"], count: $0["count"]) }
        case .subject:
            return try Row.fetchAll(db, sql: """
                SELECT label, COUNT(*) AS count FROM assetSubject
                JOIN asset ON asset.id = assetSubject.assetID AND \(scope)
                GROUP BY label ORDER BY count DESC, label
                """, arguments: arguments)
                .map { Facet(kind: .subject, token: .subject($0["label"]), label: $0["label"], count: $0["count"]) }
        case .favourites:
            let (sql, all) = conditions(for: SearchQuery(tokens: tokens + [.favourites]))
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM asset WHERE \(sql)", arguments: all) ?? 0
            return count == 0 ? [] : [Facet(kind: .favourites, token: .favourites, label: "Favourites", count: count)]
        case .place:
            return try valueFacets(db, column: "place", kind: .place, scope: (scope, arguments), token: SearchToken.place)
        case .lens:
            return try valueFacets(db, column: "lensModel", kind: .lens, scope: (scope, arguments), token: SearchToken.lens)
        case .camera:
            return try valueFacets(db, column: "cameraModel", kind: .camera, scope: (scope, arguments), token: SearchToken.camera)
        case .month:
            return try Row.fetchAll(db, sql: """
                SELECT \(SearchIndex.localMonthSQL) AS month, COUNT(*) AS count FROM asset
                WHERE \(scope)
                GROUP BY month ORDER BY month DESC
                """, arguments: arguments).compactMap { row in
                let key: String = row["month"]
                let parts = key.split(separator: "-").compactMap { Int($0) }
                guard parts.count == 2, (1...12).contains(parts[1]) else { return nil }
                return Facet(
                    kind: .month,
                    token: .month(year: parts[0], month: parts[1]),
                    label: "\(monthNames[parts[1] - 1]) \(parts[0])",
                    count: row["count"])
            }
        case .kind:
            return try Row.fetchAll(db, sql: """
                SELECT kind, COUNT(*) AS count FROM asset WHERE \(scope) GROUP BY kind ORDER BY count DESC, kind
                """, arguments: arguments).compactMap { row in
                guard let kind = MediaKind(rawValue: row["kind"]) else { return nil }
                return Facet(kind: .kind, token: .kind(kind), label: kindLabel(kind), count: row["count"])
            }
        }
    }

    private static func valueFacets(
        _ db: Database, column: String, kind: FacetKind, scope: (sql: String, arguments: StatementArguments),
        token: (String) -> SearchToken
    ) throws -> [Facet] {
        try Row.fetchAll(db, sql: """
            SELECT \(column) AS value, COUNT(*) AS count FROM asset
            WHERE \(column) IS NOT NULL AND \(column) <> '' AND \(scope.sql)
            GROUP BY \(column) ORDER BY count DESC, \(column)
            """, arguments: scope.arguments)
            .map { Facet(kind: kind, token: token($0["value"]), label: $0["value"], count: $0["count"]) }
    }

    static let monthNames = [
        "January", "February", "March", "April", "May", "June",
        "July", "August", "September", "October", "November", "December",
    ]

    static func kindLabel(_ kind: MediaKind) -> String {
        switch kind {
        case .photo: "Photos"
        case .video: "Videos"
        }
    }

    static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// True when the folded label, or one of its words, starts with the folded needle.
    static func label(_ label: String, matches needle: String) -> Bool {
        let folded = fold(label)
        if folded.hasPrefix(needle) { return true }
        return folded
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .contains { $0.hasPrefix(needle) }
    }
}
