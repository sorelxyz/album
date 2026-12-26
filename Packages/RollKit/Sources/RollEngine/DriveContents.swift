import Foundation
import GRDB
import RollCore
import RollSync

/// Compares what is on a drive with what the catalog knows of it, by name and size. The user can empty the backup folder,
/// or make a new one with the same name, while the app does not see the drive.
enum DriveContents {
    /// The verified jobs of `destination` whose file is not there, or has another size. Throws when a folder cannot be
    /// read: that is no answer. `touch` is called after each folder.
    static func missing(
        at destination: any Destination, catalog: Catalog, touch: @Sendable () -> Void
    ) async throws -> [Int64] {
        // The catalog first: a file that is verified after this is newer than the look at the drive.
        let known = try catalog.verifiedObjects(destinationID: destination.id)
        var missing: [Int64] = []
        for (folder, objects) in Dictionary(grouping: known, by: \.folder).sorted(by: { $0.key < $1.key }) {
            let there = Dictionary(
                try await destination.list(prefix: folder).map { ($0.key, $0.size) }, uniquingKeysWith: { first, _ in first })
            missing += objects.filter { there[$0.key] != $0.size }.map(\.jobID)
            touch()
        }
        return missing
    }
}

/// An object that was verified at a place.
struct VerifiedObject: Sendable {
    var jobID: Int64
    var key: String
    var size: Int64
    /// `2026/12/` of `2026/12/a.age`.
    var folder: String { key.lastIndex(of: "/").map { String(key[...$0]) } ?? "" }
}

extension Catalog {
    /// Without the files that were deleted for good, and without the copies of the daily key with an old passphrase
    /// (`KeyRemoval`): they are on their way out.
    func verifiedObjects(destinationID: String) throws -> [VerifiedObject] {
        try database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT id, remoteKey, byteCount FROM uploadJob
                WHERE destinationID = ? AND status = 'verified'
                  AND (assetID IS NULL OR assetID NOT IN (SELECT id FROM asset WHERE purgedAt IS NOT NULL))
                  AND remoteKey NOT IN (SELECT remoteKey FROM keyRemoval WHERE destinationID = ?)
                """, arguments: [destinationID, destinationID]
            ).map { VerifiedObject(jobID: $0["id"], key: $0["remoteKey"], size: $0["byteCount"]) }
        }
    }

    /// Jobs whose file is not on the drive any more wait again, as after a move (`resetJobsForNewLocation`): the file is
    /// looked for once more, and copied again under a new key when it is not there. A photo in Recently Deleted gets its
    /// copy when it is restored.
    func resetMissing(jobIDs: [Int64], place: String, now: Date) throws {
        guard !jobIDs.isEmpty else { return }
        let reason = Self.relocatedMarker + "This file was not on \(place) any more; it is copied again."
        try database.write { db in
            for id in jobIDs {
                try db.execute(sql: """
                    UPDATE uploadJob
                    SET lastError = ? || status || '] ' || ?, status = 'cancelled', resumeState = NULL, attempts = 0,
                        nextAttemptAt = NULL, updatedAt = ?
                    WHERE id = ? AND status = 'verified'
                      AND assetID IN (SELECT id FROM asset WHERE deletedAt IS NOT NULL AND purgedAt IS NULL)
                    """, arguments: [Self.cancelledMarker, reason, now, id])
                try db.execute(sql: """
                    UPDATE uploadJob
                    SET lastError = ?, status = 'pending', resumeState = NULL, attempts = 0, nextAttemptAt = NULL,
                        updatedAt = ?
                    WHERE id = ? AND status = 'verified'
                      AND (assetID IS NULL OR assetID NOT IN (SELECT id FROM asset WHERE deletedAt IS NOT NULL))
                    """, arguments: [reason, now, id])
            }
        }
    }
}

extension Engine {
    /// The places whose verified files count now. A drive that was away, or was just chosen, counts again after its files
    /// were compared with the catalog.
    var confirmedIDs: [String] {
        currentConfig.destinations.map(\.id).filter { drive(id: $0)?.needsCheck != true }
    }

    /// Every drive that is a backup place.
    var drives: [any PlaceThatComesAndGoes] { currentConfig.destinations.compactMap { drive(id: $0.id) } }

    func drive(id: String) -> (any PlaceThatComesAndGoes)? { destination(id: id) as? any PlaceThatComesAndGoes }
}
