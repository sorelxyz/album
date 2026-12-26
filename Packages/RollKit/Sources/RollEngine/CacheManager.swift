import Foundation
import RollCore
import RollCrypto
import RollIngest
import RollSync

/// Originals that are only in the backup: brings one back on demand.
struct CacheManager: Sendable {
    let catalog: Catalog
    let libraryRoot: URL
    /// Of earlier versions, which kept an original that came back outside the library folder for a day.
    let restoredRoot: URL
    let clock: @Sendable () -> Date
    let freeBytes: @Sendable (URL) -> Int64?

    /// The places in the order in which an original is fetched from them. A drive answers at once or not at all; an
    /// archive only refuses.
    static func restoreOrder(_ places: [DestinationSettings]) -> [DestinationSettings] {
        func rank(_ place: DestinationSettings) -> Int {
            (place.isReadableAtOnce ? 0 : 4) + (place.kind == .local ? 0 : 2) + (Tier(place) == .hot ? 0 : 1)
        }
        return places.sorted { rank($0) < rank($1) }
    }

    /// The local original when it is on disk; otherwise downloads it from the first destination that works
    /// (in the order given: hot first), decrypts it, and puts it back into its place in the library folder, only when its
    /// SHA-256 is `contentHash`.
    func originalURL(
        assetID: Int64, destinations: [(settings: DestinationSettings, destination: any Destination)],
        identity: () throws -> AgeIdentity?, timings: WatchdogTimings
    ) async throws -> URL {
        guard let asset = try catalog.asset(id: assetID) else { throw CatalogError.notFound("asset \(assetID)") }
        if let path = asset.localPath, FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        let restored = restoredFolder(asset.remoteID)?.appendingPathComponent(asset.fileName, isDirectory: false)
        // At the start too: the copy must not go while it is checked.
        markRestoredUse(asset.remoteID)
        defer { markRestoredUse(asset.remoteID) }
        if let restored, FileManager.default.fileExists(atPath: restored.path),
           (try? sha256Uncached(of: restored).0) == asset.contentHash {
            return try putBack(asset, from: restored)
        }
        guard FillInSpace.canDownload(byteSize: asset.byteSize, freeBytes: freeBytes(libraryRoot) ?? .max) else {
            throw EngineError.notEnoughSpace
        }
        guard let identity = try identity() else { throw EngineError.keysMissing }
        let jobs = try catalog.jobs(assetID: assetID).filter { $0.role == .original && $0.status == .verified }
        var lastError: (any Error)?
        /// A drive that is not connected: the one thing that the user can change.
        var missingDrive: (any Error)?
        for (settings, destination) in destinations {
            // Nobody waits for it any more.
            try Task.checkCancellation()
            guard let job = jobs.first(where: { $0.destinationID == settings.id }) else { continue }
            let work = FileManager.default.temporaryDirectory
                .appendingPathComponent("roll-restore-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: work) }
            do {
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                let encrypted = work.appendingPathComponent("object.age")
                let plain = work.appendingPathComponent(asset.fileName)
                let key = job.remoteKey
                try await Watchdog.value(timings, progressBased: true, stall: timings.stall(forStep: 4 << 20)) { mark in
                    try await destination.download(key: key, to: encrypted) { _ in mark.touch() }
                }
                try Task.checkCancellation()
                try Age.decrypt(file: encrypted, to: plain, identities: [identity])
                let (hash, size) = try sha256Uncached(of: plain)
                guard hash == asset.contentHash, size == asset.byteSize else {
                    throw EngineError.restoreMismatch(asset.originalName, settings.placeName)
                }
                return try putBack(asset, from: plain)
            } catch let error as DestinationError {
                if case .notConnected = error { missingDrive = error }
                lastError = error
            } catch {
                lastError = error
            }
        }
        try Task.checkCancellation()
        throw missingDrive ?? lastError ?? EngineError.noCopyAvailable(asset.originalName)
    }

    /// Copies checked bytes into the library folder, next to whatever is there, and says in the catalog where they are.
    private func putBack(_ asset: Asset, from file: URL) throws -> URL {
        guard let assetID = asset.id else { throw CatalogError.notFound("asset") }
        let folder = libraryRoot.appendingPathComponent(
            RemoteKeys.folder(for: asset.captureDate, offsetSeconds: nil), isDirectory: true)
        let copy = try VerifiedCopier.copy(from: file, toDirectory: folder, fileName: asset.fileName, progress: { _ in })
        guard copy.sha256Hex == asset.contentHash else { throw EngineError.restoreMismatch(asset.originalName, "this Mac") }
        try catalog.originalCameBack(assetID: assetID, contentHash: asset.contentHash, path: copy.destination.path)
        return copy.destination
    }
}
