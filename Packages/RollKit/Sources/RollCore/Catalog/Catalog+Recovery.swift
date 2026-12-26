import Foundation
import GRDB

/// Why a file is not a catalog copy that this version can use.
public enum CatalogCopyError: Error, Equatable, Sendable {
    case damaged
    /// A newer version of Album made it.
    case newerVersion
}

// MARK: - Recovery

extension Catalog {
    /// The asset has no original yet: a recovery has not brought it back, or it waits for its file.
    static let notWaitingForRecoverySQL =
        "id NOT IN (SELECT assetID FROM recoveryItem WHERE state IN ('fill', 'waiting'))"

    /// Opens a catalog copy that nobody else uses: checks the file and its version, then runs the migrations in it.
    public static func openCopy(path: URL) throws -> Catalog {
        do {
            let queue = try DatabaseQueue(path: path.path)
            defer { try? queue.close() }
            try queue.read { db in
                guard try String.fetchAll(db, sql: "PRAGMA integrity_check") == ["ok"] else { throw CatalogCopyError.damaged }
                if try Migrations.migrator.hasBeenSuperseded(db) { throw CatalogCopyError.newerVersion }
                guard try !Migrations.migrator.appliedMigrations(db).isEmpty, try db.tableExists("asset") else {
                    throw CatalogCopyError.damaged
                }
            }
        } catch let error as CatalogCopyError {
            throw error
        } catch {
            throw CatalogCopyError.damaged
        }
        return try Catalog(path: path)
    }

    /// Ends every connection. Only for a copy that this process opened for itself.
    public func close() throws {
        try database.close()
    }

    /// Replaces everything in this catalog by the content of the catalog at `file`, in one transaction: a reader sees the
    /// content from before or the new content, also after a crash. Both have the schema of this version.
    public func replaceContent(withCatalogAt file: URL) throws {
        try database.barrierWriteWithoutTransaction { db in
            try db.execute(sql: "ATTACH DATABASE ? AS prepared", arguments: [file.path])
            defer { try? db.execute(sql: "DETACH DATABASE prepared") }
            // The tables refer to each other. The check at the end replaces the check of every row.
            try db.execute(sql: "PRAGMA foreign_keys = OFF")
            defer { try? db.execute(sql: "PRAGMA foreign_keys = ON") }
            try db.inTransaction(.immediate) {
                let versions = "SELECT identifier FROM %@.grdb_migrations ORDER BY identifier"
                guard try String.fetchAll(db, sql: String(format: versions, "main"))
                        == String.fetchAll(db, sql: String(format: versions, "prepared"))
                else { throw CatalogCopyError.newerVersion }
                let tables = try String.fetchAll(db, sql: """
                    SELECT name FROM main.sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
                      AND name NOT LIKE 'assetSearch%' AND name <> 'grdb_migrations'
                    """)
                for table in tables {
                    // Named columns: a migrated file can have them in another order.
                    let columns = try Row.fetchAll(db, sql: "PRAGMA main.table_info(\"\(table)\")")
                        .map { "\"\($0["name"] as String)\"" }.joined(separator: ", ")
                    try db.execute(sql: "DELETE FROM main.\"\(table)\"")
                    try db.execute(sql: """
                        INSERT INTO main."\(table)" (\(columns)) SELECT \(columns) FROM prepared."\(table)"
                        """)
                }
                // The highest ids too: an id of a removed row never comes back for another photo.
                try db.execute(sql: "DELETE FROM main.sqlite_sequence")
                try db.execute(sql: "INSERT INTO main.sqlite_sequence (name, seq) SELECT name, seq FROM prepared.sqlite_sequence")
                try SearchIndex.rebuild(db)
                guard try Row.fetchAll(db, sql: "PRAGMA main.foreign_key_check").isEmpty else {
                    throw CatalogCopyError.damaged
                }
                return .commit
            }
        }
    }

    // MARK: - The library row

    public func libraryRow() throws -> LibraryRow? {
        try database.read { db in try LibraryRow.fetchOne(db) }
    }

    public func saveLibraryRow(_ row: LibraryRow) throws {
        try database.write { db in try row.save(db) }
    }

    /// Changes the library row. Does nothing without one.
    public func changeLibraryRow(_ change: (inout LibraryRow) -> Void) throws {
        try database.write { db in
            guard var row = try LibraryRow.fetchOne(db) else { return }
            change(&row)
            try row.update(db)
        }
    }

    /// True when the catalog knows a photo or video, in any state.
    public func hasAssets() throws -> Bool {
        try database.read { db in try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM asset)") ?? false }
    }

    // MARK: - Photos of a recovery

    public func recoveryItem(assetID: Int64) throws -> RecoveryItem? {
        try database.read { db in try RecoveryItem.fetchOne(db, key: assetID) }
    }

    public func saveRecoveryItem(_ item: RecoveryItem) throws {
        try database.write { db in try item.save(db) }
    }

    /// Something is left to do for a row `item`.
    private static let openSQL = "(item.state IN ('fill', 'check') OR item.needsCheck)"

    /// The photo can have its picture from an editing copy in a cloud (two tries).
    private static let canHaveCopySQL = """
        ((item.state = 'fill' OR (item.state = 'waiting' AND item.needsCheck)) AND item.hasCopy = 0 AND item.attempts < 2
         AND asset.kind = 'photo' AND EXISTS (SELECT 1 FROM uploadJob job WHERE job.assetID = asset.id AND job.role = 'editing'
                                                AND job.status IN ('verified', 'unchecked')))
        """

    /// Photos to bring back or to check, that are due: those the user asked for first. Then every picture, those that come from
    /// an editing copy before those that need the original; then the originals of the photos that have their picture; the checks
    /// last. In each group the newest come first, and those in Recently Deleted last.
    public func dueRecoveryItems(now: Date, limit: Int) throws -> [RecoveryItem] {
        try database.read { db in
            try RecoveryItem.fetchAll(db, sql: """
                SELECT item.* FROM recoveryItem item JOIN asset ON asset.id = item.assetID
                WHERE \(Self.openSQL) AND asset.purgedAt IS NULL
                  AND (item.nextAttemptAt IS NULL OR item.nextAttemptAt <= ?)
                ORDER BY CASE WHEN item.state = 'fill' AND item.wantedAt IS NOT NULL THEN 0
                              WHEN \(Self.canHaveCopySQL) THEN 1
                              WHEN item.state <> 'fill' THEN 4
                              WHEN item.localCandidate IS NULL AND (item.keepsThumbnails OR item.hasCopy) THEN 3
                              ELSE 2 END,
                         item.wantedAt DESC, asset.deletedAt IS NOT NULL,
                         \(AssetOrder.newestFirst.sql())
                LIMIT ?
                """, arguments: [now, limit])
        }
    }

    public struct RecoveryCounts: Sendable, Equatable {
        /// The photos that a recovery brings back, how many of them have their picture again, and for how many something is
        /// left to do. `needsSpace` of the open ones wait for more room on this Mac.
        public var total = 0, done = 0, open = 0, needsSpace = 0
        /// The photos of the library that wait for their file.
        public var waiting: [RecoveryItem.Reason: Int] = [:]

        public init() {}
    }

    public func recoveryCounts() throws -> RecoveryCounts {
        try database.read { db in
            var counts = RecoveryCounts()
            let rows = try Row.fetchAll(db, sql: """
                SELECT item.state = 'waiting' AS waits, item.reason AS reason, COUNT(*) AS total,
                       SUM(item.state <> 'fill' OR item.keepsThumbnails OR item.hasCopy) AS done, SUM(\(Self.openSQL)) AS open,
                       SUM(\(Self.openSQL) AND item.needsSpace) AS needsSpace, SUM(\(SearchIndex.notDeletedSQL)) AS shown
                FROM recoveryItem item CROSS JOIN asset ON asset.id = item.assetID
                WHERE asset.purgedAt IS NULL GROUP BY 1, 2
                """)
            for row in rows {
                counts.open += row["open"]
                counts.needsSpace += row["needsSpace"]
                if row["waits"] {
                    let reason = (row["reason"] as String?).flatMap(RecoveryItem.Reason.init) ?? .missing
                    counts.waiting[reason, default: 0] += row["shown"]
                } else {
                    counts.total += row["total"]
                    counts.done += row["done"]
                }
            }
            return counts
        }
    }

    /// No original has room to stay now: those that wait for it, and have their picture, are all tried again at `date`.
    public func postponeRecoveryItemsThatNeedSpace(until date: Date) throws {
        try database.write { db in
            try db.execute(sql: """
                UPDATE recoveryItem SET nextAttemptAt = ? WHERE needsSpace AND state = 'fill' AND (keepsThumbnails OR hasCopy)
                """, arguments: [date])
        }
    }

    /// Nothing can be downloaded now: every photo that needs a download waits for space, until `date`. That is one without its
    /// original, one that can have its picture from an editing copy, and one whose original must be read for its checksum.
    public func postponeRecoveryDownloads(until date: Date) throws {
        try database.write { db in
            try db.execute(sql: """
                UPDATE recoveryItem SET needsSpace = 1, nextAttemptAt = ? WHERE assetID IN (
                    SELECT item.assetID FROM recoveryItem item JOIN asset ON asset.id = item.assetID
                    WHERE (item.state = 'fill' AND item.localCandidate IS NULL) OR \(Self.canHaveCopySQL)
                       OR (item.state = 'check' AND EXISTS (
                           SELECT 1 FROM uploadJob job WHERE job.assetID = item.assetID AND job.role = 'original'
                                                         AND job.status = 'unchecked' AND job.sha256Hex = '')))
                """, arguments: [date])
        }
    }

    /// Removes the finished rows when nothing is left to bring back or to check. Returns true when it removed any.
    @discardableResult
    public func clearFinishedRecovery() throws -> Bool {
        try database.write { db in
            try db.execute(sql: """
                DELETE FROM recoveryItem WHERE state = 'done' AND NOT EXISTS (
                    SELECT 1 FROM recoveryItem item JOIN asset ON asset.id = item.assetID
                    WHERE \(Self.openSQL) AND asset.purgedAt IS NULL)
                """)
            return db.changesCount > 0
        }
    }

    /// The photos of the library that wait for their file, newest first.
    public func waitingPhotos() throws -> [(asset: Asset, reason: RecoveryItem.Reason)] {
        try database.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT asset.*, item.reason AS waitingReason
                FROM recoveryItem item CROSS JOIN asset ON asset.id = item.assetID
                WHERE item.state = 'waiting' AND \(SearchIndex.notDeletedSQL)
                ORDER BY \(AssetOrder.newestFirst.sql())
                """)
            return try rows.map { row in
                (try Asset(row: row), (row["waitingReason"] as String?).flatMap(RecoveryItem.Reason.init) ?? .missing)
            }
        }
    }

    /// True when the photo waits for its file: an import of its content completes it.
    public func isWaitingForFile(assetID: Int64) throws -> Bool {
        try database.read { db in
            try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM recoveryItem WHERE assetID = ? AND state = 'waiting')",
                arguments: [assetID]) ?? false
        }
    }

    /// The original of a photo is on this Mac (again), at `path` with checked content. A photo that waited for its file
    /// does not wait any more; one that a recovery brings back is only left to check. Throws when `assetID` is a photo with
    /// other content by now: a recovery can put another catalog in place while a file is on its way.
    public func originalCameBack(assetID: Int64, contentHash: String, path: String) throws {
        try database.write { db in
            try db.execute(
                sql: "UPDATE asset SET localPath = ?, localVerified = 1 WHERE id = ? AND contentHash = ?",
                arguments: [path, assetID, contentHash])
            if db.changesCount == 0 { throw CatalogError.notFound("asset \(assetID)") }
            try db.execute(
                sql: """
                    UPDATE recoveryItem SET state = 'check', reason = NULL, localCandidate = NULL, needsCheck = 0, needsSpace = 0,
                        attempts = 0, nextAttemptAt = NULL, lastError = NULL
                    WHERE assetID = ? AND state IN ('fill', 'waiting')
                    """, arguments: [assetID])
            // Not `leavingOriginal`: a hidden file of a stopped removal can still be there.
            for table in ["damagedOriginal", "refusedRemoval"] {
                try db.execute(sql: "DELETE FROM \(table) WHERE assetID = ?", arguments: [assetID])
            }
        }
    }

    // MARK: - Putting photos in

    /// Everything that one look at the clouds changes, in one transaction. `photos` are new to this catalog; the rest
    /// belongs to photos that it has. An object name that is taken stays as it is.
    public func apply(_ changes: RecoveryChanges, now: Date) throws {
        try database.write { db in
            var changed = Set<Int64>()
            var sources: [(id: Int64, photo: RecoveredPhoto)] = []
            var groups: [(id: Int64, group: RecoveredPhoto.GroupByHand)] = []
            for photo in changes.photos {
                var asset = photo.asset
                asset.id = nil
                asset.aiSourceID = nil
                try asset.insert(db)
                guard let id = asset.id else { throw CatalogError.notFound("inserted asset") }
                for (label, confidence) in photo.subjects {
                    try db.execute(sql: """
                        INSERT INTO assetSubject (assetID, label, confidence) VALUES (?, ?, ?)
                        ON CONFLICT(assetID, label) DO UPDATE SET confidence = MAX(confidence, excluded.confidence)
                        """, arguments: [id, label, confidence])
                }
                try Self.add(photo.extras, to: id, in: db, now: now)
                if let group = photo.extras.group { groups.append((id, group)) }
                for job in photo.jobs { try Self.insert(job, assetID: id, in: db) }
                if var item = photo.item {
                    item.assetID = id
                    try item.insert(db)
                }
                if photo.aiSourceRemoteID != nil || photo.aiSourceHash != nil { sources.append((id, photo)) }
                changed.insert(id)
            }
            // After all of them are in: an AI edit can come before the photo that it was made from.
            for (id, photo) in sources {
                try db.execute(sql: """
                    UPDATE asset SET aiSourceID = (
                        SELECT COALESCE(source.aiSourceID, source.id) FROM asset source
                        WHERE (source.remoteID = ? OR source.contentHash = ?) AND source.id <> ?)
                    WHERE id = ?
                    """, arguments: [photo.aiSourceRemoteID, photo.aiSourceHash, id, id])
                // Like `insertAIEdit`: exactly the stored date of the original (the grid compares the two), and its people.
                try db.execute(sql: """
                    UPDATE asset SET captureDate = (SELECT captureDate FROM asset source WHERE source.id = asset.aiSourceID)
                    WHERE id = ? AND aiSourceID IS NOT NULL
                    """, arguments: [id])
                try db.execute(sql: """
                    INSERT OR IGNORE INTO assetPerson (assetID, personID)
                    SELECT ?, personID FROM assetPerson WHERE assetID = (SELECT aiSourceID FROM asset WHERE id = ?)
                    """, arguments: [id, id])
            }
            for (id, extras) in changes.extras {
                try Self.add(extras, to: id, in: db, now: now)
                if let group = extras.group { groups.append((id, group)) }
                changed.insert(id)
            }
            try Self.add(groups, in: db)
            for preset in changes.presets { try preset.insert(db, onConflict: .ignore) }
            for job in changes.newJobs { try Self.insert(job, assetID: job.assetID, in: db) }
            for job in changes.changedJobs { try job.update(db) }
            for item in changes.items { try item.save(db) }
            for id in changes.finishedItems {
                try db.execute(sql: "DELETE FROM recoveryItem WHERE assetID = ?", arguments: [id])
            }
            for id in changes.listedPlaces {
                try db.execute(sql: "DELETE FROM placeCheck WHERE destinationID = ?", arguments: [id])
            }
            try SearchIndex.reindex(db, assetIDs: changed)
        }
    }

    private static func insert(_ job: UploadJob, assetID: Int64?, in db: Database) throws {
        var record = job
        record.id = nil
        record.assetID = assetID
        try record.insert(db, onConflict: .ignore)
    }

    /// Collections, card files, the favourite mark, and the edit and the location when the photo has none.
    private static func add(_ extras: RecoveredPhoto.Extras, to id: Int64, in db: Database, now: Date) throws {
        for name in extras.collections where !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            try db.execute(sql: """
                INSERT OR IGNORE INTO assetCollection (assetID, collectionID, addedAt) VALUES (?, ?, ?)
                """, arguments: [id, collectionID(db, named: name, now: now), now])
        }
        for var file in extras.cardFiles {
            file.id = nil
            file.assetID = id
            let known = try CardFile
                .filter(Column("cameraSerial") == file.cameraSerial && Column("quickKey") == file.quickKey).fetchCount(db)
            if known == 0 { try file.insert(db) }
        }
        if extras.isFavourite {
            try db.execute(sql: "UPDATE asset SET isFavourite = 1 WHERE id = ?", arguments: [id])
        }
        if let place = extras.place {
            try db.execute(sql: "UPDATE asset SET place = ? WHERE id = ? AND place IS NULL", arguments: [place, id])
        }
        if let edit = extras.edit {
            try db.execute(sql: "INSERT OR IGNORE INTO edit (assetID, recipe, updatedAt) VALUES (?, ?, ?)", arguments: [
                id, edit.recipe, edit.updatedAt,
            ])
        }
    }

    /// The stored recipe of an asset, as it is in the catalog.
    public func storedEdit(assetID: Int64) throws -> RecoveredPhoto.StoredEdit? {
        try database.read { db in
            try Row.fetchOne(db, sql: "SELECT recipe, updatedAt FROM edit WHERE assetID = ?", arguments: [assetID])
                .map { RecoveredPhoto.StoredEdit(recipe: $0["recipe"], updatedAt: $0["updatedAt"]) }
        }
    }

    /// Every asset row, also deleted and purged ones.
    public func allAssets() throws -> [Asset] {
        try database.read { db in try Asset.order(Column("id")).fetchAll(db) }
    }

    /// Every recovery row, by asset.
    public func recoveryItems() throws -> [Int64: RecoveryItem] {
        try database.read { db in
            try RecoveryItem.fetchAll(db).reduce(into: [:]) { $0[$1.assetID] = $1 }
        }
    }

    /// Subjects with their confidence.
    public func subjectRows(assetID: Int64) throws -> [(label: String, confidence: Double)] {
        try database.read { db in
            try Row.fetchAll(db, sql: "SELECT label, confidence FROM assetSubject WHERE assetID = ?", arguments: [assetID])
                .map { ($0["label"], $0["confidence"]) }
        }
    }

    // MARK: - Places that are not listed yet

    public func placeChecks() throws -> Set<String> {
        try database.read { db in Set(try String.fetchAll(db, sql: "SELECT destinationID FROM placeCheck")) }
    }

    public func requestPlaceCheck(destinationID: String, now: Date) throws {
        try database.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO placeCheck (destinationID, requestedAt) VALUES (?, ?)",
                arguments: [destinationID, now])
        }
    }

    public func clearPlaceChecks() throws {
        try database.write { db in try db.execute(sql: "DELETE FROM placeCheck") }
    }
}
