import Foundation
import ImageIO
import RollCore
import RollIngest
import UniformTypeIdentifiers

/// AI edits: photos that AI made from another photo of the library.
///
/// 1. `addAIEdit` puts the picture in the library as a photo of its own, held: it has no upload jobs.
/// 2. `releaseAIEdits` ends the hold when the user leaves the AI screen, and the backup starts.
///
/// A hold never outlives the screen by much: the engine releases every held AI edit at its start, and once an hour those
/// that are older than `aiHoldLimit` (the app can end without a word while the helper goes on). One in Recently Deleted
/// stays held and gets no jobs; its restore releases it.
extension Engine {
    /// After this time an AI edit is released, also when nobody asked for it.
    static let aiHoldLimit: TimeInterval = 3_600

    public func addAIEdit(sourceID: Int64, imageFile: URL, prompt: String) async throws -> Int64 {
        try requireChangesAllowed()
        let pipeline = importPipeline
        // One at a time: the number in the name is free until the row is there.
        let id = try await aiEditLock.withLock {
            try await pipeline.addAIEdit(sourceID: sourceID, imageFile: imageFile, prompt: prompt)
        }
        emitEvent(.assetsChanged)
        publishSoon()
        return id
    }

    public func releaseAIEdits(ids: [Int64]) async throws {
        guard try !catalog.releaseAIEdits(ids: ids).isEmpty else { return }
        reconcileSoon()
        publishSoon()
    }

    /// The hourly chores: AI edits that were forgotten get their backup.
    func releaseForgottenAIEdits() {
        let before = currentDate().addingTimeInterval(-Self.aiHoldLimit)
        guard (try? catalog.releaseAIEdits(ids: nil, madeBefore: before).isEmpty) == false else { return }
        reconcileSoon()
    }
}

extension ImportPipeline {
    /// Copies the picture next to its original as `<name of the original> AI <n>.jpg` and makes a held asset of it.
    /// Returns its id. The same picture again (an answer that got lost on its way to the app) is the same AI edit.
    func addAIEdit(sourceID: Int64, imageFile: URL, prompt: String) async throws -> Int64 {
        let original = try catalog.original(of: sourceID)
        guard let originalID = original.id else { throw CatalogError.notFound("asset \(sourceID)") }
        guard original.kind == .photo else { throw EditError.notAPhoto(original.originalName) }
        guard Self.isJPEG(imageFile), let metadata = try? await MetadataReader.read(imageFile, kind: .photo),
              metadata.pixelWidth != nil, metadata.pixelHeight != nil
        else { throw EngineError.notAPicture(imageFile.lastPathComponent) }

        let (hash, _) = try VerifiedCopier.sha256(of: imageFile)
        if let existing = try catalog.asset(contentHash: hash), let id = existing.id {
            guard existing.isAIEdit, existing.aiSourceID == originalID, existing.deletedAt == nil else {
                throw EngineError.alreadyInLibrary(existing.originalName)
            }
            return id
        }

        let number = try catalog.nextAIEditNumber(originalID: originalID)
        let stem = (original.originalName as NSString).deletingPathExtension
        let name = "\(stem) AI \(number).jpg"
        let copy = try VerifiedCopier.copy(
            from: imageFile, toDirectory: folder(of: original), fileName: name, progress: { _ in }, sinkFactory: copySinkFactory)

        let thumbs = try? await Thumbnailer.thumbnails(for: copy.destination, kind: .photo, tiers: ThumbTier.allCases)
        let subjects = thumbs.map { writeThumbnails($0, contentHash: copy.sha256Hex) } ?? []
        // `insertAIEdit` takes the date, the camera, the place and the people from the original.
        let asset = Asset(
            contentHash: copy.sha256Hex, originalName: name, kind: .photo, captureDate: original.captureDate,
            byteSize: copy.byteCount, pixelWidth: metadata.pixelWidth, pixelHeight: metadata.pixelHeight,
            remoteID: RemoteID.make(), localPath: copy.destination.path, localVerified: true, importedAt: clock(),
            aiPrompt: prompt)
        let stored = try catalog.insertAIEdit(asset, of: sourceID, subjects: subjects)
        guard let id = stored.id else { throw CatalogError.notFound(name) }
        return id
    }

    /// The month folder of a photo: where its file is in the library, else (not on this Mac, or from a library folder that
    /// is not used any more) the one that an import gives it.
    private func folder(of original: Asset) -> URL {
        if let path = original.localPath {
            let folder = URL(fileURLWithPath: path).deletingLastPathComponent()
            if folder.path.hasPrefix(libraryRoot.path + "/"), FileManager.default.fileExists(atPath: folder.path) { return folder }
        }
        return libraryRoot.appendingPathComponent(
            RemoteKeys.folder(for: original.captureDate, offsetSeconds: nil), isDirectory: true)
    }

    private static func isJPEG(_ url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else { return false }
        return CGImageSourceGetType(source) as String? == UTType.jpeg.identifier
    }
}
