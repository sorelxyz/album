import Foundation
import GRDB

/// One structured filter in a library search. Tokens in a query combine with AND.
public enum SearchToken: Hashable, Sendable, Codable {
    case person(Int64)
    case collection(String)
    case subject(String)
    case place(String)
    case month(year: Int, month: Int)
    case kind(MediaKind)
    case lens(String)
    case camera(String)
    case favourites
}

/// A library search: structured tokens plus free text.
public struct SearchQuery: Hashable, Sendable {
    public var tokens: [SearchToken]
    public var text: String

    public init(tokens: [SearchToken] = [], text: String = "") {
        self.tokens = tokens
        self.text = text
    }
}

extension Catalog {
    /// Assets that match every token and every word of `text`, newest capture first. AI edits stand after their original.
    /// Each word of `text` is a prefix match on the name, place, lens, camera, subjects,
    /// collections and people of the asset.
    public func search(_ query: SearchQuery, limit: Int? = nil, order: AssetOrder = .newestFirst) throws -> [Asset] {
        try database.read { db in try Self.search(db, query, limit: limit, order: order) }
    }

    /// The number of assets that `search` finds.
    public func count(_ query: SearchQuery) throws -> Int {
        try database.read { db in
            let (sql, arguments) = Self.conditions(for: query)
            return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM asset WHERE \(sql)", arguments: arguments) ?? 0
        }
    }

    /// The results of `search` now and after every change to the catalog through this
    /// `Catalog`. Writes from another process are not seen.
    public func observeSearch(_ query: SearchQuery) -> AsyncValueObservation<[Asset]> {
        ValueObservation
            .tracking { db in try Catalog.search(db, query, limit: nil) }
            .removeDuplicates()
            .values(in: database)
    }

    static func search(
        _ db: Database, _ query: SearchQuery, limit: Int?, order: AssetOrder = .newestFirst
    ) throws -> [Asset] {
        var (sql, arguments) = conditions(for: query)
        sql = "SELECT asset.* FROM asset WHERE \(sql) ORDER BY \(order.sql())"
        if let limit {
            sql += " LIMIT ?"
            arguments += [limit]
        }
        return try Asset.fetchAll(db, sql: sql, arguments: arguments)
    }

    /// The SQL condition on `asset` of a query, with its arguments.
    static func conditions(for query: SearchQuery) -> (sql: String, arguments: StatementArguments) {
        // Assets in Recently Deleted (and purged ones) are never in the library or its searches.
        var conditions: [String] = [SearchIndex.notDeletedSQL]
        var arguments = StatementArguments()
        for token in query.tokens {
            let (sql, tokenArguments) = condition(for: token)
            conditions.append(sql)
            arguments += tokenArguments
        }
        if let pattern = SearchIndex.prefixPattern(query.text) {
            conditions.append("asset.id IN (SELECT rowid FROM assetSearch WHERE assetSearch MATCH ?)")
            arguments += [pattern]
        }
        return (conditions.joined(separator: " AND "), arguments)
    }

    private static func condition(for token: SearchToken) -> (String, StatementArguments) {
        switch token {
        case .person(let id):
            return ("asset.id IN (SELECT assetID FROM assetPerson WHERE personID = ?)", [id])
        case .collection(let name):
            return ("""
                asset.id IN (SELECT ac.assetID FROM assetCollection ac
                             JOIN collection c ON c.id = ac.collectionID WHERE c.name = ?)
                """, [name])
        case .subject(let label):
            return ("asset.id IN (SELECT assetID FROM assetSubject WHERE label = ?)", [label])
        case .place(let place):
            return ("asset.place = ?", [place])
        case .month(let year, let month):
            return ("\(SearchIndex.localMonthSQL) = ?", [SearchIndex.monthKey(year: year, month: month)])
        case .kind(let kind):
            return ("asset.kind = ?", [kind.rawValue])
        case .lens(let lens):
            return ("asset.lensModel = ?", [lens])
        case .camera(let camera):
            return ("asset.cameraModel = ?", [camera])
        case .favourites:
            return ("asset.isFavourite = 1", [])
        }
    }
}

// MARK: - Pause and delete

extension Catalog {
    /// Recently Deleted: assets that were deleted and are not purged yet, most recently deleted first.
    public func recentlyDeleted() throws -> [Asset] {
        try database.read { db in try Self.recentlyDeleted(db) }
    }

    /// The results of `recentlyDeleted` now and after every change through this `Catalog`.
    public func observeRecentlyDeleted() -> AsyncValueObservation<[Asset]> {
        ValueObservation
            .tracking { db in try Catalog.recentlyDeleted(db) }
            .removeDuplicates()
            .values(in: database)
    }

    /// Photos and videos in the library, without Recently Deleted.
    public func assetCount() throws -> Int {
        try database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM asset WHERE deletedAt IS NULL") ?? 0
        }
    }

    /// The number of assets in Recently Deleted (the rail shows the tab only when it is above 0).
    public func recentlyDeletedCount() throws -> Int {
        try database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM asset WHERE \(SearchIndex.inRecentlyDeletedSQL)") ?? 0
        }
    }

    static func recentlyDeleted(_ db: Database) throws -> [Asset] {
        try Asset.fetchAll(db, sql: """
            SELECT asset.* FROM asset WHERE \(SearchIndex.inRecentlyDeletedSQL)
            ORDER BY asset.deletedAt DESC, \(AssetOrder.newestFirst.sql())
            """)
    }
}

/// The FTS5 table `assetSearch` and helpers shared by search and suggestions.
enum SearchIndex {
    /// The asset is in the library: not in Recently Deleted and not purged.
    static let notDeletedSQL = "asset.deletedAt IS NULL"
    /// The asset is in Recently Deleted: deleted and not purged yet.
    static let inRecentlyDeletedSQL = "asset.deletedAt IS NOT NULL AND asset.purgedAt IS NULL"

    /// The capture month of `asset` as `YYYY-MM` in the local time of the capture. Without a
    /// recorded offset, the time zone of this Mac is used.
    static let localMonthSQL = """
        strftime('%Y-%m', asset.captureDate, CASE WHEN asset.timeZoneOffsetSeconds IS NULL \
        THEN 'localtime' ELSE asset.timeZoneOffsetSeconds || ' seconds' END)
        """

    static func monthKey(year: Int, month: Int) -> String {
        String(format: "%04d-%02d", year, month)
    }

    /// An FTS5 pattern that needs every word of `text` as a token prefix, or nil when `text`
    /// has no letters or digits. Each word is quoted, so FTS5 syntax in `text` has no effect.
    static func prefixPattern(_ text: String) -> String? {
        let words = text
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard !words.isEmpty else { return nil }
        return words.map { "\"\($0)\"*" }.joined(separator: " ")
    }

    /// Rebuilds the search rows of the assets from the catalog tables. Call it in the same
    /// transaction as every change to an asset's name, place, lens, camera, subjects,
    /// collections or people.
    static func reindex(_ db: Database, assetIDs: some Sequence<Int64>) throws {
        for id in Set(assetIDs) {
            try db.execute(sql: "DELETE FROM assetSearch WHERE rowid = ?", arguments: [id])
            try db.execute(sql: insertSQL + " WHERE a.id = ?", arguments: [id])
        }
    }

    /// Makes the search rows of every asset again (the whole catalog was replaced).
    static func rebuild(_ db: Database) throws {
        try db.execute(sql: "DELETE FROM assetSearch")
        try db.execute(sql: insertSQL)
    }

    private static let insertSQL = """
        INSERT INTO assetSearch (rowid, originalName, place, lens, camera, subjects, collections, people)
        SELECT a.id, a.originalName, a.place, a.lensModel, a.cameraModel,
               (SELECT group_concat(label, ' ') FROM assetSubject WHERE assetID = a.id),
               (SELECT group_concat(c.name, ' ') FROM collection c
                JOIN assetCollection ac ON ac.collectionID = c.id WHERE ac.assetID = a.id),
               (SELECT group_concat(p.name, ' ') FROM person p
                JOIN assetPerson ap ON ap.personID = p.id WHERE ap.assetID = a.id)
        FROM asset a
        """
}
