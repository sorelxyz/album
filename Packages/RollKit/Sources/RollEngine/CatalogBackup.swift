import Foundation
import RollCore
import RollCrypto

/// Encrypted catalog snapshots: `VACUUM INTO` a plain copy in staging, encrypt it to every recipient,
/// remove the plain copy, and enqueue a `snapshot` job on every destination under a new key
/// `catalog/roll-<yyyyMMdd-HHmmss>-<4 base32>.sqlite.age`.
struct CatalogBackup: Sendable {
    static let interval: TimeInterval = 24 * 3600

    let catalog: Catalog
    let staging: StagingStore
    let clock: @Sendable () -> Date

    /// Returns the time of the snapshot, or nil when there are no keys, no destinations or no photos: an empty catalog must
    /// never be the newest copy of a library.
    @discardableResult
    func run(recipients: [AgeRecipient], destinationIDs: [String]) throws -> Date? {
        guard !recipients.isEmpty, !destinationIDs.isEmpty, try catalog.hasAssets() else { return nil }
        let now = clock()
        let suffix = RemoteID.randomSuffix(4)
        // A recovery takes the copy with the latest name. So each name is later than the one before, also for two copies in
        // one second and after the clock of this Mac went back.
        let named = max(now, try catalog.lastCatalogCopyDate().map { $0.addingTimeInterval(1) } ?? now)
        let key = RemoteKeys.snapshot(at: named, suffix: suffix)
        let name = "catalog-\(RemoteKeys.stamp(named))-\(suffix)"
        try FileManager.default.createDirectory(at: staging.directory, withIntermediateDirectories: true)
        // The plain copy carries `.partial` in its name, so a crash leaves it for the start-up sweep.
        let plain = staging.directory.appendingPathComponent("\(name).sqlite.partial")
        let encrypted = staging.directory.appendingPathComponent("\(name).sqlite.age")
        try? FileManager.default.removeItem(at: plain)
        defer { try? FileManager.default.removeItem(at: plain) }
        // Read before the copy: a purge that comes in between is in the copy, but the copy does not count for it.
        let lastDeletionID = try catalog.lastDeletionID()
        try catalog.snapshot(to: plain)
        _ = try Age.encrypt(file: plain, to: encrypted, recipients: recipients)
        try staging.enqueueObject(
            file: encrypted, role: .snapshot, key: key, destinationIDs: destinationIDs, now: now,
            catalogCopy: CatalogCopyNote(remoteKey: key, lastDeletionID: lastDeletionID, takenAt: now))
        return now
    }
}
