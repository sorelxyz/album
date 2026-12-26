import Foundation
import GRDB

public enum CatalogError: Error, Equatable, Sendable {
    /// No row exists with this description (for example `"person 7"`).
    case notFound(String)
    /// A collection name is empty after trimming white space.
    case invalidName
}

/// The library catalog: assets, subjects, collections, people, card files and upload jobs.
/// Only the engine writes; the app opens the same file with `openReadOnly`.
public final class Catalog: Sendable {
    /// A `DatabasePool` for files (read-only for `openReadOnly`), a `DatabaseQueue` in memory.
    public let database: any DatabaseWriter

    /// Opens or creates the catalog at `path` in WAL mode with `synchronous=FULL` and
    /// `fullfsync=ON`, and runs the migrations.
    ///
    /// `beforeMigration` gets a catalog of an older version, as it is, before any migration changes it. When it throws,
    /// no migration runs and the error is thrown. It is not called for a new file or one that is up to date.
    public init(path: URL, beforeMigration: ((Catalog) throws -> Void)? = nil) throws {
        try FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.journalMode = .wal
        configuration.busyMode = .timeout(Self.busyTimeout)
        configuration.prepareDatabase { db in
            try db.execute(sql: Self.durabilityPragmas)
        }
        let pool = try DatabasePool(path: path.path, configuration: configuration)
        // DatabasePool.init enables WAL on the writer after prepareDatabase, and GRDB's WAL
        // set-up runs `PRAGMA synchronous = NORMAL`. Set FULL again on the writer, which makes
        // every commit, so a committed catalog row survives power loss.
        try pool.barrierWriteWithoutTransaction { db in
            try db.execute(sql: Self.durabilityPragmas)
        }
        if let beforeMigration, try pool.read({ db in
            try !Migrations.migrator.appliedMigrations(db).isEmpty && !Migrations.migrator.hasCompletedMigrations(db)
        }) {
            try beforeMigration(Catalog(database: pool))
        }
        try Migrations.migrator.migrate(pool)
        database = pool
    }

    static let durabilityPragmas = "PRAGMA synchronous = FULL; PRAGMA fullfsync = ON"

    /// Seconds a connection waits for a lock that another connection holds, before "database is locked".
    /// The engine (in RollHelper) and the app open the catalog at the same time; without a wait the first
    /// one to start can fail while the other sets up WAL.
    public static let busyTimeout: TimeInterval = 5

    private init(database: any DatabaseWriter) {
        self.database = database
    }

    /// An empty catalog in memory, for tests and previews.
    public static func inMemory() throws -> Catalog {
        let queue = try DatabaseQueue()
        try Migrations.migrator.migrate(queue)
        return Catalog(database: queue)
    }

    /// Opens an existing catalog (the live file or a snapshot) with a read-only connection.
    /// Every write throws.
    public static func openReadOnly(path: URL) throws -> Catalog {
        var configuration = Configuration()
        configuration.readonly = true
        configuration.busyMode = .timeout(busyTimeout)
        return Catalog(database: try DatabasePool(path: path.path, configuration: configuration))
    }

    /// True when `path` is a catalog that no engine has open and that stands alone, without its `-shm` file (it came back
    /// from a copy, for example). SQLite does not open such a file for a reader ("unable to open database file") until the
    /// engine opens it.
    public static func isAtRest(path: URL) -> Bool {
        guard let file = try? FileHandle(forReadingFrom: path) else { return false }
        defer { try? file.close() }
        // The 16 bytes of the name, the page size, and the two version bytes: 2 is the WAL mode.
        guard let header = try? file.read(upToCount: 20), header.count == 20,
              header.starts(with: Data("SQLite format 3\0".utf8)), header[18] == 2, header[19] == 2
        else { return false }
        return !FileManager.default.fileExists(atPath: path.path + "-shm")
    }

    /// False while the file still has the tables of an older version: the engine migrates it at its next start, and a
    /// read-only reader waits for that. A file of a newer version is up to date.
    public func isUpToDate() throws -> Bool {
        try database.read { db in try Migrations.migrator.hasCompletedMigrations(db) }
    }

    /// The newest version of the tables that this code knows (the name of its last migration).
    public static var schemaVersion: String { Migrations.migrator.migrations.last ?? "" }

    // MARK: - Assets

    /// Inserts a new asset with its subjects and collections. Throws when an asset with the
    /// same `contentHash` or `remoteID` exists. Returns the stored asset with its `id`.
    public func insertAsset(
        _ asset: Asset,
        subjects: [(label: String, confidence: Double)],
        collections: [String]
    ) throws -> Asset {
        // Keep the highest confidence when a label repeats.
        var bestConfidence: [String: Double] = [:]
        for subject in subjects {
            bestConfidence[subject.label] = max(bestConfidence[subject.label] ?? 0, subject.confidence)
        }
        return try database.write { db in
            var record = asset
            try record.insert(db)
            guard let id = record.id else { throw CatalogError.notFound("inserted asset") }
            for (label, confidence) in bestConfidence {
                try db.execute(
                    sql: "INSERT INTO assetSubject (assetID, label, confidence) VALUES (?, ?, ?)",
                    arguments: [id, label, confidence])
            }
            let now = Date()
            for name in collections {
                let collectionID = try Self.collectionID(db, named: name, now: now)
                try Self.link(db, assetID: id, collectionID: collectionID, now: now)
            }
            try SearchIndex.reindex(db, assetIDs: [id])
            return try Self.fetchAsset(db, id: id)
        }
    }

    public func asset(id: Int64) throws -> Asset? {
        try database.read { db in try Asset.fetchOne(db, key: id) }
    }

    public func asset(contentHash: String) throws -> Asset? {
        try database.read { db in
            try Asset.filter(Column("contentHash") == contentHash).fetchOne(db)
        }
    }

    /// Subject labels of an asset, highest confidence first.
    public func subjects(assetID: Int64) throws -> [String] {
        try database.read { db in
            try String.fetchAll(db, sql: """
                SELECT label FROM assetSubject WHERE assetID = ? ORDER BY confidence DESC, label
                """, arguments: [assetID])
        }
    }

    /// Records where the local original is and whether it was verified.
    public func markLocal(assetID: Int64, path: String?, verified: Bool) throws {
        try database.write { db in
            try db.execute(
                sql: "UPDATE asset SET localPath = ?, localVerified = ? WHERE id = ?",
                arguments: [path, verified, assetID])
            if db.changesCount == 0 { throw CatalogError.notFound("asset \(assetID)") }
        }
    }

    static func fetchAsset(_ db: Database, id: Int64) throws -> Asset {
        guard let asset = try Asset.fetchOne(db, key: id) else { throw CatalogError.notFound("asset \(id)") }
        return asset
    }

    // MARK: - Collections

    /// Adds assets to a collection and creates the collection when it is missing. Names match
    /// without regard to case. Adding an asset twice has no effect.
    public func addAssets(_ ids: [Int64], toCollection name: String) throws {
        try database.write { db in
            let now = Date()
            let collectionID = try Self.collectionID(db, named: name, now: now)
            for id in ids {
                try Self.link(db, assetID: id, collectionID: collectionID, now: now)
            }
            try SearchIndex.reindex(db, assetIDs: ids)
        }
    }

    /// Takes assets out of a collection (the assets stay in the library). With `deletingIfEmpty`, a collection that
    /// holds nothing afterwards is deleted too: the undo of an add that made it. A name without a collection does nothing.
    public func removeAssets(_ ids: [Int64], fromCollection rawName: String, deletingIfEmpty: Bool = false) throws {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        try database.write { db in
            guard let collectionID = try Int64.fetchOne(
                db, sql: "SELECT id FROM collection WHERE name = ?", arguments: [name])
            else { return }
            for id in ids {
                try db.execute(
                    sql: "DELETE FROM assetCollection WHERE assetID = ? AND collectionID = ?", arguments: [id, collectionID])
            }
            if deletingIfEmpty {
                try db.execute(sql: """
                    DELETE FROM collection WHERE id = ?
                      AND NOT EXISTS (SELECT 1 FROM assetCollection WHERE collectionID = collection.id)
                    """, arguments: [collectionID])
            }
            try SearchIndex.reindex(db, assetIDs: ids)
        }
    }

    /// Names of the collections that hold an asset, in name order.
    public func collections(assetID: Int64) throws -> [String] {
        try database.read { db in
            try String.fetchAll(db, sql: """
                SELECT c.name FROM collection c
                JOIN assetCollection ac ON ac.collectionID = c.id
                WHERE ac.assetID = ?
                ORDER BY c.name
                """, arguments: [assetID])
        }
    }

    /// Every collection, newest `lastDate` first.
    public func collections() throws -> [CollectionSummary] {
        try database.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.id, c.name, c.createdAt,
                       COUNT(a.id) AS count,
                       MIN(a.captureDate) AS firstDate,
                       MAX(a.captureDate) AS lastDate
                FROM collection c
                LEFT JOIN assetCollection ac ON ac.collectionID = c.id
                LEFT JOIN asset a ON a.id = ac.assetID AND a.deletedAt IS NULL
                GROUP BY c.id
                ORDER BY COALESCE(MAX(a.captureDate), c.createdAt) DESC, c.name
                """)
            let coverRows = try Row.fetchAll(db, sql: """
                SELECT collectionID, assetID FROM (
                    SELECT ac.collectionID, a.id AS assetID,
                           ROW_NUMBER() OVER (
                               PARTITION BY ac.collectionID ORDER BY \(AssetOrder.newestFirst.sql("a"))
                           ) AS position
                    FROM assetCollection ac JOIN asset a ON a.id = ac.assetID
                    WHERE a.deletedAt IS NULL
                )
                WHERE position <= ?
                ORDER BY collectionID, position
                """, arguments: [Self.coverCount])
            var covers: [Int64: [Int64]] = [:]
            for row in coverRows {
                covers[row["collectionID"], default: []].append(row["assetID"])
            }
            return rows.map { row in
                let id: Int64 = row["id"]
                let createdAt: Date = row["createdAt"]
                return CollectionSummary(
                    id: id,
                    name: row["name"],
                    count: row["count"],
                    coverAssetIDs: covers[id] ?? [],
                    firstDate: row["firstDate"] ?? createdAt,
                    lastDate: row["lastDate"] ?? createdAt)
            }
        }
    }

    /// The number of cover assets in a `CollectionSummary`.
    static let coverCount = 4

    static func collectionID(_ db: Database, named rawName: String, now: Date) throws -> Int64 {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw CatalogError.invalidName }
        if let id = try Int64.fetchOne(db, sql: "SELECT id FROM collection WHERE name = ?", arguments: [name]) {
            return id
        }
        try db.execute(sql: "INSERT INTO collection (name, createdAt) VALUES (?, ?)", arguments: [name, now])
        return db.lastInsertedRowID
    }

    private static func link(_ db: Database, assetID: Int64, collectionID: Int64, now: Date) throws {
        // OR IGNORE skips an existing pair; foreign key errors still throw.
        try db.execute(sql: """
            INSERT OR IGNORE INTO assetCollection (assetID, collectionID, addedAt) VALUES (?, ?, ?)
            """, arguments: [assetID, collectionID, now])
    }

    // MARK: - People

    /// Every person, most assets first.
    public func people() throws -> [PersonSummary] {
        try database.read { db in try Self.fetchPeople(db, assetID: nil) }
    }

    /// The people in an asset, most assets first.
    public func people(assetID: Int64) throws -> [PersonSummary] {
        try database.read { db in try Self.fetchPeople(db, assetID: assetID) }
    }

    /// Sets the name of a person. An empty name clears it.
    public func renamePerson(id: Int64, name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        try database.write { db in
            try db.execute(
                sql: "UPDATE person SET name = ? WHERE id = ?",
                arguments: [trimmed.isEmpty ? nil : trimmed, id])
            if db.changesCount == 0 { throw CatalogError.notFound("person \(id)") }
            let assetIDs = try Int64.fetchAll(
                db, sql: "SELECT assetID FROM assetPerson WHERE personID = ?", arguments: [id])
            try SearchIndex.reindex(db, assetIDs: assetIDs)
        }
    }

    /// Creates a person linked to assets. Face recognition (a later milestone) is the
    /// intended caller; tests use it now.
    func insertPerson(name: String?, assetIDs: [Int64]) throws -> Int64 {
        try database.write { db in
            try db.execute(
                sql: "INSERT INTO person (name, createdAt) VALUES (?, ?)", arguments: [name, Date()])
            let personID = db.lastInsertedRowID
            for assetID in assetIDs {
                try db.execute(
                    sql: "INSERT OR IGNORE INTO assetPerson (assetID, personID) VALUES (?, ?)",
                    arguments: [assetID, personID])
            }
            try SearchIndex.reindex(db, assetIDs: assetIDs)
            return personID
        }
    }

    /// The people the user hid, with the same rules and order as `people()` ("Show hidden people").
    public func hiddenPeople() throws -> [PersonSummary] {
        try database.read { db in try Self.fetchPeople(db, assetID: nil, hidden: true) }
    }

    /// Hidden people and people with fewer than `minimumFacesToShow` faces are left out (people
    /// without any face, made before face recognition, are listed). The People list (no `assetID`) also leaves
    /// out people with no photo outside Recently Deleted. The cover asset is the one with
    /// the person's best face, else the newest.
    private static func fetchPeople(_ db: Database, assetID: Int64?, hidden: Bool = false) throws -> [PersonSummary] {
        let filter = assetID == nil
            ? ""
            : "AND p.id IN (SELECT personID FROM assetPerson WHERE assetID = :assetID)"
        var arguments: StatementArguments = ["fewest": minimumFacesToShow - 1, "hidden": hidden]
        if let assetID { arguments += ["assetID": assetID] }
        let rows = try Row.fetchAll(db, sql: """
            SELECT p.id, p.name, COUNT(live.id) AS count,
                   (SELECT f.id FROM face f JOIN asset a ON a.id = f.assetID
                    WHERE f.id = p.coverFaceID AND a.deletedAt IS NULL) AS coverFaceID,
                   COALESCE(
                       (SELECT f.assetID FROM face f JOIN asset a ON a.id = f.assetID
                        WHERE f.id = p.coverFaceID AND a.deletedAt IS NULL),
                       (SELECT a.id FROM asset a JOIN assetPerson x ON x.assetID = a.id
                        WHERE x.personID = p.id AND a.deletedAt IS NULL
                        ORDER BY \(AssetOrder.newestFirst.sql("a")) LIMIT 1)) AS coverAssetID
            FROM person p
            LEFT JOIN assetPerson ap ON ap.personID = p.id
            LEFT JOIN asset live ON live.id = ap.assetID AND live.deletedAt IS NULL
            WHERE p.hidden = :hidden
              AND (SELECT COUNT(*) FROM face f WHERE f.personID = p.id) NOT BETWEEN 1 AND :fewest
              \(filter)
            GROUP BY p.id
            \(assetID == nil ? "HAVING COUNT(live.id) > 0" : "")
            ORDER BY count DESC, p.name IS NULL, p.name COLLATE NOCASE, p.id
            """, arguments: arguments)
        return rows.map {
            PersonSummary(
                id: $0["id"], name: $0["name"], count: $0["count"], coverAssetID: $0["coverAssetID"],
                coverFaceID: $0["coverFaceID"])
        }
    }

    // MARK: - Card files

    public func cardFile(cameraSerial: String, quickKey: String) throws -> CardFile? {
        try database.read { db in
            try CardFile
                .filter(Column("cameraSerial") == cameraSerial && Column("quickKey") == quickKey)
                .fetchOne(db)
        }
    }

    /// Inserts the card file, or updates the row with the same `cameraSerial` + `quickKey`.
    /// An update keeps the stored `id` and `firstSeenAt`, and keeps the stored `contentHash`
    /// and `assetID` when the new value is nil.
    public func upsertCardFile(_ f: CardFile) throws -> CardFile {
        try database.write { db in
            var record = f
            if let existing = try CardFile
                .filter(Column("cameraSerial") == f.cameraSerial && Column("quickKey") == f.quickKey)
                .fetchOne(db)
            {
                record.id = existing.id
                record.firstSeenAt = existing.firstSeenAt
                record.contentHash = f.contentHash ?? existing.contentHash
                record.assetID = f.assetID ?? existing.assetID
                try record.update(db)
            } else {
                record.id = nil
                try record.insert(db)
            }
            guard let id = record.id, let stored = try CardFile.fetchOne(db, key: id) else {
                throw CatalogError.notFound("card file \(f.quickKey)")
            }
            return stored
        }
    }

    // MARK: - Upload jobs

    /// Adds a job. When a job with the same `destinationID` + `remoteKey` exists, returns that
    /// job unchanged.
    public func enqueue(_ job: UploadJob) throws -> UploadJob {
        try database.write { db in
            if let existing = try UploadJob
                .filter(Column("destinationID") == job.destinationID && Column("remoteKey") == job.remoteKey)
                .fetchOne(db)
            {
                return existing
            }
            var record = job
            record.id = nil
            try record.insert(db)
            guard let id = record.id, let stored = try UploadJob.fetchOne(db, key: id) else {
                throw CatalogError.notFound("upload job \(job.remoteKey)")
            }
            return stored
        }
    }

    /// Jobs for a destination that are not `verified` and whose `nextAttemptAt` is nil or not
    /// after `now`, in the order they were enqueued, but the objects that belong to no photo (keys, library
    /// information, catalog copies) first: they are small, and a recovery starts with them. Editing copies come last: an
    /// original is more urgent than any of them. Jobs of deleted assets (Recently Deleted or purged) are never due.
    /// `maxBytes` leaves out larger files.
    public func dueJobs(destinationID: String, now: Date, limit: Int, maxBytes: Int64? = nil) throws -> [UploadJob] {
        let open: [UploadStatus] = [.pending, .uploading, .uploaded, .failed]
        return try database.read { db in
            try UploadJob
                .filter(Column("destinationID") == destinationID)
                .filter(open.map(\.rawValue).contains(Column("status")))
                .filter(sql: "assetID IS NULL OR assetID NOT IN (SELECT id FROM asset WHERE deletedAt IS NOT NULL)")
                .filter(Column("nextAttemptAt") == nil || Column("nextAttemptAt") <= now)
                .filter(maxBytes.map { Column("byteCount") <= $0 } ?? true.databaseValue)
                .order(sql: "assetID IS NOT NULL, role = 'editing', id")
                .limit(limit)
                .fetchAll(db)
        }
    }

    /// Saves every field of an existing job. Throws when the job does not exist.
    public func update(_ job: UploadJob) throws {
        try database.write { db in try job.update(db) }
    }

    public func jobs(assetID: Int64) throws -> [UploadJob] {
        try database.read { db in
            try UploadJob.filter(Column("assetID") == assetID).order(Column("id")).fetchAll(db)
        }
    }

    /// True when the local copy is verified, or the original left this Mac, and every destination has a `verified` job
    /// for both the original and the sidecar. An empty destination list is never backed up.
    public func isFullyBackedUp(assetID: Int64, destinationIDs: [String]) throws -> Bool {
        guard let backedUp = Self.fullyBackedUpCondition(destinationIDs: destinationIDs) else { return false }
        return try database.read { db in
            var arguments: StatementArguments = [assetID]
            arguments += backedUp.arguments
            return try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM asset WHERE id = ? AND \(backedUp.sql))
                """, arguments: arguments) ?? false
        }
    }

    /// The roles that must be verified on every destination before an asset is backed up.
    static let backupRoles: [ObjectRole] = [.original, .sidecar]

    /// A condition on the `asset` table that is true when the asset is fully backed up on
    /// every destination. Nil for an empty destination list.
    public static func fullyBackedUpCondition(destinationIDs: [String]) -> (sql: String, arguments: StatementArguments)? {
        let destinations = Array(Set(destinationIDs)).sorted()
        guard !destinations.isEmpty else { return nil }
        let roles = backupRoles.map(\.rawValue)
        let destinationMarks = Array(repeating: "?", count: destinations.count).joined(separator: ", ")
        let roleMarks = Array(repeating: "?", count: roles.count).joined(separator: ", ")
        // The role is the last part of each key and never holds "|", so keys are unique.
        let sql = """
            (asset.localVerified = 1 OR asset.localPath IS NULL) AND (
                SELECT COUNT(DISTINCT j.destinationID || '|' || j.role) FROM uploadJob j
                WHERE j.assetID = asset.id AND j.status = ?
                  AND j.role IN (\(roleMarks)) AND j.destinationID IN (\(destinationMarks))
            ) = ?
            """
        var arguments: StatementArguments = [UploadStatus.verified.rawValue]
        arguments += StatementArguments(roles)
        arguments += StatementArguments(destinations)
        arguments += [destinations.count * roles.count]
        return (sql, arguments)
    }
}
