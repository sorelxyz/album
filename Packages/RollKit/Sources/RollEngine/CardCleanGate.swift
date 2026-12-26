import Foundation
import RollCore
import RollIngest

/// The rule for "safe": both fixed destinations, `hot` (backup place 1) and `cold` (backup place 2), are
/// configured, and the asset is verified on every configured destination. With only one of them saved, backups
/// run and nothing is safe: no card file is deleted and no local original is evicted.
public enum BackupRule {
    static let requiredDestinationIDs: Set<String> = ["hot", "cold"]

    /// True when `hot` and `cold` are both among `destinationIDs`.
    static func bothCopiesConfigured(_ destinationIDs: [String]) -> Bool {
        requiredDestinationIDs.isSubset(of: Set(destinationIDs))
    }

    /// How many of the two places are set up. With one, backups run and nothing counts as safe.
    public static func placesConfigured(_ destinationIDs: [String]) -> Int {
        requiredDestinationIDs.intersection(destinationIDs).count
    }

    /// The destinations whose verified jobs make an asset safe: every configured one when both copies are
    /// configured, else none (and an empty list is never backed up).
    static func safetyIDs(_ configured: [String]) -> [String] {
        bothCopiesConfigured(configured) ? configured : []
    }
}

/// Decides which card files may be deleted. A file is deletable only when:
/// - both fixed destinations `hot` and `cold` are configured (`BackupRule`),
/// - the catalog knows it (camera serial + quick key) with its content hash and asset,
/// - the asset's local copy is verified and still on disk with the right size, or its original left this Mac by the
///   space rule and both places have just confirmed it (`confirmed`),
/// - every configured destination has a `verified` job for both the original and the sidecar
///   (`Catalog.isFullyBackedUp`, which is false for an empty destination list),
/// - and the card file, read again from the card now, hashes to the recorded SHA-256.
enum CardCleanGate {
    static func deletableFiles(
        files: [CardMediaFile], cameraSerial: String, catalog: Catalog, destinationIDs: [String]
    ) throws -> (deletable: [CardMediaFile], refused: [CardMediaFile]) {
        var deletable: [CardMediaFile] = []
        var refused: [CardMediaFile] = []
        for file in files {
            if try isDeletable(file, cameraSerial: cameraSerial, catalog: catalog, destinationIDs: destinationIDs) {
                deletable.append(file)
            } else {
                refused.append(file)
            }
        }
        return (deletable, refused)
    }

    /// Every check except the fresh hash of the card file: the catalog, the local copy, every
    /// destination, and the card file's size. Returns the asset and its recorded hash when they pass.
    /// `importStatus` counts with this (cheap); `isDeletable` adds the hash before a delete, and asks for the confirmation
    /// of a photo whose original is not on this Mac.
    /// `found`: the asset that has the content of the file, when that was looked up (`InAlbum`). Nil: the one of its key.
    static func passesCatalogChecks(
        _ file: CardMediaFile, cameraSerial: String, catalog: Catalog, destinationIDs: [String], found: Int64? = nil
    ) throws -> (asset: Asset, hash: String)? {
        guard BackupRule.bothCopiesConfigured(destinationIDs),
              let (assetID, hash) = try recorded(file, cameraSerial: cameraSerial, catalog: catalog, found: found),
              let asset = try catalog.asset(id: assetID), asset.contentHash == hash,
              isHere(asset) || isOnlyInBackup(asset),
              let cardSize = (try? FileManager.default.attributesOfItem(atPath: file.url.path)[.size] as? NSNumber)?.int64Value,
              cardSize == asset.byteSize,
              try catalog.isFullyBackedUp(assetID: assetID, destinationIDs: destinationIDs)
        else { return nil }
        return (asset, hash)
    }

    private static func recorded(
        _ file: CardMediaFile, cameraSerial: String, catalog: Catalog, found: Int64?
    ) throws -> (assetID: Int64, hash: String)? {
        if let found { return try catalog.asset(id: found).map { (found, $0.contentHash) } }
        guard let known = try catalog.cardFile(cameraSerial: cameraSerial, quickKey: file.quickKey),
              let hash = known.contentHash, let assetID = known.assetID
        else { return nil }
        return (assetID, hash)
    }

    private static func isHere(_ asset: Asset) -> Bool {
        guard asset.localVerified, let path = asset.localPath,
              let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value
        else { return false }
        return size == asset.byteSize
    }

    private static func isOnlyInBackup(_ asset: Asset) -> Bool {
        asset.localPath == nil && asset.deletedAt == nil && asset.purgedAt == nil
    }

    /// The photo of a card file whose original is not on this Mac. The card file can be the last one outside of the backup.
    static func assetOnlyInBackup(
        _ file: CardMediaFile, cameraSerial: String, catalog: Catalog, found: Int64? = nil
    ) -> Int64? {
        guard let id = try? found ?? catalog.cardFile(cameraSerial: cameraSerial, quickKey: file.quickKey)?.assetID,
              let asset = try? catalog.asset(id: id), isOnlyInBackup(asset)
        else { return nil }
        return id
    }

    /// `confirmed`: says whether both places have just confirmed this photo.
    static func isDeletable(
        _ file: CardMediaFile, cameraSerial: String, catalog: Catalog, destinationIDs: [String], found: Int64? = nil,
        confirmed: (Asset) -> Bool = { _ in false }
    ) throws -> Bool {
        guard let (asset, hash) = try passesCatalogChecks(
            file, cameraSerial: cameraSerial, catalog: catalog, destinationIDs: destinationIDs, found: found),
              let assetID = asset.id
        else { return false }
        // Read the card file again, bypassing the cache, and compare with the recorded hash.
        guard let (cardHash, cardSize) = try? sha256Uncached(of: file.url),
              cardSize == asset.byteSize, cardHash == hash
        else { return false }
        guard try catalog.asset(id: assetID).map(isHere) == true || confirmed(asset) else { return false }
        // The hash takes time: check the backups once more just before the caller deletes.
        guard BackupRule.bothCopiesConfigured(destinationIDs) else { return false }
        return try catalog.isFullyBackedUp(assetID: assetID, destinationIDs: destinationIDs)
    }
}

/// Counts `CardImportStatus` for one card from the catalog.
enum CardStatusCounter {
    /// - `requested`: relative path → quick key of every file the user kept in this session (also
    ///   files no longer on the card, so cleaned files still count as kept and safe).
    /// - `imported`: relative paths imported (or found imported) in this session: `cleanCard` candidates.
    /// - `skipped`: relative paths the user skipped (never older, never deleted).
    /// - `withoutSerial`: what is known of files whose key alone is no proof (`SerialCheck`).
    static func status(
        files: [CardMediaFile], requested: [String: String], imported: Set<String>, skipped: Set<String>,
        withoutSerial: SerialCheck.Known, cameraSerial: String, catalog: Catalog, destinationIDs: [String]
    ) -> CardImportStatus {
        var localVerified = 0
        var fullyBackedUp = 0
        for (path, quickKey) in requested {
            let known = withoutSerial.kept.contains(path)
                ? withoutSerial.assets[path]
                : (try? catalog.cardFile(cameraSerial: cameraSerial, quickKey: quickKey))?.assetID
            guard let assetID = known, let asset = try? catalog.asset(id: assetID) else { continue }
            if asset.localVerified { localVerified += 1 }
            if BackupRule.bothCopiesConfigured(destinationIDs),
               (try? catalog.isFullyBackedUp(assetID: assetID, destinationIDs: destinationIDs)) == true {
                fullyBackedUp += 1
            }
        }
        var deletableNow = 0
        var deletableOnlyInBackup = 0
        var older = 0
        var olderOnlyInBackup = 0
        var olderSince: Date?
        for file in files where file.hasSerial || withoutSerial.inLibrary[file.relativePath] != nil {
            if requested[file.relativePath] != nil {
                if imported.contains(file.relativePath), !skipped.contains(file.relativePath),
                   let passed = try? CardCleanGate.passesCatalogChecks(
                       file, cameraSerial: cameraSerial, catalog: catalog, destinationIDs: destinationIDs) {
                    deletableNow += 1
                    if passed.asset.localPath == nil { deletableOnlyInBackup += 1 }
                }
                continue
            }
            guard !skipped.contains(file.relativePath),
                  let passed = try? CardCleanGate.passesCatalogChecks(
                      file, cameraSerial: cameraSerial, catalog: catalog, destinationIDs: destinationIDs),
                  let assetID = passed.asset.id
            else { continue }
            older += 1
            if passed.asset.localPath == nil { olderOnlyInBackup += 1 }
            if let at = verifiedAt(assetID: assetID, catalog: catalog, destinationIDs: destinationIDs) {
                olderSince = max(olderSince ?? at, at)
            }
        }
        return CardImportStatus(
            kept: requested.count, localVerified: localVerified, fullyBackedUp: fullyBackedUp,
            deletableNow: deletableNow, olderBackedUp: older, olderBackedUpSince: olderSince,
            deletableOnlyInBackup: deletableOnlyInBackup, olderOnlyInBackup: olderOnlyInBackup)
    }

    /// When the asset's last original or sidecar job on these destinations was verified.
    static func verifiedAt(assetID: Int64, catalog: Catalog, destinationIDs: [String]) -> Date? {
        let ids = Set(destinationIDs)
        return ((try? catalog.jobs(assetID: assetID)) ?? [])
            .filter { ids.contains($0.destinationID) && ($0.role == .original || $0.role == .sidecar) && $0.status == .verified }
            .map(\.updatedAt)
            .max()
    }
}
