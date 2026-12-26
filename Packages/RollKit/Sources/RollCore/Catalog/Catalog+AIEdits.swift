import Foundation
import GRDB

/// The order of photos in a grid. An AI edit has the capture date of its original and stands directly after it, in the
/// order the edits were made, whichever way the time runs.
public enum AssetOrder: Sendable, Hashable {
    case newestFirst, oldestFirst

    /// The terms of an ORDER BY for the `asset` table (or its alias `table`).
    public func sql(_ table: String = "asset") -> String {
        let direction = self == .newestFirst ? "DESC" : "ASC"
        return "\(table).captureDate \(direction), COALESCE(\(table).aiSourceID, \(table).id) \(direction), \(table).id"
    }
}

extension Asset {
    /// AI made this photo from another one of the library (`aiSourceID`).
    public var isAIEdit: Bool { aiPrompt != nil }
}

// MARK: - Favourites

extension Catalog {
    /// Marks photos and videos as favourites, or takes the mark away. Returns the ids that changed.
    @discardableResult
    public func setFavourite(ids: [Int64], isFavourite: Bool) throws -> [Int64] {
        try database.write { db in
            try Set(ids).sorted().filter { id in
                try db.execute(
                    sql: "UPDATE asset SET isFavourite = ? WHERE id = ? AND isFavourite <> ?",
                    arguments: [isFavourite, id, isFavourite])
                return db.changesCount > 0
            }
        }
    }
}

// MARK: - AI edits

extension Catalog {
    /// The photo that an AI edit was made from; every other asset is its own original.
    public func original(of id: Int64) throws -> Asset {
        try database.read { db in try Self.original(db, of: id) }
    }

    /// The original and its AI edits, in the order they were made, without the deleted ones. `id` is the original or any
    /// of its AI edits. A photo without AI edits is alone in its family.
    public func family(of id: Int64) throws -> [Asset] {
        try database.read { db in
            let originalID = try Self.original(db, of: id).id
            return try Asset.fetchAll(db, sql: """
                SELECT asset.* FROM asset WHERE (asset.id = ? OR asset.aiSourceID = ?) AND \(SearchIndex.notDeletedSQL)
                ORDER BY asset.aiSourceID IS NOT NULL, asset.id
                """, arguments: [originalID, originalID])
        }
    }

    /// The number of the next AI edit of an original. Deleted ones count, so no name comes back.
    public func nextAIEditNumber(originalID: Int64) throws -> Int {
        try database.read { db in
            1 + (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM asset WHERE aiSourceID = ?", arguments: [originalID]) ?? 0)
        }
    }

    /// Inserts an AI edit of `sourceID`, held: its backup starts with `releaseAIEdits`. `asset` says what is true for its
    /// own file (hash, name, sizes, path) and has the `aiPrompt`. The rest comes from the original: the capture date and
    /// time zone, the camera and its settings, the place, and the people.
    public func insertAIEdit(
        _ asset: Asset, of sourceID: Int64, subjects: [(label: String, confidence: Double)]
    ) throws -> Asset {
        try database.write { db in
            let original = try Self.original(db, of: sourceID)
            var record = asset
            record.aiPrompt = asset.aiPrompt ?? ""
            // An AI edit whose original has no row any more is the start of nothing: no edit points at it.
            record.aiSourceID = original.isAIEdit ? nil : original.id
            record.aiHeld = true
            record.captureDate = original.captureDate
            record.timeZoneOffsetSeconds = original.timeZoneOffsetSeconds
            record.cameraModel = original.cameraModel
            record.cameraSerial = original.cameraSerial
            record.lensModel = original.lensModel
            record.focalLength = original.focalLength
            record.aperture = original.aperture
            record.shutterSeconds = original.shutterSeconds
            record.iso = original.iso
            record.place = original.place
            try record.insert(db)
            guard let id = record.id else { throw CatalogError.notFound("inserted asset") }
            // Exactly the stored text: the order of the grid compares the two.
            try db.execute(
                sql: "UPDATE asset SET captureDate = (SELECT captureDate FROM asset WHERE id = ?) WHERE id = ?",
                arguments: [original.id, id])
            for subject in subjects {
                try db.execute(sql: """
                    INSERT INTO assetSubject (assetID, label, confidence) VALUES (?, ?, ?)
                    ON CONFLICT(assetID, label) DO UPDATE SET confidence = MAX(confidence, excluded.confidence)
                    """, arguments: [id, subject.label, subject.confidence])
            }
            // The people of the original. A purged original has none any more: those of the edit it was made from.
            try db.execute(sql: """
                INSERT OR IGNORE INTO assetPerson (assetID, personID)
                SELECT ?, personID FROM assetPerson WHERE assetID IN (?, ?)
                """, arguments: [id, original.id, sourceID])
            try SearchIndex.reindex(db, assetIDs: [id])
            return try Self.fetchAsset(db, id: id)
        }
    }

    /// Ends the hold of AI edits: from now on they get upload jobs like every photo. Of `ids`, or (nil) of all that were
    /// made at or before `madeBefore`. One in Recently Deleted stays held; its restore releases it. Returns the released ids.
    @discardableResult
    public func releaseAIEdits(ids: [Int64]?, madeBefore: Date = .distantFuture) throws -> [Int64] {
        try database.write { db in
            let held = try Row.fetchAll(db, sql: """
                SELECT id, importedAt FROM asset WHERE aiHeld = 1 AND \(SearchIndex.notDeletedSQL) ORDER BY id
                """)
            let wanted = ids.map(Set.init)
            let released: [Int64] = held.compactMap { row in
                let id: Int64 = row["id"]
                if let wanted { return wanted.contains(id) ? id : nil }
                return (row["importedAt"] as Date) <= madeBefore ? id : nil
            }
            for id in released {
                try db.execute(sql: "UPDATE asset SET aiHeld = 0 WHERE id = ?", arguments: [id])
            }
            return released
        }
    }

    static func original(_ db: Database, of id: Int64) throws -> Asset {
        let asset = try fetchAsset(db, id: id)
        guard let sourceID = asset.aiSourceID else { return asset }
        return try fetchAsset(db, id: sourceID)
    }

    /// Gives the AI edits of these assets the people of their original again. The edits of a purged original keep theirs.
    /// Returns the ids of the edits.
    static func copyPeopleToAIEdits(_ db: Database, of assetIDs: [Int64]) throws -> [Int64] {
        let marks = Array(repeating: "?", count: assetIDs.count).joined(separator: ", ")
        let edits = try Int64.fetchAll(db, sql: """
            SELECT edit.id FROM asset edit JOIN asset original ON original.id = edit.aiSourceID
            WHERE edit.aiSourceID IN (\(marks)) AND original.purgedAt IS NULL
            """, arguments: StatementArguments(assetIDs))
        for id in edits {
            try db.execute(sql: "DELETE FROM assetPerson WHERE assetID = ?", arguments: [id])
            try db.execute(sql: """
                INSERT INTO assetPerson (assetID, personID)
                SELECT ?, personID FROM assetPerson WHERE assetID = (SELECT aiSourceID FROM asset WHERE id = ?)
                """, arguments: [id, id])
        }
        return edits
    }
}
