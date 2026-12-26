import Foundation
import RollCore

/// Originals on their way back to this Mac. A person who goes from photo to photo asks for one after the other, so a download
/// ends when nobody waits for it any more, and only a few run at the same time.
struct OriginalDownload {
    let id: UUID
    let task: Task<Void, Never>
    var waiters: [UUID: CheckedContinuation<URL, any Error>] = [:]
}

extension Engine {
    static let downloadsAtOnce = 2

    /// `originalURL` without the edit follow-up (`Engine+Edits` uses it to make thumbnails). Two that want the same original
    /// wait for one download. A caller that is cancelled returns at once, and the download ends when it was the last one.
    func resolveOriginal(assetID: Int64) async throws -> URL {
        let waiter = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // `onCancel` comes later than this, or it came before and the task is cancelled already.
                guard !Task.isCancelled else { return continuation.resume(throwing: CancellationError()) }
                startDownload(assetID)
                space.downloads[assetID]?.waiters[waiter] = continuation
            }
        } onCancel: {
            Task { await self.stopWaiting(waiter, assetID: assetID) }
        }
    }

    /// Starts one, unless one runs that somebody waits for.
    private func startDownload(_ assetID: Int64) {
        let running = space.downloads[assetID]
        if let running, !running.waiters.isEmpty { return }
        // One that nobody waited for any more comes to its end first.
        let id = UUID(), ending = running?.task
        space.downloads[assetID] = OriginalDownload(id: id, task: Task {
            await ending?.value
            let result: Result<URL, any Error>
            do { result = .success(try await bringOriginal(assetID: assetID)) } catch { result = .failure(error) }
            guard let download = space.downloads[assetID], download.id == id else { return }
            space.downloads[assetID] = nil
            for waiter in download.waiters.values { waiter.resume(with: result) }
        })
    }

    private func stopWaiting(_ waiter: UUID, assetID: Int64) {
        guard let continuation = space.downloads[assetID]?.waiters.removeValue(forKey: waiter) else { return }
        continuation.resume(throwing: CancellationError())
        if space.downloads[assetID]?.waiters.isEmpty == true { space.downloads[assetID]?.task.cancel() }
    }

    private func bringOriginal(assetID: Int64) async throws -> URL {
        try Task.checkCancellation()
        let isHere = try catalog.asset(id: assetID)?.localPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
        if !isHere {
            while space.downloading >= Self.downloadsAtOnce { try await Task.sleep(for: .milliseconds(50)) }
            space.downloading += 1
        }
        defer { if !isHere { space.downloading -= 1 } }
        try await bringBackNow(assetID: assetID)
        return try await localOrDownloadedOriginal(assetID: assetID)
    }
}
