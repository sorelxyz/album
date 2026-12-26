import Foundation
import RollCore
import RollIngest

/// Load: makes the catalog of the recovered library in a file of its own. Nothing on this Mac or in a cloud changes;
/// `Engine.load` then takes the file in one step.
struct LibraryLoader: Sendable {
    let reader: BackupReader
    let folder: URL
    let now: Date
    let step: @Sendable (RecoveryStep) async throws -> Void

    /// What this Mac has before the recovery.
    struct LocalLibrary: Sendable {
        var catalog: Catalog
        var thumbsRoot: URL
        /// The catalog is an earlier state of the same library ("Use this Mac again"): what the recovered copy says about a
        /// photo counts, and this Mac only adds its files. Otherwise its photos were imported before any keys, and what the user
        /// did with them comes along, with the presets.
        var isSameLibrary: Bool
    }

    struct Loaded: Sendable {
        var file: URL
        var listed: Set<String>
        var failed: [String]
        var report: BackupMatcher.Report
    }

    /// `copy` is the opened catalog copy; nil makes the library from the details files alone. `openedCopy` is the number of the
    /// passphrase copy that this Mac opened.
    func load(
        copy: URL?, keys: UnlockedKeys, openedCopy: Int?, details: [String: DetailsFile], local: LocalLibrary?, mac: LibraryRow
    ) async throws -> Loaded {
        let file = folder.appendingPathComponent("library.sqlite", isDirectory: false)
        for ending in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: file.path + ending) }
        if let copy { try FileManager.default.copyItem(at: copy, to: file) }
        let catalog = copy == nil ? try Catalog(path: file) : try Catalog.openCopy(path: file)
        defer { try? catalog.close() }
        try await step(.copied)

        // The copy comes from a cloud: a name that Album gives to no photo is no photo here either.
        let foreign = try catalog.removeForeignNames(isValid: RemoteID.isValid)
        let earlier = try catalog.libraryRow()
        let seen = try catalog.clearOldMac(now: now)
        try catalog.holdUnfinishedShares(ShareWords.unfinished)
        try catalog.noteKeyCopies(
            keys.passphraseCopies, opened: openedCopy, recipient: keys.daily.recipient.bech32, now: now)
        try await step(.cleared)

        let placesWithPhotos = Set(try catalog.allJobs().filter { $0.status == .unchecked }.map(\.destinationID))
        let listing = await reader.listing(placesWithPhotos: placesWithPhotos)
        guard reader.places.contains(where: { !$0.isArchive && listing.places[$0.id] != nil }) else {
            throw LibraryFinder.checkFailed(listing.failed, name: reader.places.placeName)
        }
        try await step(.listed)

        let matcher = BackupMatcher(
            catalog: catalog, listing: listing, archives: Set(reader.places.filter(\.isArchive).map(\.id)), now: now)
        let missing = try matcher.unknownNames().filter { details[$0] == nil }
        let read = try await reader.details(of: missing, in: listing, daily: keys.daily)
        var (changes, report) = try matcher.changes(details: details.merging(read) { first, _ in first }, seen: seen)
        report.unknownOriginals += foreign.count { id in !listing.places.values.contains { $0.keys.contains { BackupListing.id(ofName: $0) == id } } }
        try catalog.apply(changes, now: now)
        try await step(.matched)

        if let local {
            try catalog.apply(Self.merge(local, into: catalog), now: now)
            try catalog.keepShares(of: local.catalog, problem: ShareWords.fromBefore)
        }
        try await step(.merged)

        var row = mac
        row.libraryID = keys.information?.libraryID ?? earlier?.libraryID ?? row.libraryID
        // The copy itself is in a cloud, so everything that it knows is known there.
        row.knownDeletionID = try catalog.lastDeletionID()
        row.unknownFiles = report.unknownOriginals
        row.loadedDigest = try catalog.snapshotFingerprint(countsUploads: false)
        try catalog.saveLibraryRow(row)
        for id in listing.failed { try catalog.requestPlaceCheck(destinationID: id, now: now) }
        guard try catalog.hasAssets() else { throw EngineError.nothingToRecover }
        try await step(.prepared)
        return Loaded(file: file, listed: Set(listing.places.keys), failed: listing.failed, report: report)
    }

    // MARK: - The photos of this Mac

    /// Adds the photos of this Mac to the recovered catalog. Their files stay where they are.
    static func merge(_ local: LocalLibrary, into catalog: Catalog) throws -> RecoveryChanges {
        let mine = try local.catalog.allAssets()
        let theirs = Dictionary(try catalog.allAssets().map { ($0.contentHash, $0) }, uniquingKeysWith: { first, _ in first })
        let items = try catalog.recoveryItems()
        let stale = Set(try local.catalog.staleThumbnailAssetIDs())
        let hashes = Dictionary(mine.compactMap { asset in asset.id.map { ($0, asset.contentHash) } }, uniquingKeysWith: { a, _ in a })
        let groups = local.isSameLibrary ? [:] : try local.catalog.groupsByHand()
        var changes = RecoveryChanges()
        if !local.isSameLibrary { changes.presets = try local.catalog.storedPresets() }
        for asset in mine {
            guard let localID = asset.id else { continue }
            let file = asset.localPath.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
            var extras = RecoveredPhoto.Extras(cardFiles: try local.catalog.cardFiles(assetID: localID))
            if let known = theirs[asset.contentHash], let id = known.id {
                // Deleted for good: it stays deleted, and only its card files are remembered.
                if known.purgedAt == nil {
                    if !local.isSameLibrary {
                        extras.collections = try local.catalog.collections(assetID: localID)
                        extras.edit = try local.catalog.storedEdit(assetID: localID)
                        extras.isFavourite = asset.isFavourite
                        extras.place = asset.place
                        extras.group = groups[localID]
                    }
                    if let file {
                        var item = items[id] ?? RecoveryItem(assetID: id, state: .fill)
                        item.state = .fill
                        item.localCandidate = file
                        let edit = try catalog.edit(assetID: id) ?? (local.isSameLibrary ? nil : local.catalog.edit(assetID: localID))
                        item.keepsThumbnails = try !stale.contains(localID) && edit == local.catalog.edit(assetID: localID)
                            && hasThumbnails(asset, root: local.thumbsRoot)
                        changes.items.append(item)
                    }
                }
                changes.extras.append((id, extras))
                continue
            }
            // Only this Mac has it. It gets a new name in the clouds: an earlier upload can have used the old one.
            extras.collections = try local.catalog.collections(assetID: localID)
            extras.edit = try local.catalog.storedEdit(assetID: localID)
            extras.isFavourite = asset.isFavourite
            extras.group = asset.purgedAt == nil ? groups[localID] : nil
            var added = asset
            added.remoteID = RemoteID.make()
            added.aiHeld = false
            if file == nil { (added.localPath, added.localVerified) = (nil, false) }
            var item: RecoveryItem?
            if asset.purgedAt == nil {
                if file == nil {
                    item = RecoveryItem(assetID: 0, state: .waiting, reason: .missing)
                } else if stale.contains(localID) {
                    // Its thumbnails do not show its edit yet: Fill in makes them from the file.
                    item = RecoveryItem(assetID: 0, state: .fill, localCandidate: file)
                }
            }
            changes.photos.append(RecoveredPhoto(
                asset: added, subjects: try local.catalog.subjectRows(assetID: localID), extras: extras, item: item,
                aiSourceHash: asset.aiSourceID.flatMap { hashes[$0] }))
        }
        return changes
    }

    private static func hasThumbnails(_ asset: Asset, root: URL) -> Bool {
        ThumbTier.allCases.allSatisfy { tier in
            FileManager.default.fileExists(
                atPath: ImportPipeline.thumbnailURL(root: root, contentHash: asset.contentHash, tier: tier).path)
        }
    }
}
