import Foundation
// GRDB is a dependency of RollCore. RollEngine uses it here only: for reads that the Catalog API does
// not offer (aggregates and job lists), and for the job writes that must be one transaction
// (`enqueueAll`, `resetJobsForNewLocation`, `retireJob`, `updateUnlessRetired`). Every other write goes
// through Catalog.
// No row is ever deleted.
import GRDB
import RollCore

/// A job that waits for the user: it is never retried on its own (`nextAttemptAt` is far in the future).
let attentionDate = Date.distantFuture

/// The job's row was cancelled (its asset went to Recently Deleted) while it was being uploaded.
struct JobCancelledError: Error {}

extension UploadJob {
    var needsAttention: Bool {
        isOpen && (nextAttemptAt ?? .distantPast) >= attentionDate
    }

    /// Not verified, retired or cancelled, and not an object that a recovery found: the job still has work to do.
    var isOpen: Bool { status != .verified && status != .retired && status != .cancelled && status != .unchecked }
}

extension Catalog {
    func asset(remoteID: String) throws -> Asset? {
        try database.read { db in try Asset.filter(Column("remoteID") == remoteID).fetchOne(db) }
    }

    func allJobs() throws -> [UploadJob] {
        try database.read { db in try UploadJob.order(Column("id")).fetchAll(db) }
    }

    /// Jobs of a destination and role that are not retired.
    func jobs(destinationID: String, role: ObjectRole) throws -> [UploadJob] {
        try database.read { db in
            try UploadJob
                .filter(Column("destinationID") == destinationID && Column("role") == role.rawValue)
                .filter(Column("status") != UploadStatus.retired.rawValue)
                .order(Column("id"))
                .fetchAll(db)
        }
    }

    /// The number of jobs that reference `localFile` and are neither verified nor retired.
    func openJobCount(localFile: String) throws -> Int {
        try database.read { db in
            try UploadJob
                .filter(Column("localFile") == localFile)
                .filter(![UploadStatus.verified.rawValue, UploadStatus.retired.rawValue].contains(Column("status")))
                .fetchCount(db)
        }
    }

    /// Every job that references `localFile`.
    func jobs(localFile: String) throws -> [UploadJob] {
        try database.read { db in
            try UploadJob.filter(Column("localFile") == localFile).order(Column("id")).fetchAll(db)
        }
    }

    /// Ids of assets that may lack a complete pair on `destinationID`: an `original` or `sidecar` job (not
    /// retired) is missing, or a job there was retired. `StagingStore.stage` then checks pairs per remote id.
    /// A held AI edit gets no jobs yet, and a photo whose original a recovery still has to bring back neither.
    func assetIDsMissingJobs(destinationID: String) throws -> [Int64] {
        try database.read { db in
            try Int64.fetchAll(db, sql: """
                SELECT a.id FROM asset a
                WHERE a.deletedAt IS NULL AND a.aiHeld = 0
                  AND a.id NOT IN (SELECT assetID FROM recoveryItem WHERE state IN ('fill', 'waiting')) AND ((SELECT COUNT(DISTINCT j.role) FROM uploadJob j
                       WHERE j.assetID = a.id AND j.destinationID = ? AND j.role IN ('original', 'sidecar')
                         AND j.status != 'retired') < 2
                   OR EXISTS (SELECT 1 FROM uploadJob r
                              WHERE r.assetID = a.id AND r.destinationID = ? AND r.status = 'retired'
                                AND r.role IN ('original', 'sidecar')))
                ORDER BY a.id
                """, arguments: [destinationID, destinationID])
        }
    }

    struct JobTotals: Sendable, Equatable {
        /// Jobs that are neither verified nor retired.
        var pending = 0
        var attention = 0
        var lastAttentionError: String?
        var verifiedBytes: [String: Int64] = [:]
        /// Open jobs per destination.
        var pendingByDestination: [String: Int] = [:]
        /// The newest `updatedAt` of a verified job per destination: the last time an upload there finished.
        var lastVerifiedAt: [String: Date] = [:]
        /// The error of the most recently updated open job.
        var lastOpenError: String?
        /// Destinations whose most recent job result is an authentication failure, with its message.
        var authenticationFailures: [String: String] = [:]
    }

    /// The jobs that the status and the progress count: not retired, not cancelled, and no object that a recovery found. Single
    /// comparisons, because SQLite makes a lookup table for a list of three, and these queries read every row twice a second.
    private static func countsSQL(_ status: String = "status") -> String {
        "(\(status) <> 'retired' AND \(status) <> 'cancelled' AND \(status) <> 'unchecked')"
    }

    /// The same as `UploadJob.isOpen`.
    private static func isOpenSQL(_ status: String = "status") -> String {
        "(\(status) <> 'verified' AND \(countsSQL(status)))"
    }

    /// Editing copies never count for "safe" and are no backup that somebody waits for: nothing says that they are on their way,
    /// and an upload of one is no sign that the backup moves.
    private static let isBackupSQL = "role <> 'editing'"

    /// Totals per status, counted by SQLite (no job row is loaded): a few small queries whatever the
    /// size of the queue.
    func jobTotals(destinationIDs: [String]) throws -> JobTotals {
        try database.read { db in
            var totals = JobTotals()
            guard !destinationIDs.isEmpty else { return totals }
            let marks = Array(repeating: "?", count: destinationIDs.count).joined(separator: ", ")
            let ids = StatementArguments(destinationIDs)
            let rows = try Row.fetchAll(db, sql: """
                SELECT destinationID, status, COUNT(*) AS n, COALESCE(SUM(byteCount), 0) AS bytes,
                       COALESCE(SUM(CASE WHEN nextAttemptAt >= ? THEN 1 ELSE 0 END), 0) AS attention,
                       MAX(CASE WHEN \(Self.isBackupSQL) THEN updatedAt END) AS latest
                FROM uploadJob WHERE destinationID IN (\(marks)) AND \(Self.countsSQL())
                  AND (status = 'verified' OR \(Self.isBackupSQL))
                GROUP BY destinationID, status
                """, arguments: [attentionDate] + ids)
            for row in rows {
                let destination: String = row["destinationID"]
                if row["status"] as String == UploadStatus.verified.rawValue {
                    totals.verifiedBytes[destination, default: 0] += row["bytes"] as Int64
                    if let latest = row["latest"] as Date? {
                        totals.lastVerifiedAt[destination] = max(totals.lastVerifiedAt[destination] ?? latest, latest)
                    }
                } else {
                    totals.pending += row["n"] as Int
                    totals.pendingByDestination[destination, default: 0] += row["n"] as Int
                    totals.attention += row["attention"] as Int
                }
            }
            if totals.attention > 0 {
                totals.lastAttentionError = try String.fetchOne(db, sql: """
                    SELECT lastError FROM uploadJob
                    WHERE destinationID IN (\(marks)) AND \(Self.isOpenSQL()) AND nextAttemptAt >= ?
                      AND lastError IS NOT NULL AND \(Self.isBackupSQL)
                    ORDER BY updatedAt DESC, id DESC LIMIT 1
                    """, arguments: ids + [attentionDate]).map(Self.withoutMarker)
            }
            if totals.pending > 0 {
                totals.lastOpenError = try String.fetchOne(db, sql: """
                    SELECT lastError FROM uploadJob
                    WHERE destinationID IN (\(marks)) AND \(Self.isOpenSQL()) AND lastError IS NOT NULL
                      AND \(Self.isBackupSQL)
                    ORDER BY updatedAt DESC, id DESC LIMIT 1
                    """, arguments: ids).map(Self.withoutMarker)
            }
            for id in destinationIDs {
                let latest = try Row.fetchOne(db, sql: """
                    SELECT status, lastError FROM uploadJob
                    WHERE destinationID = ? AND \(Self.countsSQL())
                    ORDER BY updatedAt DESC, id DESC LIMIT 1
                    """, arguments: [id])
                if let latest, latest["status"] as String != UploadStatus.verified.rawValue,
                   let error = latest["lastError"] as String?, error.hasPrefix(Self.authenticationMarker) {
                    totals.authenticationFailures[id] = Self.withoutMarker(error)
                }
            }
            return totals
        }
    }

    /// The window of the backup screen, counted by SQLite: jobs updated at or after `since` or not verified
    /// (retired ones left out), per destination, verified or not.
    struct WindowTotals: Sendable, Equatable {
        struct Part: Sendable, Equatable {
            var done = 0
            var total = 0
            var bytesDone: Int64 = 0
            var bytesTotal: Int64 = 0
        }
        var byDestination: [String: Part] = [:]
        /// Photos and videos in the window, and those with every job verified and an original on every destination.
        var assetsTotal = 0
        var assetsDone = 0
        /// The newest assets in the window (at most `fileLimit`), and every job they have on the destinations.
        var assets: [Asset] = []
        var assetJobs: [Int64: [UploadJob]] = [:]
    }

    func windowTotals(since: Date, destinationIDs: [String], fileLimit: Int) throws -> WindowTotals {
        try database.read { db in
            var totals = WindowTotals()
            guard !destinationIDs.isEmpty else { return totals }
            let marks = Array(repeating: "?", count: destinationIDs.count).joined(separator: ", ")
            let ids = StatementArguments(destinationIDs)
            let window = "destinationID IN (\(marks)) AND \(Self.countsSQL()) AND \(Self.isBackupSQL) "
                + "AND (status != 'verified' OR updatedAt >= ?)"
            for row in try Row.fetchAll(db, sql: """
                SELECT destinationID, status = 'verified' AS done, COUNT(*) AS n, COALESCE(SUM(byteCount), 0) AS bytes
                FROM uploadJob WHERE \(window) GROUP BY destinationID, status = 'verified'
                """, arguments: ids + [since]) {
                let destination: String = row["destinationID"]
                var part = totals.byDestination[destination] ?? WindowTotals.Part()
                let count: Int = row["n"]
                let bytes: Int64 = row["bytes"]
                part.total += count
                part.bytesTotal += bytes
                if row["done"] as Bool {
                    part.done += count
                    part.bytesDone += bytes
                }
                totals.byDestination[destination] = part
            }
            // One scan gives the newest assets and the number of all.
            let newest = try Row.fetchAll(db, sql: """
                SELECT assetID, COUNT(*) OVER () AS total
                FROM (SELECT DISTINCT assetID FROM uploadJob WHERE assetID IS NOT NULL AND \(window))
                ORDER BY assetID DESC LIMIT ?
                """, arguments: ids + [since, fileLimit])
            totals.assetsTotal = newest.first?["total"] ?? 0
            let assetIDs: [Int64] = newest.map { $0["assetID"] }
            // Only an asset with a job verified in the window can be done, so the queue is not grouped, and without
            // such a job nothing is counted.
            totals.assetsDone = totals.byDestination.values.allSatisfy({ $0.done == 0 }) ? 0 : try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM (
                    SELECT assetID FROM uploadJob AS job
                    WHERE destinationID IN (\(marks)) AND status = 'verified' AND role = 'original'
                      AND assetID IN (SELECT assetID FROM uploadJob
                                      WHERE destinationID IN (\(marks)) AND status = 'verified' AND updatedAt >= ?)
                      AND NOT EXISTS (SELECT 1 FROM uploadJob AS open
                                      WHERE open.assetID = job.assetID AND open.destinationID IN (\(marks))
                                        AND \(Self.isOpenSQL("open.status")) AND open.\(Self.isBackupSQL))
                    GROUP BY assetID HAVING COUNT(DISTINCT destinationID) >= ?)
                """, arguments: ids + ids + [since] + ids + [destinationIDs.count]) ?? 0
            guard !assetIDs.isEmpty else { return totals }
            totals.assets = try Asset.filter(keys: assetIDs).order(Column("id")).fetchAll(db)
            let jobs = try UploadJob
                .filter(assetIDs.contains(Column("assetID")))
                .filter(destinationIDs.contains(Column("destinationID")))
                .filter(![UploadStatus.retired, .cancelled, .unchecked].map(\.rawValue).contains(Column("status")))
                .filter(Column("role") != ObjectRole.editing.rawValue)
                .order(Column("id"))
                .fetchAll(db)
            totals.assetJobs = Dictionary(grouping: jobs) { $0.assetID ?? -1 }
            return totals
        }
    }

    /// The total size of local originals.
    func localBytes() throws -> Int64 {
        try database.read { db in
            try Int64.fetchOne(db, sql: "SELECT COALESCE(SUM(byteSize), 0) FROM asset WHERE localPath IS NOT NULL") ?? 0
        }
    }

    func cardFiles(assetID: Int64) throws -> [CardFile] {
        try database.read { db in try CardFile.filter(Column("assetID") == assetID).fetchAll(db) }
    }

    /// The newest verified snapshot job's update time.
    func lastVerifiedSnapshot() throws -> Date? {
        try database.read { db in
            try Date.fetchOne(db, sql: """
                SELECT MAX(updatedAt) FROM uploadJob WHERE role = 'snapshot' AND status = 'verified'
                """)
        }
    }

    // MARK: - Job writes that need one transaction

    /// `Catalog.enqueue` for several jobs in one transaction. A job whose destination + key exists is left
    /// as it is when it names the same file and checksum; otherwise the key is taken by other content and
    /// the whole batch is refused.
    ///
    /// A place that waits for its first look (`placeCheck`) gets no photo: it can have it already. This is checked in the
    /// same transaction, because a place can be connected while a photo is being encrypted for all of them.
    @discardableResult
    func enqueueAll(_ jobs: [UploadJob], catalogCopy: CatalogCopyNote? = nil) throws -> [UploadJob] {
        try database.write { db in
            try catalogCopy?.save(db)
            let unlisted = Set(try String.fetchAll(db, sql: "SELECT destinationID FROM placeCheck"))
            var stored: [UploadJob] = []
            for job in jobs where job.assetID == nil || !unlisted.contains(job.destinationID) {
                if let existing = try UploadJob
                    .filter(Column("destinationID") == job.destinationID && Column("remoteKey") == job.remoteKey)
                    .fetchOne(db)
                {
                    guard existing.status != .retired,
                          existing.localFile == job.localFile, existing.sha256Hex == job.sha256Hex
                    else {
                        throw EngineError.keyInUse(job.remoteKey)
                    }
                    stored.append(existing)
                    continue
                }
                var record = job
                record.id = nil
                try record.insert(db)
                stored.append(record)
            }
            return stored
        }
    }

    /// `Catalog.update`, except that a row that is retired or cancelled in the database is left as it is. A
    /// cancelled row (its asset was deleted) throws `JobCancelledError`, so an upload in flight stops at its
    /// next durable step.
    ///
    /// A recovery can replace the whole catalog while an upload that nobody waits for any more still runs: a row that
    /// names another object now is never written, and the upload stops.
    func updateUnlessRetired(_ job: UploadJob) throws {
        try database.write { db in
            let stored = try UploadJob.fetchOne(db, key: job.id)
            guard let stored, stored.destinationID == job.destinationID, stored.remoteKey == job.remoteKey else {
                throw JobCancelledError()
            }
            let current = stored.status.rawValue
            guard current != UploadStatus.retired.rawValue else { return }
            if current == UploadStatus.cancelled.rawValue { throw JobCancelledError() }
            try job.update(db)
        }
    }

    /// Marks a job whose destination moved: it must be uploaded or verified again at the new location.
    static let relocatedMarker = "[relocated] "

    /// Marks a job whose destination refused the user name, password or key (it is retried slowly).
    static let authenticationMarker = "[authentication] "

    /// The text of a job error without the internal markers, for the user.
    static func withoutMarker(_ message: String) -> String {
        for marker in [relocatedMarker, authenticationMarker] where message.hasPrefix(marker) {
            return String(message.dropFirst(marker.count))
        }
        return message
    }

    /// Every job of the destination that is not retired goes back to `pending` (no resume state, no
    /// attempts), in one transaction. Nothing on it counts as verified until it is uploaded or verified at the new location.
    ///
    /// Deleted assets are never uploaded to the new place: the jobs of an asset in Recently Deleted are cancelled
    /// (Restore makes them `pending`, still marked as relocated); the jobs of a purged asset are retired, and its
    /// remote deletions on this destination are pending again (a missing object is success).
    ///
    /// Objects that a recovery found at the old place (`unchecked`) stay as they are: the listing of the new place
    /// (`placeCheck`) says which of them are there.
    ///
    /// A copy of the daily key with an old passphrase that must go (`keyRemoval`) never reaches the new place.
    func resetJobsForNewLocation(destinationID: String, now: Date) throws {
        let relocated = Self.relocatedMarker + "The destination moved; this object is uploaded or verified again."
        try database.write { db in
            try db.execute(sql: """
                UPDATE uploadJob
                SET status = ?, resumeState = NULL, nextAttemptAt = NULL, updatedAt = ?,
                    lastError = 'Retired: a newer passphrase replaced this copy.'
                WHERE destinationID = ? AND role = 'key' AND status != 'retired'
                  AND remoteKey IN (SELECT remoteKey FROM keyRemoval WHERE destinationID = uploadJob.destinationID)
                """, arguments: [UploadStatus.retired.rawValue, now, destinationID])
            try db.execute(sql: """
                UPDATE uploadJob
                SET status = ?, resumeState = NULL, nextAttemptAt = NULL, updatedAt = ?,
                    lastError = 'Retired: the file was deleted; the destination moved.'
                WHERE destinationID = ? AND status != 'retired'
                  AND assetID IN (SELECT id FROM asset WHERE purgedAt IS NOT NULL)
                """, arguments: [UploadStatus.retired.rawValue, now, destinationID])
            try db.execute(sql: """
                UPDATE remoteDeletion SET status = ?, lastError = ?, updatedAt = ? WHERE destinationID = ?
                """, arguments: [
                    RemoteDeletion.Status.pending.rawValue, "The destination moved; deleted again at the new place.",
                    now, destinationID,
                ])
            try db.execute(sql: """
                UPDATE uploadJob
                SET lastError = ? || status || '] ' || ?, status = ?, resumeState = NULL, attempts = 0,
                    nextAttemptAt = NULL, updatedAt = ?
                WHERE destinationID = ? AND status NOT IN ('retired', 'cancelled', 'unchecked')
                  AND assetID IN (SELECT id FROM asset WHERE deletedAt IS NOT NULL AND purgedAt IS NULL)
                """, arguments: [
                    Self.cancelledMarker, relocated, UploadStatus.cancelled.rawValue, now, destinationID,
                ])
            try db.execute(sql: """
                UPDATE uploadJob
                SET status = ?, resumeState = NULL, attempts = 0, nextAttemptAt = NULL, lastError = ?, updatedAt = ?
                WHERE destinationID = ? AND status NOT IN ('retired', 'cancelled', 'unchecked')
                  AND (assetID IS NULL OR assetID NOT IN (SELECT id FROM asset WHERE deletedAt IS NOT NULL))
                """, arguments: [UploadStatus.pending.rawValue, relocated, now, destinationID])
        }
    }

    /// Retires a job that is not verified: it never runs again, and its row (with its remote key) stays,
    /// so the key is never used for other content. Its object is staged again under a new key.
    func retireJob(id: Int64, reason: String, now: Date) throws {
        try database.write { db in
            try db.execute(sql: """
                UPDATE uploadJob SET status = ?, lastError = ?, nextAttemptAt = NULL, resumeState = NULL, updatedAt = ?
                WHERE id = ? AND status != ?
                """, arguments: [UploadStatus.retired.rawValue, reason, now, id, UploadStatus.verified.rawValue])
        }
    }
}

// MARK: - Pause and delete

extension Catalog {
    /// The stored status of a job, or nil when there is no such job.
    func jobStatus(id: Int64) throws -> UploadStatus? {
        try database.read { db in
            try String.fetchOne(db, sql: "SELECT status FROM uploadJob WHERE id = ?", arguments: [id])
                .flatMap(UploadStatus.init(rawValue:))
        }
    }

    /// The start of `lastError` of a cancelled job: `[cancelled from <status>] `, so the purge knows whether
    /// the job's object may have reached its destination.
    static let cancelledMarker = "[cancelled from "

    /// The status a cancelled job had before its asset was deleted.
    static func statusBeforeCancel(_ job: UploadJob) -> UploadStatus? {
        guard job.status == .cancelled, let error = job.lastError, error.hasPrefix(cancelledMarker) else { return nil }
        return UploadStatus(rawValue: String(error.dropFirst(cancelledMarker.count).prefix { $0 != "]" }))
    }

    /// Moves assets that are in the library to Recently Deleted, in one transaction: sets `deletedAt` and
    /// cancels their open jobs (the earlier status goes in `lastError`). Returns the ids that moved.
    func markDeleted(ids: [Int64], now: Date) throws -> [Int64] {
        try database.write { db in
            var moved: [Int64] = []
            for id in Set(ids).sorted() {
                try db.execute(
                    sql: "UPDATE asset SET deletedAt = ? WHERE id = ? AND deletedAt IS NULL", arguments: [now, id])
                guard db.changesCount > 0 else { continue }
                moved.append(id)
                // Every right-hand side reads the row before the update, so `status` is the earlier status.
                try db.execute(sql: """
                    UPDATE uploadJob
                    SET lastError = ? || status || '] ' || COALESCE(lastError, ''), status = ?, nextAttemptAt = NULL,
                        updatedAt = ?
                    WHERE assetID = ? AND status IN ('pending', 'uploading', 'uploaded', 'failed')
                    """, arguments: [Self.cancelledMarker, UploadStatus.cancelled.rawValue, now, id])
            }
            return moved
        }
    }

    /// Brings assets back from Recently Deleted (never a purged one), in one transaction: clears `deletedAt`
    /// and makes their cancelled jobs `pending` again. An AI edit that was held gets its backup now. Returns the ids
    /// that came back.
    func markRestored(ids: [Int64], now: Date) throws -> [Int64] {
        try database.write { db in
            var restored: [Int64] = []
            for id in Set(ids).sorted() {
                try db.execute(sql: """
                    UPDATE asset SET deletedAt = NULL, aiHeld = 0
                    WHERE id = ? AND deletedAt IS NOT NULL AND purgedAt IS NULL
                    """, arguments: [id])
                guard db.changesCount > 0 else { continue }
                restored.append(id)
                // The error from before the delete comes back (a relocated job needs its marker), without the
                // cancel marker.
                try db.execute(sql: """
                    UPDATE uploadJob
                    SET status = ?, nextAttemptAt = NULL, updatedAt = ?,
                        lastError = CASE WHEN substr(lastError, 1, ?) = ? AND instr(lastError, '] ') > 0
                            THEN NULLIF(substr(lastError, instr(lastError, '] ') + 2), '') ELSE lastError END
                    WHERE assetID = ? AND status = ?
                    """, arguments: [
                        UploadStatus.pending.rawValue, now, Self.cancelledMarker.count, Self.cancelledMarker, id,
                        UploadStatus.cancelled.rawValue,
                    ])
            }
            return restored
        }
    }

    /// Assets in Recently Deleted (deleted, not purged) that the purge may take: deleted at or before
    /// `deletedBefore`, or, when `ids` is given, those of `ids` whatever their age. Oldest first.
    func purgeCandidates(ids: [Int64]?, deletedBefore: Date) throws -> [Asset] {
        try database.read { db in
            if let ids {
                guard !ids.isEmpty else { return [] }
                return try Asset
                    .filter(keys: Set(ids))
                    .filter(Column("deletedAt") != nil && Column("purgedAt") == nil)
                    .order(Column("deletedAt"), Column("id"))
                    .fetchAll(db)
            }
            return try Asset
                .filter(Column("deletedAt") != nil && Column("purgedAt") == nil && Column("deletedAt") <= deletedBefore)
                .order(Column("deletedAt"), Column("id"))
                .fetchAll(db)
        }
    }

    /// Claims the purge of one asset, in one transaction, only while it is still in Recently Deleted (a restore
    /// that came first wins): sets `purgedAt` (no restore after this), records its remote deletions (a row that
    /// exists is kept), and retires every job that is not verified (they never run again; their keys stay
    /// taken). Returns the asset as stored, or nil when it was restored or already purged. The local original is
    /// moved to the Trash after this, then `finishPurge` clears its path. The asset row stays as a tombstone.
    func claimPurge(assetID: Int64, deletions: [RemoteDeletion], now: Date) throws -> Asset? {
        try database.write { db in
            try db.execute(sql: """
                UPDATE asset SET purgedAt = ? WHERE id = ? AND deletedAt IS NOT NULL AND purgedAt IS NULL
                """, arguments: [now, assetID])
            guard db.changesCount > 0 else { return nil }
            for deletion in deletions {
                var row = deletion
                row.id = nil
                try row.insert(db, onConflict: .ignore)
            }
            try db.execute(sql: """
                UPDATE uploadJob SET status = ?, nextAttemptAt = NULL, resumeState = NULL, updatedAt = ?,
                    lastError = 'Retired: the file was deleted.'
                WHERE assetID = ? AND status NOT IN ('verified', 'retired')
                """, arguments: [UploadStatus.retired.rawValue, now, assetID])
            return try Asset.fetchOne(db, key: assetID)
        }
    }

    /// The local original of a claimed purge is in the Trash (or was gone): no local copy any more, and its faces,
    /// people links and edit go too (`clearPurgedAsset`). Returns the removed face ids.
    @discardableResult
    func finishPurge(assetID: Int64) throws -> [Int64] {
        try clearPurgedAsset(assetID: assetID)
    }

    /// Purged assets whose original was not moved to the Trash yet (the move failed, or Roll stopped between the
    /// claim and the move). Of `ids` when given.
    func unfinishedPurges(ids: [Int64]?) throws -> [Asset] {
        try database.read { db in
            var request = Asset.filter(Column("purgedAt") != nil && Column("localPath") != nil)
            if let ids { request = request.filter(keys: Set(ids)) }
            return try request.order(Column("id")).fetchAll(db)
        }
    }

    /// Every remote deletion, in the order they were recorded.
    func remoteDeletions() throws -> [RemoteDeletion] {
        try database.read { db in try RemoteDeletion.order(Column("id")).fetchAll(db) }
    }

    /// Pending remote deletions on these destinations, in the order they were recorded.
    func pendingRemoteDeletions(destinationIDs: [String]) throws -> [RemoteDeletion] {
        guard !destinationIDs.isEmpty else { return [] }
        return try database.read { db in
            try RemoteDeletion
                .filter(destinationIDs.contains(Column("destinationID")))
                .filter(Column("status") == RemoteDeletion.Status.pending.rawValue)
                .order(Column("id"))
                .fetchAll(db)
        }
    }

    func update(_ deletion: RemoteDeletion) throws {
        try database.write { db in try deletion.update(db) }
    }
}

// MARK: - Finder folder

/// What the Finder folder needs of an asset in the library.
struct FinderAssetRow: Sendable {
    var id: Int64
    var originalName: String
    var captureDate: Date
    var timeZoneOffsetSeconds: Int?
    var byteSize: Int64
}

extension Catalog {
    /// Assets in the library (not deleted), in capture order; only those captured in `range` (UTC) when given.
    func finderAssets(capturedIn range: Range<Date>? = nil) throws -> [FinderAssetRow] {
        try database.read { db in
            var sql = """
                SELECT id, originalName, captureDate, timeZoneOffsetSeconds, byteSize FROM asset
                WHERE deletedAt IS NULL
                """
            var arguments = StatementArguments()
            if let range {
                sql += " AND captureDate >= ? AND captureDate < ?"
                arguments = [range.lowerBound, range.upperBound]
            }
            sql += " ORDER BY captureDate, id"
            return try Row.fetchAll(db, sql: sql, arguments: arguments).map { row in
                FinderAssetRow(
                    id: row["id"], originalName: row["originalName"], captureDate: row["captureDate"],
                    timeZoneOffsetSeconds: row["timeZoneOffsetSeconds"], byteSize: row["byteSize"])
            }
        }
    }
}
