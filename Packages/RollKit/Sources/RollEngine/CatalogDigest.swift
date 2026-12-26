import Foundation
// See `CatalogQueries.swift`.
import GRDB
import RollCore

// MARK: - Whether the library changed

/// A short text that changes when the catalog content that a snapshot holds changes: assets (also deletes, restores and purges),
/// favourites, locations, groups that the user made, subjects, collections, people (names, hidden, covers), faces, edits,
/// presets, card files, remote deletions, links, and the jobs of originals, details files and keys. Not the snapshot jobs
/// themselves, which every snapshot adds, and not the library information and the second copy of the daily key, which say
/// nothing about the library.
///
/// It comes from the rows, not from their number: a photo that goes into a collection for another one is a change.
extension Catalog {
    /// Digests from before this version have no mark. They came from numbers and sums.
    private static let digestForm = "2:"

    /// `countsUploads: false` leaves out what the uploads change: what is left is the library itself.
    func snapshotFingerprint(countsUploads: Bool = true) throws -> String {
        try database.read { db in try Self.digest(db, countsUploads: countsUploads) }
    }

    /// True while the library is as it was when `stored` was made, in either form.
    func isUnchanged(since stored: String?, countsUploads: Bool = true) throws -> Bool {
        guard let stored else { return false }
        return try database.read { db in
            let now = stored.hasPrefix(Self.digestForm)
                ? try Self.digest(db, countsUploads: countsUploads) : try Self.countedDigest(db, countsUploads: countsUploads)
            return now == stored
        }
    }

    /// The digest that takes the place of one from an earlier version; nil when the library changed since, or when `stored` has this
    /// form already.
    func renewedFingerprint(for stored: String) throws -> String? {
        guard !stored.hasPrefix(Self.digestForm) else { return nil }
        return try database.read { db in
            try Self.countedDigest(db, countsUploads: true) == stored ? Self.digest(db, countsUploads: true) : nil
        }
    }

    private static func digest(_ db: Database, countsUploads: Bool) throws -> String {
        var tables = [
            ("asset", ["id", "pinned", "isFavourite", "aiHeld", "deletedAt", "purgedAt"], "id"),
            ("assetSubject", ["assetID", "label", "confidence"], "assetID, label"),
            ("collection", ["id", "name"], "id"),
            ("assetCollection", ["collectionID", "assetID"], "collectionID, assetID"),
            ("person", ["id", "name", "hidden", "coverFaceID"], "id"),
            ("assetPerson", ["personID", "assetID"], "personID, assetID"),
            ("face", ["id", "personID"], "id"),
            ("edit", ["assetID", "recipe", "updatedAt"], "assetID"),
            ("cardFile", ["id", "contentHash"], "id"),
            ("remoteDeletion", ["id", "status = 'done'"], "id"),
            ("share", ["id", "state", "revision"], "id"),
            ("shareFile", ["id", "isStored"], "id"),
        ]
        // Only when there is one: the update to the version with presets is no change of the library.
        if try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM preset)") == true {
            tables.append(("preset", ["id", "name", "groupName", "content", "missing", "createdAt"], "id"))
        }
        if countsUploads {
            tables.append((
                "uploadJob WHERE role NOT IN ('snapshot', 'library') AND remoteKey NOT LIKE 'keys/recovery-daily-%'",
                ["id", "status = 'verified'"], "id"))
        }
        var hasher = SHA256Hasher()
        func add(_ table: String, _ columns: [String], _ order: String, alsoEmpty: Bool) throws {
            var isNamed = false
            func name() {
                if !isNamed { hasher.update(Data("\(table.prefix { $0 != " " })\n".utf8)) }
                isNamed = true
            }
            if alsoEmpty { name() }
            // `quote` keeps two rows from having the text of two others.
            let row = columns.map { "quote(\($0))" }.joined(separator: " || ',' || ")
            let rows = try String.fetchCursor(db, sql: "SELECT \(row) FROM \(table) ORDER BY \(order)")
            while let row = try rows.next() {
                name()
                hasher.update(Data("\(row)\n".utf8))
            }
        }
        for (table, columns, order) in tables { try add(table, columns, order, alsoEmpty: true) }
        // What came later adds nothing without a row, so an update sends no catalog copy. The groups that the scan finds do not
        // count: another scan finds them again.
        try add("asset WHERE place IS NOT NULL", ["id", "place"], "id", alsoEmpty: false)
        try add("assetGroup WHERE byHand", ["assetID", "groupID", "isTop"], "assetID", alsoEmpty: false)
        return digestForm + hasher.hex()
    }

    /// The digest of the versions before this one, letter for letter. After the update it says once that nothing changed, so the
    /// update itself sends no catalog copy.
    private static func countedDigest(_ db: Database, countsUploads: Bool) throws -> String {
        var queries = [
            "SELECT COUNT(*) || ':' || COALESCE(MAX(id), 0) || ':' || COALESCE(SUM(pinned), 0) FROM asset",
            // Pause and delete: Recently Deleted, restores and purges.
            """
            SELECT COUNT(deletedAt) || ':' || COALESCE(MAX(deletedAt), '') || ':' || COUNT(purgedAt)
                || ':' || (SELECT COUNT(*) || '/' || COALESCE(SUM(status = 'done'), 0) FROM remoteDeletion)
            FROM asset
            """,
            // Which photos are favourites, not only how many. An AI edit is a new asset row.
            "SELECT COUNT(*) || ':' || COALESCE(SUM(id * id), 0) FROM asset WHERE isFavourite = 1",
            "SELECT COUNT(*) || ':' || COALESCE(SUM(confidence), 0) FROM assetSubject",
            "SELECT COUNT(*) || ':' || COALESCE(MAX(id), 0) FROM collection",
            "SELECT COUNT(*) FROM assetCollection",
            """
            SELECT COUNT(*) || ':' || COALESCE(group_concat(
                id || '=' || COALESCE(name, '') || '/' || hidden || '/' || COALESCE(coverFaceID, ''), ','), '')
            FROM person
            """,
            "SELECT COUNT(*) FROM assetPerson",
            // Faces and edits: a day with only a face scan, a merge or an edit still gets its snapshot.
            """
            SELECT COUNT(*) || ':' || COALESCE(MAX(id), 0) || ':' || COALESCE(SUM(personID), 0) FROM face
            """,
            """
            SELECT COUNT(*) || ':' || COALESCE(MAX(updatedAt), '') || ':' || COALESCE(SUM(length(recipe)), 0)
            FROM edit
            """,
            "SELECT COUNT(*) || ':' || COALESCE(MAX(id), 0) FROM cardFile",
        ]
        if countsUploads {
            queries.append("""
                SELECT COUNT(*) || ':' || COALESCE(MAX(id), 0) || ':' || COALESCE(SUM(status = 'verified'), 0)
                FROM uploadJob WHERE role NOT IN ('snapshot', 'library') AND remoteKey NOT LIKE 'keys/recovery-daily-%'
                """)
        }
        let parts = try queries.map { sql in try String.fetchOne(db, sql: sql) ?? "" } + String.fetchAll(db, sql: """
            -- Links and their files: after a recovery, only what a snapshot has can be stopped. No row without a link, so
            -- the update to the version with links is no change of the library.
            SELECT group_concat(id || '/' || state || '/' || revision, ',')
                || ':' || (SELECT COUNT(*) || '/' || COALESCE(MAX(rowid), 0) || '/' || COALESCE(SUM(isStored), 0) FROM shareFile)
            FROM share HAVING COUNT(*) > 0
            """) + String.fetchAll(db, sql: """
            -- The same for presets.
            SELECT group_concat(id || '/' || name || '/' || groupName || '/' || content, ',') FROM preset HAVING COUNT(*) > 0
            """)
        var hasher = SHA256Hasher()
        hasher.update(Data(parts.joined(separator: "|").utf8))
        return hasher.hex()
    }
}
