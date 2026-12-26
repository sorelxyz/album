import Foundation
import GRDB
import RollCore

/// Why an original stays on this Mac (spec A3). The words are for the log and the tests; what the user reads is
/// `SpaceBlock`.
enum StayReason: Error, Equatable, Sendable {
    // The whole library.
    /// No limit is set, or the originals need less.
    case noNeed
    case blocked(SpaceBlock)
    case placesChanged
    // This photo, by the catalog.
    case notHere
    case deleted
    /// `pinned`, or an AI edit that the user has not kept yet.
    case held
    case inUse
    case recovering
    case uploading
    case notInBothPlaces
    case onItsCard
    // This photo, by its files.
    case noCopy
    case damaged
    case fileChanged
    /// macOS did not let the file go. The next try is a day later.
    case refused
    // The places, asked for exactly this photo.
    case notConfirmed(place: String)
    case missing(place: String)
    /// Both places need too long for this one. The next try is a day later.
    case answersTooOld
    /// A stop left the file of an earlier removal under its hidden name. That one gets its own name back first.
    case notSettled
    /// Cancelled, or the catalog could not be read or written.
    case stopped
}

/// Rules with a number, in one place.
enum SpaceRule {
    /// An original that was opened, edited or exported (or imported) this recently can still be in use.
    static let inUse: TimeInterval = 3600
    /// The user has this long to clean a card before an original goes whose file is still on it.
    static let cardTime: TimeInterval = 7 * 86_400
    /// A use is written down again after this time.
    static let useStep: TimeInterval = 300
    /// "Just now": the file goes at most this long after the older one of the two answers. A place that reads a file back
    /// to answer needs longer for a longer one.
    static func confirmed(bytes: Int64) -> Duration { .seconds(60) + .seconds(Double(max(0, bytes)) / 5_000_000) }
    /// So long a person waits for each answer of a place before a limit is set. The app gives up on its helper after 15 seconds.
    static let questionTime: Duration = .seconds(5)
    /// After macOS did not let a file go, or two places were too slow for it.
    static let refusalTime: TimeInterval = 86_400
}

struct SpaceCounts: Equatable, Sendable {
    var usedBytes: Int64 = 0
    var originalsHere = 0
    var originalsOnlyInBackup = 0
    var copiesReady = 0
    var copiesPossible = 0
    var originalsWithoutCopy = 0
    var failedVideos = 0
    var failedPhotos = 0
    var copiesBytes: Int64 = 0
    var damagedNames: [String] = []
}

/// An original that can leave, least recently used first.
struct LeavingCandidate: Equatable, Sendable {
    var assetID: Int64
    var byteSize: Int64
    var isVideo: Bool
    var hasCopy: Bool
    /// This Mac stopped while it made the small copy. Its next try comes after all the others.
    var isInterrupted = false
    var isInBothPlaces = true
    /// Its small copy did not work, and nobody tries it again by himself.
    var hasFailed = false

    var kind: MediaKind { isVideo ? .video : .photo }
}

extension Catalog {
    // MARK: - May it go

    /// The conditions of A3 that the catalog knows, for one photo. Nil: none of them holds it. `placeIDs`: the configured
    /// places, both of them.
    private static func reasonToStay(_ db: Database, asset: Asset, placeIDs: [String], now: Date) throws -> StayReason? {
        guard let id = asset.id else { return .notHere }
        guard asset.deletedAt == nil, asset.purgedAt == nil else { return .deleted }
        guard asset.localPath != nil, asset.localVerified else { return .notHere }
        guard !asset.pinned, !asset.aiHeld else { return .held }
        guard [asset.importedAt, asset.lastUsedAt ?? .distantPast].allSatisfy({ now.timeIntervalSince($0) >= SpaceRule.inUse })
        else { return .inUse }
        // The next removal would forget the hidden file of this one.
        guard try !exists(db, "SELECT 1 FROM leavingOriginal WHERE assetID = ?", id) else { return .notSettled }
        // A row of a finished recovery stays until the whole recovery is finished.
        guard try !exists(db, "SELECT 1 FROM recoveryItem WHERE assetID = ? AND state <> 'done'", id) else { return .recovering }
        guard try !exists(db, """
            SELECT 1 FROM uploadJob WHERE assetID = ? AND status NOT IN ('verified', 'retired', 'cancelled')
            """, id) else { return .uploading }
        guard BackupRule.bothCopiesConfigured(placeIDs),
              let backedUp = fullyBackedUpCondition(destinationIDs: placeIDs),
              try Bool.fetchOne(
                  db, sql: "SELECT EXISTS (SELECT 1 FROM asset WHERE id = ? AND \(backedUp.sql))",
                  arguments: [id] + backedUp.arguments) == true
        else { return .notInBothPlaces }
        // A card file that Album did not delete can still be there. The user gets a week to clean the card.
        guard try !exists(db, """
            SELECT 1 FROM cardFile JOIN asset ON asset.id = cardFile.assetID
            WHERE cardFile.assetID = ? AND cardFile.cleanedAt IS NULL AND MAX(asset.importedAt, cardFile.firstSeenAt) > ?
            """, id, now.addingTimeInterval(-SpaceRule.cardTime)) else { return .onItsCard }
        guard try exists(db, "SELECT 1 FROM localCopy WHERE assetID = ? AND state = 'ready'", id) else { return .noCopy }
        guard try !exists(db, "SELECT 1 FROM damagedOriginal WHERE assetID = ?", id) else { return .damaged }
        // A date in the future is one of a clock that was set back since.
        let isSlowPlaces = try Bool.fetchOne(
            db, sql: "SELECT isSlowPlaces FROM refusedRemoval WHERE assetID = ? AND refusedAt > ? AND refusedAt <= ?",
            arguments: [id, now.addingTimeInterval(-SpaceRule.refusalTime), now])
        return isSlowPlaces.map { $0 ? .answersTooOld : .refused }
    }

    private static func exists(_ db: Database, _ sql: String, _ arguments: (any DatabaseValueConvertible)...) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS (\(sql))", arguments: StatementArguments(arguments)) ?? false
    }

    func reasonToStay(assetID: Int64, placeIDs: [String], now: Date) throws -> StayReason? {
        try database.read { db in
            guard let asset = try Asset.fetchOne(db, key: assetID) else { return .notHere }
            return try Self.reasonToStay(db, asset: asset, placeIDs: placeIDs, now: now)
        }
    }

    /// The first step of a removal: the catalog says that the original is not on this Mac, and remembers the file that is
    /// about to go. Changes nothing and returns the reason when a condition does not hold any more.
    func startLeaving(assetID: Int64, path: String, placeIDs: [String], now: Date) throws -> StayReason? {
        try database.write { db in
            guard let asset = try Asset.fetchOne(db, key: assetID), asset.localPath == path else { return .fileChanged }
            if let reason = try Self.reasonToStay(db, asset: asset, placeIDs: placeIDs, now: now) { return reason }
            try db.execute(sql: "UPDATE asset SET localPath = NULL, localVerified = 0 WHERE id = ?", arguments: [assetID])
            try db.execute(
                sql: "INSERT INTO leavingOriginal (assetID, path, startedAt) VALUES (?, ?, ?)",
                arguments: [assetID, path, now])
            return nil
        }
    }

    /// The last step: the file is gone.
    func finishLeaving(assetID: Int64) throws {
        try database.write { db in
            try db.execute(sql: "DELETE FROM leavingOriginal WHERE assetID = ?", arguments: [assetID])
        }
    }

    /// The file is still there: the photo has its original again.
    func cancelLeaving(assetID: Int64, path: String) throws {
        try database.write { db in
            try db.execute(sql: """
                UPDATE asset SET localPath = ?, localVerified = 1 WHERE id = ? AND localPath IS NULL AND purgedAt IS NULL
                """, arguments: [path, assetID])
            try db.execute(sql: "DELETE FROM leavingOriginal WHERE assetID = ?", arguments: [assetID])
        }
    }

    /// macOS did not let the file go, or both places need too long to confirm it.
    func noteRefusal(assetID: Int64, isSlowPlaces: Bool = false, now: Date) throws {
        try database.write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO refusedRemoval (assetID, refusedAt, isSlowPlaces) VALUES (?, ?, ?)",
                arguments: [assetID, now, isSlowPlaces])
        }
    }

    /// Removals that did not finish.
    func leavingOriginals() throws -> [(assetID: Int64, path: String)] {
        try database.read { db in
            try Row.fetchAll(db, sql: "SELECT assetID, path FROM leavingOriginal ORDER BY assetID")
                .map { ($0["assetID"], $0["path"]) }
        }
    }

    // MARK: - Which ones go

    /// Every original that can leave when the space is needed, least recently used first. One whose small copy is `impossible`
    /// always stays.
    func leavingCandidates(placeIDs: [String]) throws -> [LeavingCandidate] {
        let pairs = Self.pairsCondition(destinationIDs: placeIDs)
        let isInBothPlaces = pairs.map { "(\($0.sql))" } ?? "0"
        return try database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT asset.id, asset.byteSize, asset.kind = 'video' AS isVideo, COALESCE(copy.state = 'ready', 0) AS hasCopy,
                       COALESCE(copy.state = 'interrupted', 0) AS isInterrupted,
                       COALESCE(copy.state = 'failed' AND copy.nextAttemptAt IS NULL, 0) AS hasFailed, \(isInBothPlaces) AS isInBothPlaces
                FROM asset LEFT JOIN localCopy copy ON copy.assetID = asset.id
                WHERE asset.localPath IS NOT NULL AND asset.deletedAt IS NULL AND asset.purgedAt IS NULL
                  AND asset.pinned = 0 AND asset.aiHeld = 0 AND COALESCE(copy.state, '') <> 'impossible'
                  AND asset.id NOT IN (SELECT assetID FROM damagedOriginal)
                ORDER BY MAX(asset.importedAt, COALESCE(asset.lastUsedAt, asset.importedAt)), asset.id
                """, arguments: pairs?.arguments ?? []).map {
                    LeavingCandidate(
                        assetID: $0["id"], byteSize: $0["byteSize"], isVideo: $0["isVideo"], hasCopy: $0["hasCopy"],
                        isInterrupted: $0["isInterrupted"], isInBothPlaces: $0["isInBothPlaces"], hasFailed: $0["hasFailed"])
                }
        }
    }

    /// `noteUse` takes no more than this in one call.
    static let mostUsesAtOnce = 500

    /// The user opened, edited or exported these. Returns true when something was written: a use within `SpaceRule.useStep`
    /// of the last one is not.
    @discardableResult
    func noteUse(assetIDs: [Int64], now: Date) throws -> Bool {
        let ids = assetIDs.prefix(Self.mostUsesAtOnce)
        guard !ids.isEmpty else { return false }
        return try database.write { db in
            try db.execute(sql: """
                UPDATE asset SET lastUsedAt = ? WHERE id IN (\(Array(repeating: "?", count: ids.count).joined(separator: ", ")))
                  AND (lastUsedAt IS NULL OR lastUsedAt <= ?)
                """, arguments: [now] + StatementArguments(ids) + [now.addingTimeInterval(-SpaceRule.useStep)])
            return db.changesCount > 0
        }
    }

    // MARK: - Copies

    func localCopy(assetID: Int64) throws -> LocalCopy? {
        try database.read { db in try LocalCopy.fetchOne(db, key: assetID) }
    }

    func saveLocalCopy(_ copy: LocalCopy) throws {
        try database.write { db in
            // The photo can be purged meanwhile.
            guard try Asset.exists(db, key: copy.assetID) else { return }
            try copy.save(db)
        }
    }

    /// Whether the thumbnails of the photo come from its copy and look a little different.
    func setHasOwnLook(_ hasOwnLook: Bool, assetID: Int64) throws {
        try database.write { db in
            try db.execute(
                sql: "UPDATE localCopy SET hasOwnLook = ? WHERE assetID = ? AND hasOwnLook <> ?",
                arguments: [hasOwnLook, assetID, hasOwnLook])
        }
    }

    /// The editing copy and the thumbnails of a photo of a recovery are here: only its original is left.
    func noteCopyOfRecovery(assetID: Int64) throws {
        try database.write { db in
            try db.execute(sql: """
                UPDATE recoveryItem SET hasCopy = 1, attempts = 0, nextAttemptAt = NULL, lastError = NULL WHERE assetID = ?
                """, arguments: [assetID])
        }
    }

    func removeLocalCopy(assetID: Int64) throws {
        try database.write { db in
            try db.execute(sql: "DELETE FROM localCopy WHERE assetID = ?", arguments: [assetID])
        }
    }

    /// True when a copy can be tried: there is none, it is of an older kind, or its next try is due. One that stopped this
    /// Mac twice is tried again only by the user (`retryFailedCopies`).
    private static let copyIsDueSQL = """
        (copy.assetID IS NULL OR (copy.interruptions < \(LocalCopies.mostInterruptions) AND CASE copy.state
            WHEN 'interrupted' THEN COALESCE(copy.nextAttemptAt <= :now, 0)
            WHEN 'failed' THEN copy.version < :version OR COALESCE(copy.nextAttemptAt <= :now, 0)
                OR (copy.nextAttemptAt IS NULL AND copy.build IS NOT :build)
            ELSE copy.version < :version END))
        """

    /// The newest photo on this Mac that has no editing copy yet and can get one.
    func nextPhotoWithoutCopy(version: Int, build: String, now: Date) throws -> Asset? {
        try database.read { db in
            try Asset.fetchOne(db, sql: """
                SELECT asset.* FROM asset LEFT JOIN localCopy copy ON copy.assetID = asset.id
                WHERE asset.kind = 'photo' AND asset.localPath IS NOT NULL AND asset.localVerified = 1
                  AND asset.deletedAt IS NULL AND asset.purgedAt IS NULL AND asset.aiHeld = 0 AND \(Self.copyIsDueSQL)
                  AND asset.id NOT IN (SELECT assetID FROM recoveryItem WHERE state IN ('fill', 'waiting'))
                  AND asset.id NOT IN (SELECT assetID FROM damagedOriginal)
                ORDER BY COALESCE(copy.state = 'interrupted', 0), \(AssetOrder.newestFirst.sql()) LIMIT 1
                """, arguments: ["version": version, "now": now, "build": build])
        }
    }

    func isCopyDue(assetID: Int64, version: Int, build: String, now: Date) throws -> Bool {
        try database.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT \(Self.copyIsDueSQL) FROM asset LEFT JOIN localCopy copy ON copy.assetID = asset.id WHERE asset.id = :id
                """, arguments: ["version": version, "now": now, "build": build, "id": assetID]) ?? false
        }
    }

    /// The next time a failed copy is tried again.
    func nextCopyAttempt(kind: MediaKind) throws -> Date? {
        try database.read { db in
            try Date.fetchOne(db, sql: """
                SELECT MIN(copy.nextAttemptAt) FROM localCopy copy JOIN asset ON asset.id = copy.assetID
                WHERE copy.state IN ('failed', 'interrupted') AND asset.kind = ? AND asset.localPath IS NOT NULL AND asset.deletedAt IS NULL
                """, arguments: [kind.rawValue])
        }
    }

    /// The user asks for another try of the small copies that `spaceCounts` counts as failed.
    func retryFailedCopies() throws {
        try database.write { db in
            try db.execute(sql: """
                DELETE FROM localCopy WHERE state = 'failed'
                  AND (interruptions >= ? OR assetID IN (SELECT id FROM asset WHERE kind = 'video'))
                """, arguments: [LocalCopies.mostInterruptions])
        }
    }

    /// Copies that stopped this Mac as often as it may happen: they count as failed, and their originals stay.
    func giveUpInterruptedCopies() throws {
        try database.write { db in
            try db.execute(sql: """
                UPDATE localCopy SET state = 'failed', nextAttemptAt = NULL, reason = 'This Mac or Album stopped while it was made.'
                WHERE state = 'interrupted' AND interruptions >= ?
                """, arguments: [LocalCopies.mostInterruptions])
        }
    }

    /// Photos whose editing copy is on this Mac and not on its way to every one of these places, newest first. The copy of a
    /// photo goes to a place only after its original: it is worth nothing without it.
    func copiesToUpload(destinationIDs: [String], limit: Int) throws -> [Int64] {
        guard !destinationIDs.isEmpty, limit > 0 else { return [] }
        let missing = destinationIDs.map { _ in """
            (NOT EXISTS (SELECT 1 FROM uploadJob job WHERE job.assetID = asset.id AND job.role = 'editing'
                           AND job.destinationID = ? AND job.status <> 'retired')
             AND EXISTS (SELECT 1 FROM uploadJob job WHERE job.assetID = asset.id AND job.role = 'original'
                           AND job.destinationID = ? AND job.status = 'verified'))
            """ }.joined(separator: " OR ")
        var arguments = StatementArguments(destinationIDs.flatMap { [$0, $0] })
        arguments += [limit]
        return try database.read { db in
            try Int64.fetchAll(db, sql: """
                SELECT asset.id FROM localCopy copy CROSS JOIN asset ON asset.id = copy.assetID
                WHERE copy.state = 'ready' AND asset.kind = 'photo' AND asset.deletedAt IS NULL AND asset.purgedAt IS NULL
                  AND asset.aiHeld = 0 AND (\(missing))
                ORDER BY \(AssetOrder.newestFirst.sql()) LIMIT ?
                """, arguments: arguments)
        }
    }

    /// Editing copies on their way, per place.
    func openCopyUploads() throws -> [String: Int] {
        try database.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT destinationID, COUNT(*) AS n FROM uploadJob
                WHERE role = 'editing' AND status NOT IN ('verified', 'retired', 'cancelled', 'unchecked') GROUP BY destinationID
                """)
            return Dictionary(uniqueKeysWithValues: rows.map { ($0["destinationID"], $0["n"]) })
        }
    }

    /// Uploads of editing copies whose encrypted file is gone or changed: they never come to an end. Without this row the copy
    /// is encrypted and sent again. (After a move of the place the worker looks there first.)
    func retireCopiesWithoutFile(now: Date) throws {
        let open = try database.read { db in
            try UploadJob.fetchAll(db, sql: """
                SELECT * FROM uploadJob WHERE role = 'editing' AND status IN ('pending', 'failed')
                  AND COALESCE(lastError, '') NOT LIKE ? || '%'
                """, arguments: [Self.relocatedMarker])
        }
        for job in open {
            let size = try? FileManager.default.attributesOfItem(atPath: job.localFile)[.size] as? Int64
            guard size != job.byteCount, let id = job.id else { continue }
            try retireJob(id: id, reason: "Retired: the encrypted file on this Mac is gone.", now: now)
        }
    }

    // MARK: - Damaged originals

    func noteDamagedOriginal(assetID: Int64, now: Date) throws {
        try database.write { db in
            try db.execute(sql: """
                INSERT OR IGNORE INTO damagedOriginal (assetID, foundAt) SELECT id, ? FROM asset WHERE id = ?
                """, arguments: [now, assetID])
        }
    }

    func isDamagedOriginal(assetID: Int64) throws -> Bool {
        try database.read { db in try Self.exists(db, "SELECT 1 FROM damagedOriginal WHERE assetID = ?", assetID) }
    }

    // MARK: - Photos that a place lacks

    /// The original of a photo is on this Mac again: the uploads to a new location that waited for it can go on.
    func checkRelocatedAgain(assetID: Int64) throws {
        try database.write { db in
            try db.execute(sql: """
                UPDATE uploadJob SET nextAttemptAt = NULL
                WHERE assetID = ? AND status = 'pending' AND nextAttemptAt >= ? AND lastError LIKE ? || '%'
                """, arguments: [assetID, attentionDate, Self.relocatedMarker])
        }
    }

    /// Photos whose original is only in the backup and that lack a complete pair at one of these places, with no upload on its
    /// way: the original has to come back once, so that this place gets it too.
    func onlyInBackupAndNotEverywhere(destinationIDs: [String], limit: Int) throws -> [Int64] {
        guard let backedUp = Self.pairsCondition(destinationIDs: destinationIDs) else { return [] }
        return try database.read { db in
            try Int64.fetchAll(db, sql: """
                SELECT asset.id FROM asset
                WHERE asset.localPath IS NULL AND asset.deletedAt IS NULL AND asset.purgedAt IS NULL AND asset.aiHeld = 0
                  AND asset.id NOT IN (SELECT assetID FROM recoveryItem WHERE state <> 'done')
                  AND asset.id NOT IN (SELECT assetID FROM leavingOriginal)
                  AND EXISTS (SELECT 1 FROM uploadJob job WHERE job.assetID = asset.id AND job.role = 'original'
                                AND job.status = 'verified')
                  AND NOT (\(backedUp.sql))
                  AND NOT EXISTS (SELECT 1 FROM uploadJob job WHERE job.assetID = asset.id AND job.role IN ('original', 'sidecar')
                                    AND job.status NOT IN ('verified', 'retired', 'cancelled')
                                    AND (job.nextAttemptAt IS NULL OR job.nextAttemptAt < ?))
                ORDER BY asset.id LIMIT ?
                """, arguments: backedUp.arguments + [attentionDate, limit])
        }
    }

    /// Photos without a file on this Mac whose original is in this place, and in none of the others.
    func originalsOnly(in place: String, besides others: [String]) throws -> [Int64] {
        try database.read { db in
            let isElsewhere = others.isEmpty ? "0" : "job.destinationID IN (\(others.map { _ in "?" }.joined(separator: ", ")))"
            return try Int64.fetchAll(db, sql: """
                SELECT asset.id FROM asset
                WHERE asset.localPath IS NULL AND asset.deletedAt IS NULL AND asset.purgedAt IS NULL
                  AND EXISTS (SELECT 1 FROM uploadJob job WHERE job.assetID = asset.id AND job.role = 'original'
                                AND job.status = 'verified' AND job.destinationID = ?)
                  AND NOT EXISTS (SELECT 1 FROM uploadJob job WHERE job.assetID = asset.id AND job.role = 'original'
                                    AND job.status = 'verified' AND \(isElsewhere))
                ORDER BY asset.id
                """, arguments: StatementArguments([place] + others))
        }
    }

    /// Every place has its original and its details file, verified.
    private static func pairsCondition(destinationIDs: [String]) -> (sql: String, arguments: StatementArguments)? {
        let ids = Array(Set(destinationIDs)).sorted()
        guard !ids.isEmpty else { return nil }
        return ("""
            (SELECT COUNT(DISTINCT job.destinationID || '|' || job.role) FROM uploadJob job
             WHERE job.assetID = asset.id AND job.status = 'verified' AND job.role IN ('original', 'sidecar')
               AND job.destinationID IN (\(Array(repeating: "?", count: ids.count).joined(separator: ", ")))) = ?
            """, StatementArguments(ids) + [ids.count * 2])
    }

    // MARK: - Counts

    func spaceCounts() throws -> SpaceCounts {
        try database.read { db in
            var counts = SpaceCounts()
            guard let row = try Row.fetchOne(db, sql: """
                SELECT COALESCE(SUM(CASE WHEN localPath IS NOT NULL THEN byteSize END), 0) AS used,
                       COALESCE(SUM(localPath IS NOT NULL AND deletedAt IS NULL), 0) AS here,
                       COALESCE(SUM(localPath IS NULL AND deletedAt IS NULL AND purgedAt IS NULL AND EXISTS (
                           SELECT 1 FROM uploadJob job WHERE job.assetID = asset.id AND job.role = 'original'
                             AND job.status IN ('verified', 'unchecked'))), 0) AS away,
                       COALESCE(SUM(kind = 'photo' AND deletedAt IS NULL AND copy.state = 'ready'), 0) AS ready,
                       COALESCE(SUM(kind = 'photo' AND deletedAt IS NULL AND COALESCE(copy.state, '') <> 'impossible'), 0) AS possible,
                       COALESCE(SUM(deletedAt IS NULL AND localPath IS NOT NULL AND copy.state = 'impossible'), 0) AS stays,
                       COALESCE(SUM(kind = 'video' AND deletedAt IS NULL AND localPath IS NOT NULL AND copy.state = 'failed'), 0)
                           AS videos,
                       COALESCE(SUM(kind = 'photo' AND deletedAt IS NULL AND localPath IS NOT NULL AND copy.state = 'failed'
                           AND copy.interruptions >= ?), 0) AS photos,
                       COALESCE(SUM(CASE WHEN copy.state = 'ready' THEN copy.byteCount END), 0) AS copiesBytes
                FROM asset LEFT JOIN localCopy copy ON copy.assetID = asset.id WHERE purgedAt IS NULL
                """, arguments: [LocalCopies.mostInterruptions])
            else { return counts }
            counts.usedBytes = row["used"]
            counts.originalsHere = row["here"]
            counts.originalsOnlyInBackup = row["away"]
            counts.copiesReady = row["ready"]
            counts.copiesPossible = row["possible"]
            counts.originalsWithoutCopy = row["stays"]
            counts.failedVideos = row["videos"]
            counts.failedPhotos = row["photos"]
            counts.copiesBytes = row["copiesBytes"]
            counts.damagedNames = try String.fetchAll(db, sql: """
                SELECT originalName FROM damagedOriginal JOIN asset ON asset.id = damagedOriginal.assetID
                WHERE asset.deletedAt IS NULL AND asset.localPath IS NOT NULL ORDER BY foundAt, asset.id
                """)
            return counts
        }
    }

    // MARK: - Cards

    /// Album deleted this file from its card.
    func noteCleaned(cardFileIDs: [Int64], at date: Date) throws {
        guard !cardFileIDs.isEmpty else { return }
        try database.write { db in
            for id in cardFileIDs {
                try db.execute(sql: "UPDATE cardFile SET cleanedAt = ? WHERE id = ?", arguments: [date, id])
            }
        }
    }
}
