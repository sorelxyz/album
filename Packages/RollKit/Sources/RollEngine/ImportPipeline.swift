import Darwin
import Foundation
import RollCore
import RollCrypto
import RollIngest

/// Imports one card item (or one dropped file): copy → metadata → thumbnails → subjects → catalog. `stage` then
/// encrypts it into staging and enqueues its jobs.
struct ImportPipeline: Sendable {
    let catalog: Catalog
    let libraryRoot: URL
    let thumbsRoot: URL
    let staging: StagingStore
    let clock: @Sendable () -> Date
    let copySinkFactory: (@Sendable (FileHandle) -> any FileSink)?

    enum Outcome: Sendable, Equatable {
        /// A new asset.
        case imported(Int64)
        /// The content was already in the library (another name, card or slot).
        case duplicate(Int64)
        /// The card file was imported before (same camera serial and quick key).
        case known(Int64)
        /// The library had the photo without its file (a recovery): now it has both.
        case completed(Int64)

        var assetID: Int64 {
            switch self {
            case .imported(let id), .duplicate(let id), .known(let id), .completed(let id): id
            }
        }

        /// The photo whose original is on this Mac since this import.
        var newOnThisMac: Int64? {
            switch self {
            case .imported(let id), .completed(let id): id
            case .duplicate, .known: nil
            }
        }
    }

    /// The thumbnail file of an asset: `thumbs/<hash[0..2]>/<hash>-<tier>.jpg`.
    static func thumbnailURL(root: URL, contentHash: String, tier: ThumbTier) -> URL {
        let contentHash = PathPart.safe(contentHash)
        return root.appendingPathComponent(PathPart.safe(String(contentHash.prefix(2))), isDirectory: true)
            .appendingPathComponent("\(contentHash)-\(tier.rawValue).jpg", isDirectory: false)
    }

    /// Imports one card file. `isCancelled` stops the copy to this Mac (`CancellationError`, nothing written);
    /// once the copy is in place, the item is finished. `recipe` (an edit made in the review) becomes the edit of a
    /// new asset; a file that is already in Roll keeps its own.
    func importItem(
        _ file: CardMediaFile, cameraSerial: String, collections: [String], recipe: EditRecipe? = nil,
        progress: @Sendable (Int64) -> Void,
        isCancelled: @Sendable () -> Bool = { false }
    ) async throws -> Outcome {
        let collections = Self.cleanNames(collections)

        // 1. Known card file: nothing to copy. A deleted asset stays deleted (its row is a tombstone).
        // Without a serial number the key alone is no proof: the content decides (`SerialCheck`).
        let known = file.hasSerial
            ? try catalog.cardFile(cameraSerial: cameraSerial, quickKey: file.quickKey)?.assetID.flatMap(catalog.asset(id:))
            : try SerialCheck.asset(for: file, cameraSerial: cameraSerial, catalog: catalog, isCancelled: isCancelled)
        // A photo that waits for its file is not here: the copy completes it.
        if let asset = known, let assetID = asset.id, try !catalog.isWaitingForFile(assetID: assetID) {
            if asset.deletedAt == nil {
                for name in collections { try catalog.addAssets([assetID], toCollection: name) }
            }
            progress(file.byteSize)
            return .known(assetID)
        }

        return try await copyAndCatalog(
            file, cardSerial: cameraSerial, collections: collections, recipe: recipe, progress: progress,
            isCancelled: isCancelled)
    }

    /// Steps 2 to 5 of an import: the verified copy, a duplicate check, metadata, thumbnails, subjects and the
    /// catalog row. With `cardSerial` (a card import) the card file is recorded against the asset; a dropped file
    /// (`cardSerial` nil) has no card file.
    private func copyAndCatalog(
        _ file: CardMediaFile, cardSerial: String?, collections: [String], recipe: EditRecipe? = nil,
        progress: @Sendable (Int64) -> Void, isCancelled: @Sendable () -> Bool
    ) async throws -> Outcome {
        let cameraSerial = cardSerial ?? ""
        // 2. Verified copy into the library.
        let name = file.url.lastPathComponent
        let folder = libraryRoot.appendingPathComponent(
            RemoteKeys.folder(for: file.captureDate ?? clock(), offsetSeconds: nil), isDirectory: true)
        let copy = try copyWithRetry(file.url, to: folder, name: name, progress: progress, isCancelled: isCancelled)

        func recordCardFile(_ assetID: Int64) throws {
            guard let cardSerial else { return }
            _ = try catalog.upsertCardFile(CardFile(
                cameraSerial: cardSerial, quickKey: file.quickKey, relativePath: file.relativePath,
                contentHash: copy.sha256Hex, assetID: assetID, firstSeenAt: clock()))
        }

        // 3. The same content is already an asset: record the card file, add collections, no new jobs.
        if let existing = try catalog.asset(contentHash: copy.sha256Hex), let assetID = existing.id {
            if existing.deletedAt != nil {
                // Deleted (a tombstone): the content is never imported again. Remove the copy made now.
                if copy.moved { try? FileManager.default.removeItem(at: copy.destination) }
                try recordCardFile(assetID)
                return .duplicate(assetID)
            }
            if let item = try catalog.recoveryItem(assetID: assetID), item.state == .fill || item.state == .waiting {
                try await complete(existing, with: copy.destination)
                try recordCardFile(assetID)
                for name in collections { try catalog.addAssets([assetID], toCollection: name) }
                return .completed(assetID)
            }
            if existing.localPath == nil {
                try catalog.markLocal(assetID: assetID, path: copy.destination.path, verified: true)
            } else if copy.moved, existing.localPath != copy.destination.path {
                try? FileManager.default.removeItem(at: copy.destination)
            }
            try recordCardFile(assetID)
            for name in collections { try catalog.addAssets([assetID], toCollection: name) }
            return .duplicate(assetID)
        }

        // 4. Metadata, thumbnails and subjects. None of them may stop the import of an original.
        let metadata = (try? await MetadataReader.read(copy.destination, kind: file.kind))
            ?? MediaMetadata(captureDate: file.captureDate ?? clock())
        var subjects: [(label: String, confidence: Double)] = []
        let recipe = file.kind == .photo && recipe?.isIdentity == false ? recipe : nil
        var edited: [ThumbTier: Data]?
        if let recipe {
            edited = try? await Thumbnailer.thumbnails(
                for: copy.destination, kind: .photo, tiers: ThumbTier.allCases, recipe: recipe)
        }
        let plain = edited == nil
            ? try? await Thumbnailer.thumbnails(for: copy.destination, kind: file.kind, tiers: ThumbTier.allCases) : nil
        if let thumbs = edited ?? plain {
            subjects = writeThumbnails(thumbs, contentHash: copy.sha256Hex)
        }

        // 5. The catalog row. The local copy is verified by the copier.
        let asset = Asset(
            contentHash: copy.sha256Hex, originalName: name, kind: file.kind,
            captureDate: metadata.captureDate, timeZoneOffsetSeconds: metadata.timeZoneOffsetSeconds,
            byteSize: copy.byteCount, pixelWidth: metadata.pixelWidth, pixelHeight: metadata.pixelHeight,
            durationSeconds: metadata.durationSeconds, cameraModel: metadata.cameraModel,
            cameraSerial: metadata.cameraSerial ?? (cameraSerial.isEmpty ? nil : cameraSerial),
            lensModel: metadata.lensModel, focalLength: metadata.focalLength, aperture: metadata.aperture,
            shutterSeconds: metadata.shutterSeconds, iso: metadata.iso, remoteID: RemoteID.make(),
            localPath: copy.destination.path, localVerified: true, importedAt: clock())
        let stored = try catalog.insertAsset(asset, subjects: subjects, collections: collections)
        let assetID = stored.id!
        try recordCardFile(assetID)
        if let recipe {
            // Unedited thumbnails are marked stale: the hourly chores make them again from the recipe.
            try catalog.setEdit(assetID: assetID, recipe: recipe, now: clock(), markThumbnailsStale: edited == nil)
        }

        return .imported(assetID)
    }

    /// The file of a photo that a recovery brought back without it: its thumbnails show its edit, and everything else that
    /// the library knows about it stays.
    private func complete(_ asset: Asset, with file: URL) async throws {
        guard let assetID = asset.id else { return }
        let recipe = asset.kind == .photo ? try catalog.edit(assetID: assetID) : nil
        var thumbs: [ThumbTier: Data]?
        if let recipe {
            thumbs = try? await Thumbnailer.thumbnails(for: file, kind: .photo, tiers: ThumbTier.allCases, recipe: recipe)
        }
        let isEdited = recipe == nil || thumbs != nil
        if thumbs == nil { thumbs = try? await Thumbnailer.thumbnails(for: file, kind: asset.kind, tiers: ThumbTier.allCases) }
        if let thumbs { _ = writeThumbnails(thumbs, contentHash: asset.contentHash) }
        try catalog.originalCameBack(assetID: assetID, contentHash: asset.contentHash, path: file.path)
        // An edit that was saved meanwhile, or that could not be shown: the hourly chores make the thumbnails again.
        if let recipe, !isEdited {
            let savedAt = try catalog.storedEdit(assetID: assetID)?.updatedAt ?? clock()
            try catalog.setEdit(assetID: assetID, recipe: recipe, now: savedAt, markThumbnailsStale: true)
        }
    }

    /// Writes the thumbnail files of new content. Returns what is on the picture.
    func writeThumbnails(_ thumbs: [ThumbTier: Data], contentHash: String) -> [(label: String, confidence: Double)] {
        for (tier, data) in thumbs {
            let url = Self.thumbnailURL(root: thumbsRoot, contentHash: contentHash, tier: tier)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
        guard let medium = thumbs[.medium] ?? thumbs.values.first else { return [] }
        return (try? SubjectClassifier.subjects(jpegData: medium)) ?? []
    }

    // MARK: - Import cancel and drag-in

    /// Imports one file dropped on the window: no card file, no camera model filter. Content that is already in
    /// the catalog (in the library, in Recently Deleted or purged) is a duplicate and is not copied: a file whose
    /// size matches an asset is hashed first. `isCancelled` stops the hash or the copy (`CancellationError`).
    func importFile(
        _ file: CardMediaFile, progress: @Sendable (Int64) -> Void, isCancelled: @Sendable () -> Bool
    ) async throws -> Outcome {
        if try catalog.hasAsset(byteSize: file.byteSize) {
            let (hash, _) = try VerifiedCopier.sha256(of: file.url, isCancelled: isCancelled)
            if let existing = try catalog.asset(contentHash: hash), let assetID = existing.id,
               try !catalog.isWaitingForFile(assetID: assetID) {
                progress(file.byteSize)
                return .duplicate(assetID)
            }
        }
        return try await copyAndCatalog(file, cardSerial: nil, collections: [], progress: progress, isCancelled: isCancelled)
    }

    /// Encrypted original and sidecar in staging, one job per destination per role. The engine calls it
    /// after an import and when it reconciles (keys set up later, a destination added, a crash before
    /// the jobs were written). A held AI edit gets nothing: `releaseAIEdits` comes first.
    func stage(assetID: Int64, recipients: [AgeRecipient], destinationIDs: [String]) throws {
        guard let asset = try catalog.asset(id: assetID), !asset.aiHeld else { return }
        try staging.stage(
            asset: asset, collections: try catalog.collections(assetID: assetID),
            subjects: try catalog.subjects(assetID: assetID), recipients: recipients,
            destinationIDs: destinationIDs, now: clock())
    }

    /// One more try after a failed copy (except a full disk): a copy can throw after its rename (the folder
    /// fsync failed), and the second copy then returns the identical file that is already in place.
    /// A cancelled copy (`CancellationError`) is not tried again. The retry itself does not stop for a cancel: the
    /// first copy may have failed after its rename, and a file with its name in the library must get its asset.
    private func copyWithRetry(
        _ source: URL, to folder: URL, name: String, progress: (Int64) -> Void, isCancelled: () -> Bool
    ) throws -> CopyResult {
        do {
            return try VerifiedCopier.copy(
                from: source, toDirectory: folder, fileName: name, progress: progress, sinkFactory: copySinkFactory,
                isCancelled: isCancelled)
        } catch where !Self.isDiskFull(error) && !Self.isSourceGone(error) && !(error is CancellationError) {
            return try VerifiedCopier.copy(
                from: source, toDirectory: folder, fileName: name, progress: progress, sinkFactory: copySinkFactory,
                isCancelled: { false })
        }
    }

    static func isDiskFull(_ error: any Error) -> Bool {
        if let posix = error as? POSIXError { return posix.code == .ENOSPC || posix.code == .EDQUOT }
        if let cocoa = error as? CocoaError { return cocoa.code == .fileWriteOutOfSpace }
        let ns = error as NSError
        return ns.domain == NSPOSIXErrorDomain && (ns.code == Int(ENOSPC) || ns.code == Int(EDQUOT))
    }

    static func isSourceGone(_ error: any Error) -> Bool {
        if case VerifiedCopierError.sourceChanged = error { return true }
        if let posix = error as? POSIXError { return posix.code == .ENOENT || posix.code == .ENXIO }
        return false
    }

    static func cleanNames(_ names: [String]) -> [String] {
        var seen = Set<String>()
        return names
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }
}
