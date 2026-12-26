import Foundation
import RollCore

// MARK: - Import cancel and drag-in

/// One import of dropped files: what it found and what became assets. Kept in memory while the engine runs, so
/// the backup screen can count its files as for a card.
struct FileImportSession: Sendable {
    /// Supported files found in the drop.
    var total: Int
    /// Dropped files Roll does not import.
    var unsupported: Int
    /// New assets, in import order.
    var assetIDs: [Int64] = []
    /// Files skipped because their content was in Roll already.
    var duplicates = 0
    /// Files done so far (imported, duplicate or failed).
    var done = 0
    /// False once the import ended (finished, failed or cancelled).
    var running = true

    /// Files that this import adds to Roll: its new assets, and while it runs the files still to copy.
    var kept: Int { assetIDs.count + (running ? max(0, total - done) : 0) }
}

extension Engine {
    /// The `CardImportStatus` of a drop: its assets on this Mac and fully backed up. Nothing is deletable and there
    /// are no older files: a drop has no card.
    func fileImportStatus(_ session: FileImportSession) async -> CardImportStatus {
        let catalog = self.catalog
        let ids = confirmedIDs
        let assetIDs = session.assetIDs
        let kept = session.kept
        return await Task.detached(priority: .utility) {
            var localVerified = 0
            var fullyBackedUp = 0
            for assetID in assetIDs {
                guard let asset = try? catalog.asset(id: assetID) else { continue }
                if asset.localVerified { localVerified += 1 }
                if BackupRule.bothCopiesConfigured(ids),
                   (try? catalog.isFullyBackedUp(assetID: assetID, destinationIDs: ids)) == true {
                    fullyBackedUp += 1
                }
            }
            return CardImportStatus(
                kept: kept, localVerified: localVerified, fullyBackedUp: fullyBackedUp, deletableNow: 0,
                olderBackedUp: 0, olderBackedUpSince: nil)
        }.value
    }
}
