import Foundation
// See `CatalogQueries.swift`: writes that must be one transaction.
import GRDB
import RollCore

/// A copy of the daily key with an old passphrase that must go from one place (table `keyRemoval`). The other places of
/// the backup keep their own row.
struct KeyRemoval: Codable, Sendable, Hashable, FetchableRecord, MutablePersistableRecord {
    static let databaseTableName = "keyRemoval"

    var id: Int64?
    var destinationID: String
    var remoteKey: String
    var status: RemoteDeletion.Status = .pending
    /// Not tried before this time (the end of the Object Lock retention, as far as Album knows).
    var eligibleAt: Date
    var lastError: String?
    var updatedAt: Date
}

// MARK: - Load

extension Catalog {
    /// Removes the photos and the uploads with a name that no version of Album has made, and returns the ids of these photos. Paths are
    /// made from these names, and files are removed there.
    func removeForeignNames(isValid: (String) -> Bool) throws -> Set<String> {
        try database.write { db in
            var foreign: Set<String> = []
            for row in try Row.fetchAll(db, sql: "SELECT id, remoteID FROM asset") where !isValid(row["remoteID"]) {
                let id: Int64 = row["id"]
                foreign.insert(row["remoteID"])
                for table in ["uploadJob", "remoteDeletion"] {
                    try db.execute(sql: "DELETE FROM \(table) WHERE assetID = ?", arguments: [id])
                }
                try db.execute(sql: "DELETE FROM asset WHERE id = ?", arguments: [id])
            }
            for key in try String.fetchAll(db, sql: "SELECT DISTINCT remoteKey FROM uploadJob WHERE assetID IS NOT NULL")
            where !isValid(BackupListing.id(ofName: RemoteKeys.name(ofKey: key))) {
                try db.execute(sql: "DELETE FROM uploadJob WHERE remoteKey = ?", arguments: [key])
            }
            return foreign
        }
    }

    /// Clears what belongs to the Mac that made this copy: file paths, the marks "on this Mac", open upload states, held AI
    /// edits, stale thumbnails, and its own recovery. Recently Deleted starts its 30 days again. Rows of purged photos stay as they are,
    /// so these never come back. Returns the photos that were in a cloud at some time.
    func clearOldMac(now: Date) throws -> Set<Int64> {
        try database.write { db in
            let seen = try Int64.fetchAll(db, sql: """
                SELECT assetID FROM uploadJob
                WHERE assetID IS NOT NULL AND role = 'original'
                  AND (status IN ('verified', 'unchecked') OR lastError LIKE ? OR lastError LIKE ?)
                UNION SELECT assetID FROM recoveryItem WHERE state = 'waiting' AND reason <> 'neverUploaded'
                """, arguments: ["\(Self.cancelledMarker)verified]%", Self.relocatedMarker + "%"])
            try db.execute(sql: "UPDATE asset SET localPath = NULL, localVerified = 0, aiHeld = 0")
            try db.execute(sql: "UPDATE asset SET deletedAt = ? WHERE deletedAt IS NOT NULL AND purgedAt IS NULL", arguments: [now])
            // The copies of the catalog, the keys and the library information get rows of this Mac.
            try db.execute(sql: "DELETE FROM uploadJob WHERE assetID IS NULL")
            try db.execute(sql: "UPDATE uploadJob SET localFile = '', resumeState = NULL")
            try db.execute(sql: """
                UPDATE uploadJob SET status = 'unchecked', attempts = 0, nextAttemptAt = NULL, lastError = NULL
                WHERE status <> 'retired' AND assetID IN (SELECT id FROM asset WHERE purgedAt IS NULL)
                """)
            // A removal of the old Mac too: this Mac decides about the copies of old passphrases itself.
            for table in ["editThumbnailStale", "recoveryItem", "placeCheck", "catalogCopy", "libraryInfo", "keyRemoval"] {
                try db.execute(sql: "DELETE FROM \(table)")
            }
            // What the later tables say on a new Mac:
            // `share`, `shareItem` and `shareFile` stay: the links of the old Mac can be changed and stopped here, and one that was
            // being stopped goes on.
            // `localCopy`: the small copies of the old Mac are not here. A photo without a row gets its editing copy again, from a
            // cloud or from its original. the other three speak of files in the old library folder.
            for table in ["localCopy", "leavingOriginal", "damagedOriginal", "refusedRemoval"] {
                try db.execute(sql: "DELETE FROM \(table)")
            }
            return Set(seen)
        }
    }

    /// The last remote deletion in this catalog (0 without any).
    func lastDeletionID() throws -> Int64 {
        try database.read { db in try Int64.fetchOne(db, sql: "SELECT MAX(id) FROM remoteDeletion") ?? 0 }
    }

    /// What the page before a recovery shows of a catalog copy. Photos in Recently Deleted are not counted.
    func libraryCounts() throws -> (photos: Int, videos: Int, collections: Int, edits: Int, people: Int) {
        try database.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT (SELECT COUNT(*) FROM asset WHERE deletedAt IS NULL AND kind = 'photo') AS photos,
                       (SELECT COUNT(*) FROM asset WHERE deletedAt IS NULL AND kind = 'video') AS videos,
                       (SELECT COUNT(*) FROM collection) AS collections,
                       (SELECT COUNT(*) FROM edit JOIN asset ON asset.id = edit.assetID WHERE asset.deletedAt IS NULL) AS edits,
                       (SELECT COUNT(*) FROM person WHERE name IS NOT NULL AND hidden = 0) AS people
                """)
            return (row?["photos"] ?? 0, row?["videos"] ?? 0, row?["collections"] ?? 0, row?["edits"] ?? 0, row?["people"] ?? 0)
        }
    }
}

// MARK: - Catalog copies and purges

/// A catalog copy that knows every remote deletion up to `lastDeletionID`. Its row is written in the transaction of its uploads
/// (`enqueueAll`): a row alone would name an object that nobody ever sends.
struct CatalogCopyNote: Sendable {
    var remoteKey: String
    var lastDeletionID: Int64
    var takenAt: Date

    func save(_ db: Database) throws {
        try db.execute(
            sql: "INSERT OR REPLACE INTO catalogCopy (remoteKey, lastDeletionID, takenAt) VALUES (?, ?, ?)",
            arguments: [remoteKey, lastDeletionID, takenAt])
    }
}

extension Catalog {
    /// The newest remote deletion that a catalog copy in a cloud knows: only up to this one may a purge delete in the
    /// clouds, so that no copy brings a photo back whose objects are gone.
    func lastDeletionInACloud() throws -> Int64 {
        try database.read { db in
            try Int64.fetchOne(db, sql: """
                SELECT MAX(known) FROM (
                    SELECT knownDeletionID AS known FROM libraryInfo
                    UNION ALL
                    SELECT copy.lastDeletionID FROM catalogCopy copy JOIN uploadJob job ON job.remoteKey = copy.remoteKey
                    WHERE job.role = 'snapshot' AND job.status = 'verified')
                """) ?? 0
        }
    }

    func hasVerifiedJob(remoteKey: String) throws -> Bool {
        try database.read { db in
            try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM uploadJob WHERE remoteKey = ? AND status = 'verified')",
                arguments: [remoteKey]) ?? false
        }
    }

    /// Catalog copies and library information that wait only for word about the active Mac are due now. True when there were any.
    /// `isAsked`: also those whose last upload failed, but not what waits for the user.
    func releaseWaitingUploads(isAsked: Bool = false) throws -> Bool {
        let waiting = "role IN ('snapshot', 'library') AND nextAttemptAt < ? AND " + (isAsked
            ? "status IN ('pending', 'failed') AND instr(COALESCE(lastError, ''), ?) <> 1" : "status = 'pending' AND lastError IS NULL")
        let arguments: StatementArguments = isAsked ? [attentionDate, Self.authenticationMarker] : [attentionDate]
        return try database.write { db in
            try db.execute(sql: "UPDATE uploadJob SET nextAttemptAt = NULL WHERE \(waiting)", arguments: arguments)
            return db.changesCount > 0
        }
    }

    /// The object name of the newest catalog copy that this Mac made. An earlier version could stop between the two rows of a copy:
    /// a name without an upload is no copy.
    func newestCatalogCopy() throws -> String? {
        try database.read { db in
            try String.fetchOne(db, sql: """
                SELECT MAX(copy.remoteKey) FROM catalogCopy copy
                WHERE EXISTS (SELECT 1 FROM uploadJob job WHERE job.remoteKey = copy.remoteKey)
                """)
        }
    }

    /// The time in the latest name of a catalog copy that this Mac made.
    func lastCatalogCopyDate() throws -> Date? {
        try database.read { db in
            // The names sort by their time.
            try String.fetchOne(db, sql: "SELECT MAX(remoteKey) FROM uploadJob WHERE role = 'snapshot'")
        }.flatMap(RemoteKeys.snapshotDate)
    }

    /// True when a catalog copy that knows the deletion is on its way to a cloud.
    func hasOpenCopy(knowingDeletion id: Int64) throws -> Bool {
        try database.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS (
                    SELECT 1 FROM catalogCopy copy JOIN uploadJob job ON job.remoteKey = copy.remoteKey
                    WHERE copy.lastDeletionID >= ? AND job.status NOT IN ('retired', 'cancelled'))
                """, arguments: [id]) ?? false
        }
    }

    /// For a library from before this rule: its catalog copies say in their name when they were made, and a purged photo
    /// when it was purged. Returns the newest remote deletion that a verified copy knows.
    func deletionsKnownBeforeRecovery() throws -> Int64 {
        let copies = try database.read { db in
            try String.fetchAll(db, sql: "SELECT remoteKey FROM uploadJob WHERE role = 'snapshot' AND status = 'verified'")
        }
        guard let newest = copies.compactMap(RemoteKeys.snapshotDate).max() else { return 0 }
        return try database.read { db in
            // The rows are in the order of the purges: the first one that the copy does not know ends the search.
            try Int64.fetchOne(db, sql: """
                SELECT MAX(id) FROM remoteDeletion WHERE id < COALESCE(
                    (SELECT MIN(deletion.id) FROM remoteDeletion deletion JOIN asset ON asset.id = deletion.assetID
                     WHERE asset.purgedAt >= ?), 9223372036854775807)
                """, arguments: [newest]) ?? 0
        }
    }
}

// MARK: - Checked objects

extension Catalog {
    /// True when the catalog knows objects at this place that a recovery found.
    func hasFoundObjects(destinationID: String) throws -> Bool {
        try database.read { db in
            try Bool.fetchOne(
                db, sql: "SELECT EXISTS (SELECT 1 FROM uploadJob WHERE destinationID = ? AND status = 'unchecked')",
                arguments: [destinationID]) ?? false
        }
    }

    /// When the next photo of a recovery is tried again.
    func nextRecoveryAttempt() throws -> Date? {
        try database.read { db in
            try Date.fetchOne(db, sql: "SELECT MIN(nextAttemptAt) FROM recoveryItem WHERE state IN ('fill', 'check') OR needsCheck")
        }
    }

    /// The object of an `unchecked` row was checked and is what it must be. The date of the row stays: it says when the
    /// object was uploaded, as far as the catalog knows.
    func confirm(_ job: UploadJob) throws {
        try database.write { db in
            try db.execute(sql: """
                UPDATE uploadJob SET status = 'verified', byteCount = ?, sha256Hex = ?, crc64 = ?, lastError = NULL
                WHERE id = ? AND remoteKey = ? AND destinationID = ? AND status = 'unchecked'
                """, arguments: [job.byteCount, job.sha256Hex, job.crc64, job.id, job.remoteKey, job.destinationID])
        }
    }

    /// The object is missing or damaged in its place: the photo gets a new pair there.
    func giveUp(_ job: UploadJob, reason: String, now: Date) throws {
        try database.write { db in
            try db.execute(sql: """
                UPDATE uploadJob SET status = 'retired', lastError = ?, updatedAt = ?
                WHERE id = ? AND remoteKey = ? AND destinationID = ? AND status IN ('unchecked', 'verified')
                """, arguments: [reason, now, job.id, job.remoteKey, job.destinationID])
        }
    }

    /// What the originals on this Mac need when this photo gets its turn. The `claimed` ones are on their way. The newer ones that
    /// are due go first, as far as they fit into the limit, also when this photo asks before them.
    func originalBytes(before assetID: Int64, claimed: [SpaceClaims.Amount], limit: Int64, now: Date) throws -> Int64 {
        let ids = claimed.compactMap(\.assetID)
        let others = "asset.id NOT IN (\(ids.map(String.init).joined(separator: ", ")))"
        func turn(_ table: String) -> String {
            "(\(table).deletedAt IS NULL, \(table).captureDate, COALESCE(\(table).aiSourceID, \(table).id), -\(table).id)"
        }
        return try database.read { db in
            // An original that was just stored can still have its claim.
            var used = try Int64.fetchOne(
                db, sql: "SELECT COALESCE(SUM(byteSize), 0) FROM asset WHERE localPath IS NOT NULL AND \(others)") ?? 0
            used += claimed.reduce(0) { $0 + $1.originals }
            guard let size = try Int64.fetchOne(db, sql: "SELECT byteSize FROM asset WHERE id = ?", arguments: [assetID]) else { return used }
            let newer = try Int64.fetchCursor(db, sql: """
                SELECT asset.byteSize FROM recoveryItem item JOIN asset ON asset.id = item.assetID JOIN asset this ON this.id = ?
                WHERE item.state = 'fill' AND asset.localPath IS NULL AND asset.purgedAt IS NULL AND asset.id <> this.id AND \(others)
                  AND (item.nextAttemptAt IS NULL OR item.nextAttemptAt <= ?)
                  AND (item.wantedAt IS NOT NULL OR \(turn("asset")) > \(turn("this")))
                ORDER BY item.wantedAt IS NULL, asset.deletedAt IS NOT NULL, \(AssetOrder.newestFirst.sql())
                """, arguments: [assetID, now])
            while used + size <= limit, let next = try newer.next() {
                if used + next <= limit { used += next }
            }
            return used
        }
    }

    /// Checksums that a download gave, for the rows of the same object that have none.
    func noteChecksums(of job: UploadJob) throws {
        try database.write { db in
            try db.execute(sql: """
                UPDATE uploadJob SET byteCount = ?, sha256Hex = ?, crc64 = ?
                WHERE remoteKey = ? AND assetID = ? AND status = 'unchecked' AND (sha256Hex = '' OR id = ?)
                """, arguments: [job.byteCount, job.sha256Hex, job.crc64, job.remoteKey, job.assetID, job.id])
        }
    }

    /// Photos and videos of the library, and how many of them have a complete pair at each place.
    func photosFound(destinationIDs: [String]) throws -> (all: Int, found: [String: Int]) {
        try database.read { db in
            let all = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM asset WHERE deletedAt IS NULL") ?? 0
            var found: [String: Int] = [:]
            for id in destinationIDs {
                found[id] = try Int.fetchOne(db, sql: """
                    SELECT COUNT(*) FROM asset a WHERE a.deletedAt IS NULL AND 2 = (
                        SELECT COUNT(DISTINCT role) FROM uploadJob j
                        WHERE j.assetID = a.id AND j.destinationID = ? AND j.role IN ('original', 'sidecar')
                          AND j.status IN ('verified', 'unchecked'))
                    """, arguments: [id]) ?? 0
            }
            return (all, found)
        }
    }

    /// True while an original or details file of this Mac still waits for its upload.
    func hasOpenPhotoUploads() throws -> Bool {
        try database.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM uploadJob WHERE assetID IS NOT NULL AND role <> 'editing'
                               AND status IN ('pending', 'uploading', 'uploaded', 'failed'))
                """) ?? false
        }
    }
}

// MARK: - Old copies of the daily key

extension Catalog {
    /// The text of the row of a passphrase copy that is in the backup and that this Mac did not open. Such a copy goes nowhere
    /// else, its number is taken, and it may go when this Mac made a newer one.
    static let unopenedCopy = "Retired: this Mac did not open this copy of the key."
    /// The text of the row of such a copy that is not in its place any more.
    static let goneCopy = "Retired: this copy of the key is not in this place."
    /// The text of the row of a copy whose name another file has.
    static let takenName = "Retired: another file has this name."

    /// Remembers which passphrase copies of the daily key a backup has. `copies` is the number of each one with the places that
    /// have it, `opened` the one that this Mac opened. That one is not put back where a newer one replaced it. A copy with a number
    /// that Album does not give replaced nothing.
    func noteKeyCopies(_ copies: [String: Set<String>], opened: Int?, recipient: String, now: Date) throws {
        let numbers = Dictionary(
            uniqueKeysWithValues: copies.keys.compactMap { key in KeyObjects.number(of: key, recipient: recipient).map { (key, $0) } })
        func note(_ key: String, at place: String, _ text: String, in db: Database) throws {
            var row = UploadJob(
                assetID: nil, role: .key, destinationID: place, remoteKey: key, localFile: "", byteCount: 0, sha256Hex: "",
                crc64: 0, status: .retired, lastError: text, updatedAt: now)
            try row.insert(db, onConflict: .ignore)
        }
        try database.write { db in
            for (key, number) in numbers where number != opened {
                for place in copies[key] ?? [] { try note(key, at: place, Self.unopenedCopy, in: db) }
            }
            guard let opened else { return }
            let own = KeyObjects.passphraseCopy(recipient: recipient, number: opened)
            for place in Set(copies.values.joined()).subtracting(copies[own] ?? [])
            where numbers.contains(where: {
                $0.value > opened && KeyObjects.isUsual($0.value) && copies[$0.key]?.contains(place) == true
            }) {
                try note(own, at: place, "Retired: a newer passphrase replaced this copy.", in: db)
            }
        }
    }

    /// `names` are all passphrase copies at a place, and this Mac opened none of them.
    func noteUnopenedCopies(_ names: [String], at place: String, now: Date) throws {
        try database.write { db in
            let rows = UploadJob.filter(Column("destinationID") == place && Column("role") == ObjectRole.key.rawValue)
                .filter(Column("status") == UploadStatus.retired.rawValue)
            try rows.filter(Column("lastError") == Self.unopenedCopy && !names.contains(Column("remoteKey")))
                .updateAll(db, Column("lastError").set(to: Self.goneCopy))
            try rows.filter(Column("lastError") == Self.goneCopy && names.contains(Column("remoteKey")))
                .updateAll(db, Column("lastError").set(to: Self.unopenedCopy))
            for name in names {
                var row = UploadJob(
                    assetID: nil, role: .key, destinationID: place, remoteKey: name, localFile: "", byteCount: 0, sha256Hex: "",
                    crc64: 0, status: .retired, lastError: Self.unopenedCopy, updatedAt: now)
                try row.insert(db, onConflict: .ignore)
            }
        }
    }

    /// Every row of a copy of the daily key at a place, also the retired ones: their names are taken.
    func keyJobs(destinationID: String) throws -> [UploadJob] {
        try database.read { db in
            try UploadJob.filter(Column("destinationID") == destinationID && Column("role") == ObjectRole.key.rawValue)
                .order(Column("id")).fetchAll(db)
        }
    }

    /// The object of a verified copy of the daily key is damaged now: another one takes its place.
    func retireVerifiedKeyCopy(id: Int64, now: Date) throws {
        try database.write { db in
            try db.execute(sql: """
                UPDATE uploadJob SET status = 'retired', lastError = 'Retired: this copy of the key does not open.', updatedAt = ?
                WHERE id = ? AND role = 'key'
                """, arguments: [now, id])
        }
    }

    func keyRemovals() throws -> [KeyRemoval] {
        try database.read { db in try KeyRemoval.order(Column("id")).fetchAll(db) }
    }

    func pendingKeyRemovals(destinationIDs: [String]) throws -> [KeyRemoval] {
        try keyRemovals().filter { $0.status == .pending && destinationIDs.contains($0.destinationID) }
    }

    /// Records a removal once. One that is recorded stays as it is.
    func addKeyRemoval(_ removal: KeyRemoval) throws {
        try database.write { db in
            var row = removal
            try row.insert(db, onConflict: .ignore)
        }
    }

    func update(_ removal: KeyRemoval) throws {
        try database.write { db in
            try removal.update(db)
            guard removal.status == .done else { return }
            // Never uploaded again, also not when its place moves.
            try db.execute(sql: """
                UPDATE uploadJob
                SET status = 'retired', lastError = 'Retired: a newer passphrase replaced this copy.', updatedAt = ?
                WHERE destinationID = ? AND remoteKey = ? AND role = 'key'
                """, arguments: [removal.updatedAt, removal.destinationID, removal.remoteKey])
        }
    }
}
