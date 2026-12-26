import AVFoundation
import Foundation
import RollCore
import RollIngest

/// How the small copies are made and checked. The engine uses `.live`; tests use a stand-in, so that no test encodes video.
struct CopyMaker: Sendable {
    var photoVersion = EditingCopy.version
    var videoVersion = VideoCopy.version
    /// original, content hash, file to write. Blocks for about two seconds and needs about 1 GB.
    var makePhoto: @Sendable (URL, String, URL) throws -> Void
    var checkPhoto: @Sendable (URL, String) -> Bool
    /// The same for a video. Calls the last one when it has the turn, right before the encoder starts.
    var makeVideo: @Sendable (URL, String, URL, @Sendable () throws -> Void) async throws -> Void
    var checkVideo: @Sendable (URL, String) async -> Bool
    /// Thumbnails from the editing copy of a photo. Nil when its edit needs the original.
    var thumbnails: @Sendable (URL, [ThumbTier], EditRecipe?) throws -> Thumbnailer.CopyThumbnails?

    static let live = CopyMaker(
        makePhoto: { try EditingCopy.write(from: $0, contentHash: $1, to: $2) },
        checkPhoto: { EditingCopy.check($0, contentHash: $1) },
        makeVideo: { try await VideoCopy.write(from: $0, contentHash: $1, to: $2, codec: .hevc, willEncode: $3, progress: { _ in }) },
        checkVideo: { await VideoCopy.check($0, contentHash: $1) },
        thumbnails: { try Thumbnailer.thumbnails(editingCopy: $0, tiers: $1, recipe: $2) })
}

/// The small copies on this Mac: `editing/<first two of the hash>/<hash>.heic` and `videos/…/<hash>.mp4`. Album made them
/// and can make them again, so nobody misses one that is deleted; an original is another matter.
///
/// One copy is made at a time, on a thread of its own at low priority.
struct LocalCopies: Sendable {
    let catalog: Catalog
    let appSupport: URL
    let maker: CopyMaker
    let clock: @Sendable () -> Date
    let build: String
    /// One at a time for the whole engine: Fill in and the space work share it.
    let lock: AsyncLock
    var freeBytes: @Sendable (URL) -> Int64? = FreeSpace.bytes

    /// The disk is full. That says nothing about the photo.
    struct DiskFull: Error {}

    /// The catalog did not take the row "interrupted". That says nothing about the photo either, and nothing was encoded.
    private struct NotNoted: Error { var error: any Error }

    enum Made: Equatable {
        case ready
        /// It will not work, or not now: the original stays.
        case not
        /// The original is not what was imported.
        case damagedOriginal
    }

    static func url(appSupport: URL, contentHash: String, kind: MediaKind) -> URL {
        let folder = kind == .photo ? "editing" : "videos"
        let contentHash = PathPart.safe(contentHash)
        return appSupport.appendingPathComponent(folder, isDirectory: true)
            .appendingPathComponent(PathPart.safe(String(contentHash.prefix(2))), isDirectory: true)
            .appendingPathComponent(contentHash + (kind == .photo ? ".heic" : ".mp4"), isDirectory: false)
    }

    func url(_ asset: Asset) -> URL { Self.url(appSupport: appSupport, contentHash: asset.contentHash, kind: asset.kind) }

    private func version(_ kind: MediaKind) -> Int { kind == .photo ? maker.photoVersion : maker.videoVersion }

    // MARK: - Is it there

    /// The copy when the catalog says that it is ready and its file is there. It is not opened.
    func readyURL(_ asset: Asset) -> URL? {
        guard let id = asset.id, (try? catalog.localCopy(assetID: id))?.state == .ready else { return nil }
        let url = url(asset)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Opens the copy and compares it with the photo. False says only that it cannot be relied on now.
    func check(_ asset: Asset) async -> Bool {
        guard let url = readyURL(asset) else { return false }
        let maker = self.maker, hash = asset.contentHash
        guard asset.kind == .photo else { return await maker.checkVideo(url, hash) }
        return (try? await Self.detached { maker.checkPhoto(url, hash) }) ?? false
    }

    /// Work that blocks its thread, at low priority. A cancellation of the caller reaches it.
    static func detached<T: Sendable>(
        priority: TaskPriority = .utility, _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let task = Task.detached(priority: priority) { try work() }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// The thumbnails of a photo from its copy, in the size of every tier. Nil without a copy, or when the edit needs the
    /// original.
    func thumbnails(
        _ asset: Asset, recipe: EditRecipe?, priority: TaskPriority = .utility
    ) async throws -> Thumbnailer.CopyThumbnails? {
        guard asset.kind == .photo, let url = readyURL(asset) else { return nil }
        let maker = self.maker
        return try await Self.detached(priority: priority) { try maker.thumbnails(url, ThumbTier.allCases, recipe) }
    }

    // MARK: - Make

    func isDue(_ asset: Asset) throws -> Bool {
        guard let id = asset.id else { return false }
        return try catalog.isCopyDue(assetID: id, version: version(asset.kind), build: build, now: clock())
    }

    /// One more try after an interruption, and not before this time.
    static let afterInterruption: TimeInterval = 86_400
    static let mostInterruptions = 2

    /// Makes the copy from `original` and writes down what came out. Throws only when it was cancelled, when the disk is
    /// full or when the catalog cannot be written; the catalog then says what it said before.
    ///
    /// An encode can take the whole Mac down (a panic in the video encoder). So the catalog says "interrupted" right before
    /// it begins: when nobody comes to write the result, the next start finds that and does not run into the same again. Not
    /// earlier: while a video waits for its turn, another one can be the one that stops the Mac.
    func make(_ asset: Asset, from original: URL) async throws -> Made {
        guard let id = asset.id else { return .not }
        return try await lock.withLock {
            try Task.checkCancellation()
            let url = url(asset)
            var copy = LocalCopy(assetID: id, state: .ready, version: version(asset.kind), build: build, updatedAt: clock())
            let before = try catalog.localCopy(assetID: id)
            var interrupted = copy
            interrupted.state = .interrupted
            interrupted.attempts = before?.attempts ?? 0
            interrupted.interruptions = (before?.interruptions ?? 0) + 1
            interrupted.nextAttemptAt = interrupted.interruptions < Self.mostInterruptions
                ? clock().addingTimeInterval(Self.afterInterruption) : nil
            interrupted.hasOwnLook = before?.hasOwnLook ?? false
            let mark = interrupted
            let willEncode: @Sendable () throws -> Void = { [catalog] in
                do { try catalog.saveLocalCopy(mark) } catch { throw NotNoted(error: error) }
            }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                let maker = self.maker, hash = asset.contentHash
                if asset.kind == .photo {
                    try willEncode()
                    try await Self.detached { try maker.makePhoto(original, hash, url) }
                } else {
                    try await maker.makeVideo(original, hash, url, willEncode)
                }
                let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64
                copy.byteCount = size
                if let size, size >= asset.byteSize {
                    // A small copy that is not small: the original itself is the better one. This is the file that was
                    // just made.
                    try? FileManager.default.removeItem(at: url)
                    copy.state = .impossible
                    copy.byteCount = nil
                    copy.reason = "The copy would be larger than the original."
                }
            } catch let failed as NotNoted {
                throw failed.error
            } catch {
                let isFull = Self.isDiskFull(error) || freeBytes(appSupport).map { $0 < FillInSpace.reserve } ?? false
                if Task.isCancelled || error is CancellationError || error is OriginalDamagedError || isFull {
                    if let before { try catalog.saveLocalCopy(before) } else { try catalog.removeLocalCopy(assetID: id) }
                    if !Task.isCancelled, error is OriginalDamagedError { return .damagedOriginal }
                    throw isFull && !Task.isCancelled ? DiskFull() : error
                }
                copy.reason = String(describing: error)
                copy.interruptions = before?.interruptions ?? 0
                if Self.isForever(error) {
                    copy.state = .impossible
                } else {
                    copy.state = .failed
                    copy.attempts = (before?.state == .failed ? before?.attempts ?? 0 : 0) + 1
                    // A stalled video is never repeated by itself: a new version of Album or the user tries again.
                    let isStalled = (error as? VideoCopyError) == .stalled
                    copy.nextAttemptAt = isStalled || copy.attempts > 5
                        ? nil : clock().addingTimeInterval(3600 * pow(4, Double(copy.attempts - 1)))
                }
            }
            copy.updatedAt = clock()
            try catalog.saveLocalCopy(copy)
            return copy.state == .ready ? .ready : .not
        }
    }

    /// AVFoundation and ImageIO wrap the error of the disk in their own.
    static func isDiskFull(_ error: any Error) -> Bool {
        var next: (any Error)? = error
        for _ in 0..<5 {
            guard let error = next else { return false }
            let ns = error as NSError
            if ImportPipeline.isDiskFull(error) || (ns.domain == AVFoundationErrorDomain && ns.code == AVError.diskFull.rawValue) {
                return true
            }
            next = ns.userInfo[NSUnderlyingErrorKey] as? any Error
        }
        return false
    }

    /// The file itself allows no faithful copy: trying again gives the same.
    private static func isForever(_ error: any Error) -> Bool {
        switch error {
        case EditingCopyError.cannotMake, EditingCopyError.notFaithful, VideoCopyError.cannotMake: true
        default: false
        }
    }

    /// Takes over an editing copy that was downloaded. Returns false when it does not belong to this photo.
    func adopt(_ file: URL, for asset: Asset) async throws -> Bool {
        guard let id = asset.id, asset.kind == .photo else { return false }
        let maker = self.maker, hash = asset.contentHash
        guard try await Self.detached({ maker.checkPhoto(file, hash) }) else { return false }
        let url = url(asset), size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard rename(file.path, url.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try catalog.saveLocalCopy(LocalCopy(
            assetID: id, state: .ready, version: maker.photoVersion, build: build, updatedAt: clock(), byteCount: size))
        return true
    }

    /// The user deleted the photo for good.
    func remove(_ asset: Asset) {
        let file = url(asset)
        if appSupport.isFolder(of: file) { try? FileManager.default.removeItem(at: file) }
        if let id = asset.id { try? catalog.removeLocalCopy(assetID: id) }
    }
}
