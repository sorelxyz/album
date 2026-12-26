import Foundation
import RollCore
import RollIngest

/// Errors of the edit calls.
public enum EditError: Error, Equatable, Codable, Sendable, LocalizedError {
    /// Only photos can be edited.
    case notAPhoto(String)
    /// The recipe is saved, but the thumbnails could not be made again (for example, the original
    /// could not be downloaded). The engine makes them again when the original is available.
    case thumbnailsFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notAPhoto(let name): "\(name) is not a photo. Only photos can be edited."
        case .thumbnailsFailed(let detail):
            "The edit is saved. Album updates the thumbnails when the original is available. (\(detail))"
        }
    }
}

// MARK: - Edits

extension Engine {
    public func edit(assetID: Int64) async throws -> EditRecipe? {
        try catalog.edit(assetID: assetID)
    }

    /// Saves the recipe (an identity recipe deletes the row), makes the asset's thumbnails again
    /// from the original (or its editing copy) with the recipe, and sends `.assetsChanged`. The original never changes.
    ///
    /// The save marks the thumbnails as stale in the same transaction; only a render of the stored
    /// recipe clears the mark. When neither the original nor a copy that shows the recipe is available, the call throws
    /// `EditError.thumbnailsFailed` and the mark stays: `remakeStaleThumbnails` (hourly) and the next
    /// `originalURL` of the asset make the thumbnails then.
    public func saveEdit(assetID: Int64, recipe: EditRecipe) async throws {
        try requireChangesAllowed()
        guard let asset = try catalog.asset(id: assetID) else { throw CatalogError.notFound("asset \(assetID)") }
        guard asset.kind == .photo else { throw EditError.notAPhoto(asset.originalName) }
        try catalog.setEdit(
            assetID: assetID, recipe: recipe.isIdentity ? nil : recipe, now: Date(), markThumbnailsStale: true)
        await noteUse(assetIDs: [assetID])
        defer { hub.emit(.assetsChanged) }
        try await remakeThumbnails(asset: asset)
    }

    public func revertEdit(assetID: Int64) async throws {
        try await saveEdit(assetID: assetID, recipe: EditRecipe())
    }

    public func saveEdits(_ edits: [SavedEdit]) async throws {
        try requireChangesAllowed()
        for edit in edits {
            guard let asset = try catalog.asset(id: edit.assetID) else { throw CatalogError.notFound("asset \(edit.assetID)") }
            guard asset.kind == .photo else { throw EditError.notAPhoto(asset.originalName) }
        }
        try catalog.setEdits(edits.map { ($0.assetID, $0.recipe.isIdentity ? nil : $0.recipe) }, now: Date())
        for start in stride(from: 0, to: edits.count, by: Catalog.mostUsesAtOnce) {
            await noteUse(assetIDs: edits[start...].prefix(Catalog.mostUsesAtOnce).map(\.assetID))
        }
        hub.emit(.assetsChanged)
        remakeThumbnailsSoon()
    }

    /// Makes the stale thumbnails of every asset whose original or editing copy is on this Mac (no downloads). The
    /// hourly chores call it. Sends `.assetsChanged` when it made any.
    func remakeStaleThumbnails() async {
        guard let ids = try? catalog.staleThumbnailAssetIDs(), !ids.isEmpty else { return }
        var made = false
        for id in ids {
            if Task.isCancelled { break }
            guard let asset = try? catalog.asset(id: id) else { continue }
            if (try? await remakeThumbnails(asset: asset, downloads: false)) == true { made = true }
        }
        if made { hub.emit(.assetsChanged) }
    }

    /// Makes the stale thumbnails in the background. Work from before ends after its photo, and this one takes the rest: a
    /// paste and its undo do not render each photo twice.
    private func remakeThumbnailsSoon() {
        let before = thumbnailTask
        before?.cancel()
        thumbnailTask = Task {
            await before?.value
            await remakeStaleThumbnails()
        }
    }

    /// Ends that work after its photo. The rest stays marked, and the hourly chores or the next start make it.
    func stopThumbnailWork() async {
        thumbnailTask?.cancel()
        await thumbnailTask?.value
        thumbnailTask = nil
    }

    /// `originalURL` found or downloaded the original: make its stale thumbnails now, in the background.
    func originalBecameAvailable(assetID: Int64) {
        guard (try? catalog.staleThumbnailAssetIDs().contains(assetID)) == true
                || (try? catalog.localCopy(assetID: assetID))?.hasOwnLook == true
        else { return }
        Task {
            guard let asset = try? catalog.asset(id: assetID) else { return }
            if (try? await remakeThumbnails(asset: asset)) == true { hub.emit(.assetsChanged) }
        }
    }

    /// The local original, or a restored copy, is on disk.
    private func isOriginalOnThisMac(_ asset: Asset) -> Bool {
        if let path = asset.localPath, FileManager.default.fileExists(atPath: path) { return true }
        guard let restored = CacheManager.restoredFolder(asset.remoteID, in: config.restoredURL) else { return false }
        return FileManager.default.fileExists(atPath: restored.appendingPathComponent(asset.fileName, isDirectory: false).path)
    }

    /// Renders every thumbnail tier with the asset's stored recipe (none: the unedited path), replaces
    /// the files and clears the stale mark. A newer save that changed the recipe meanwhile wins: this
    /// render's files are written only when the stored recipe is still the one it rendered. Without `downloads`, false when
    /// nothing on this Mac can show the recipe.
    @discardableResult
    private func remakeThumbnails(asset: Asset, downloads: Bool = true) async throws -> Bool {
        guard let assetID = asset.id else { return false }
        let stored = try catalog.edit(assetID: assetID)
        let thumbs: [ThumbTier: Data]
        var hasOwnLook = false
        do {
            let isHere = isOriginalOnThisMac(asset)
            if !isHere, downloads { _ = try? await editSource(asset) }
            if !isHere, let fromCopy = try? await localCopies.thumbnails(asset, recipe: stored, priority: .userInitiated) {
                (thumbs, hasOwnLook) = (fromCopy.images, !fromCopy.isLikeOriginal)
            } else {
                guard isHere || downloads else { return false }
                // The local original, downloaded first when it is not on this Mac.
                let url = try await resolveOriginal(assetID: assetID)
                thumbs = try await Task.detached(priority: .userInitiated) {
                    try await Thumbnailer.thumbnails(for: url, kind: .photo, tiers: ThumbTier.allCases, recipe: stored)
                }.value
            }
        } catch {
            throw EditError.thumbnailsFailed(error.localizedDescription)
        }
        guard try catalog.edit(assetID: assetID) == stored else { return false }
        for (tier, data) in thumbs {
            let url = ImportPipeline.thumbnailURL(root: config.thumbsURL, contentHash: asset.contentHash, tier: tier)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }
        try catalog.setHasOwnLook(hasOwnLook, assetID: assetID)
        try catalog.clearStaleThumbnails(assetID: assetID, rendered: stored)
        hub.emit(.thumbnailsChanged(contentHashes: [asset.contentHash]))
        return true
    }
}
