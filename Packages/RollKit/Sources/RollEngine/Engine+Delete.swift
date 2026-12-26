import Foundation
import RollCore
import RollIngest
import RollSync

/// Delete, Recently Deleted, purge and the removal with a pasted key (named after OVH, the first place that needed it).
///
/// 1. `deleteAssets`: the assets go to Recently Deleted (hidden from the library, People, Collections and search)
///    and their open uploads are cancelled.
/// 2. `restoreAssets` brings them back within 30 days; their uploads wait again.
/// 3. `purgeDeleted` (daily, for assets deleted more than 30 days ago, or "Delete now"): the Mac original goes to
///    the Trash, the copies without a delete lock are deleted with the stored login, and the copies on a place with
///    one (`DestinationSettings.needsDeleteKey`) are recorded for removal.
/// 4. `removeFromOVH`: once the Object Lock retention ended, the user pastes a delete-capable key; every
///    version is deleted and the key is forgotten.
///
/// A remote delete is only ever called for an asset that is in Recently Deleted past its 30 days or "Delete now",
/// and only for an object that may have reached that destination. The asset row stays as a tombstone, so its card
/// files are never imported again.
extension Engine {
    /// Days an asset stays in Recently Deleted before the daily purge takes it.
    public static let recentlyDeletedDays = 30
    /// The default Object Lock retention of the OVH bucket (COMPLIANCE).
    static let coldLockDays = 7
    /// Objects from before this moment can have the long retention that the first version of Album asked for.
    static let coldLockChange = Date(timeIntervalSince1970: 1_797_973_200)
    static let oldColdLockDays = 365
    /// How long a file that OVH reports as locked, with no retain-until date, waits before the next try.
    static let lockedRetry: TimeInterval = 86_400

    /// When an OVH object uploaded (verified) at `uploadedAt` can be deleted, as far as Roll knows. A refusal by
    /// the lock moves it to the date OVH reports.
    static func coldEligibleAt(uploadedAt: Date) -> Date {
        let days = uploadedAt < coldLockChange ? oldColdLockDays : coldLockDays
        return uploadedAt.addingTimeInterval(TimeInterval(days) * 86_400)
    }

    // MARK: - Delete and restore

    public func deleteAssets(ids: [Int64]) async throws {
        try requireChangesAllowed()
        let moved = try catalog.markDeleted(ids: ids, now: currentDate())
        guard !moved.isEmpty else { return }
        takeDeletedPhotosFromLinks()
        emitEvent(.assetsChanged)
        publishSoon()
    }

    public func restoreAssets(ids: [Int64]) async throws {
        try requireChangesAllowed()
        let restored = try catalog.markRestored(ids: ids, now: currentDate())
        guard !restored.isEmpty else { return }
        wakeUploadWorkers()
        // An asset deleted before its jobs existed (no keys yet) gets them now.
        reconcileSoon()
        emitEvent(.assetsChanged)
        publishSoon()
    }

    // MARK: - Purge

    public func purgeDeleted(ids: [Int64]?) async throws -> PurgeResult {
        try await purge(ids: ids, isDaily: false)
    }

    private func purge(ids: [Int64]?, isDaily: Bool) async throws -> PurgeResult {
        try requireChangesAllowed()
        // One that stops half-way has removed photos too.
        var purged = 0
        defer {
            if purged > 0 { emitEvent(.assetsChanged) }
            publishSoon()
        }
        return try await withDestinationsLockHeld { try await purgeLocked(ids: ids, isDaily: isDaily, purged: &purged) }
    }

    /// The daily purge from the hourly chores. A Mac that was off or asleep asks first whether it is still the active one.
    func runDailyPurgeIfDue() async {
        let now = currentDate(), last = purgeLastRun
        guard now.timeIntervalSince(last) >= 86_400, knowsWhoIsActive else { return }
        purgeLastRun = now
        do {
            _ = try await purge(ids: nil, isDaily: true)
        } catch is NoAnswerSinceSleep {
            // The rest goes after the next answer.
            purgeLastRun = last
        } catch {}
    }

    private struct NoAnswerSinceSleep: Error {}

    /// Asked again for each photo, because the one before can have been a long video. Meanwhile another Mac can have taken the
    /// library, this one can have slept for weeks, and a recovery can wait for this purge to end (`bringBack`): after it, the
    /// numbers of the photos mean other photos.
    private func requirePurgeAllowed(isDaily: Bool) throws {
        try requireChangesAllowed()
        guard !isDaily || knowsWhoIsActive else { throw NoAnswerSinceSleep() }
    }

    private func purgeLocked(ids: [Int64]?, isDaily: Bool, purged: inout Int) async throws -> PurgeResult {
        let cutoff = currentDate().addingTimeInterval(-TimeInterval(Self.recentlyDeletedDays) * 86_400)
        let candidates = try catalog.purgeCandidates(ids: ids, deletedBefore: cutoff)
        let settings = Dictionary(currentConfig.destinations.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let busy = candidates.isEmpty ? [] : await busyJobIDs()
        if !candidates.isEmpty, let hook = engineHooks.beforePurgeClaim { await hook() }
        let now = currentDate()
        var skipped = 0
        var failures: [String] = []
        for asset in candidates {
            guard let assetID = asset.id else { continue }
            // After the awaits before this photo. A restore meanwhile is seen by the claim.
            try requirePurgeAllowed(isDaily: isDaily)
            let jobs = try catalog.jobs(assetID: assetID)
            // An upload that is still stopping could create the object after its delete: next purge.
            if jobs.contains(where: { $0.id.map(busy.contains) ?? false }) {
                skipped += 1
                continue
            }
            let deletions = jobs.compactMap { job -> RemoteDeletion? in
                guard [.original, .sidecar, .editing].contains(job.role), let destination = settings[job.destinationID],
                      Self.mayHaveReached(job, tier: Tier(destination))
                else { return nil }
                let eligible = destination.needsDeleteKey ? Self.coldEligibleAt(uploadedAt: job.updatedAt) : now
                return RemoteDeletion(
                    assetID: assetID, destinationID: job.destinationID, remoteKey: job.remoteKey, eligibleAt: eligible,
                    updatedAt: now)
            }
            // The claim comes first: once it is in the catalog, no restore can bring back an asset whose original
            // is in the Trash. A restored asset is not claimed and nothing of it is touched.
            guard let claimed = try catalog.claimPurge(assetID: assetID, deletions: deletions, now: now) else { continue }
            for file in Set(jobs.map(\.localFile)) { stagingStore.releaseIfDone(file) }
            if let failure = await finishLocalPurge(claimed) { failures.append(failure) }
            purged += 1
        }
        // Originals whose move to the Trash failed before: try again.
        let candidateIDs = Set(candidates.compactMap(\.id))
        for asset in try catalog.unfinishedPurges(ids: ids) where !candidateIDs.contains(asset.id ?? -1) {
            try requirePurgeAllowed(isDaily: isDaily)
            if let failure = await finishLocalPurge(asset) { failures.append(failure) }
        }
        failures += await removeKnownUnlockedCopies()
        let message = failures.isEmpty ? nil
            : failures.count == 1 ? failures[0]
            : "\(failures.count) files could not be removed yet. \(failures[0])"
        return PurgeResult(purged: purged, skipped: skipped, failed: failures.count, message: message)
    }

    /// Moves the original of a claimed purge to the Trash and clears its path. A failure keeps the path, so the
    /// next purge tries again; returns it in words. A file with other content is not that original (somebody saved an own
    /// version there, for example): it stays where it is (`trashOriginal`).
    private func finishLocalPurge(_ asset: Asset) async -> String? {
        guard let assetID = asset.id else { return nil }
        if let path = asset.localPath {
            do {
                try await trashOriginal(assetID: assetID, path: path, contentHash: asset.contentHash)
            } catch {
                return "\(asset.originalName) could not be moved to the Trash: \(error.localizedDescription)"
            }
        }
        let faceIDs: [Int64]
        do {
            faceIDs = try catalog.finishPurge(assetID: assetID)
        } catch {
            return "\(asset.originalName): \(error.localizedDescription)"
        }
        removeLocalExtras(asset, faceIDs: faceIDs)
        if !faceIDs.isEmpty { purgedFaces() }
        return nil
    }

    /// True when the job's object may be on its destination: it was verified, or an upload of it had started
    /// (also one that was stopped and went back to `pending`). A file that never reached a cloud is only removed
    /// from the Mac. The delete also removes a `.partial` (hot) or aborts an unfinished multipart upload (S3).
    static func mayHaveReached(_ job: UploadJob, tier: Tier) -> Bool {
        // A job goes back to `pending` when the engine stops during an upload or its verify (the object may be
        // complete then); such a job has attempts or resume state. A missing object is success for the delete.
        let started = job.attempts > 0 || job.resumeState != nil
        switch job.status {
        case .verified, .uploading, .uploaded, .failed, .unchecked:
            return true
        case .cancelled:
            switch Catalog.statusBeforeCancel(job) {
            case .uploading, .uploaded, .failed, .verified: return true
            default: return started
            }
        case .pending:
            return started
        case .retired:
            return false
        }
    }

    func trash(_ url: URL) throws {
        if let hook = engineHooks.trashItem {
            try hook(url)
        } else {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
        }
    }

    /// Thumbnails (also the edited ones), face pictures, the small copy and a restored copy of a purged asset.
    private func removeLocalExtras(_ asset: Asset, faceIDs: [Int64]) {
        for faceID in faceIDs {
            try? FileManager.default.removeItem(at: FaceScanner.cropFile(thumbsRoot: currentConfig.thumbsURL, faceID: faceID))
        }
        for tier in ThumbTier.allCases {
            let url = ImportPipeline.thumbnailURL(root: currentConfig.thumbsURL, contentHash: asset.contentHash, tier: tier)
            Self.remove(url, inside: currentConfig.thumbsURL)
        }
        localCopies.remove(asset)
        if let restored = CacheManager.restoredFolder(asset.remoteID, in: currentConfig.restoredURL) {
            Self.remove(restored, inside: currentConfig.restoredURL)
        }
    }

    /// The name of the file comes from the catalog. Whatever it says, nothing outside of `folder` goes, and not the folder itself.
    static func remove(_ file: URL, inside folder: URL) {
        guard folder.isFolder(of: file) else { return }
        try? FileManager.default.removeItem(at: file)
    }

    /// Deletes the pending copies up to `lastDeletion` on places without a delete lock, with the stored login. A failure
    /// stays pending for the next purge. A drive that is not connected is no failure: its copies go when it is mounted.
    /// Returns the failures in words.
    func removeUnlockedCopies(upTo lastDeletion: Int64) async -> [String] {
        let unlocked = currentConfig.destinations.filter { !$0.needsDeleteKey }
        guard let rows = try? catalog.pendingRemoteDeletions(destinationIDs: unlocked.map(\.id))
            .filter({ ($0.id ?? .max) <= lastDeletion }), !rows.isEmpty
        else { return [] }
        var failures: [String] = []
        let timings = engineHooks.watchdog
        let now = currentDate(), asleep = timeAsleep
        var refused: Set<String> = []
        // Without a lock every row that a catalog copy knows is due at once. A place that turned out to keep the file says
        // until when.
        for var row in rows where row.eligibleAt <= now && !refused.contains(row.destinationID) {
            guard let settings = unlocked.first(where: { $0.id == row.destinationID }),
                  let destination = destination(id: row.destinationID)
            else { continue }
            // Never send the password to a server whose host key nobody trusted.
            guard settings.isTrusted else { continue }
            guard reasonToStopDeletes(asleep: asleep) == nil else { break }
            let key = row.remoteKey
            do {
                try await Watchdog.value(timings, progressBased: false) { _ in try await destination.delete(key: key) }
                row.status = .done
                row.lastError = nil
            } catch DestinationError.notConnected {
                continue
            } catch DestinationError.accessDenied where settings.kind == .s3 {
                // No failure that comes again each day: the files wait for a pasted key, as at a place with a lock.
                refused.insert(settings.id)
                // Read again: this purge can have changed rows of the place already.
                let due = (try? catalog.pendingRemoteDeletions(destinationIDs: [settings.id])) ?? []
                for var other in due where other.eligibleAt <= now {
                    other.lastError = Self.keyRefusedMarker + "The stored key may not delete here."
                    other.updatedAt = currentDate()
                    try? catalog.update(other)
                }
                continue
            } catch {
                let message = UploadWorker.describe(error)
                row.lastError = message
                if case DestinationError.locked(let until) = error {
                    row.eligibleAt = max(until ?? now.addingTimeInterval(Self.lockedRetry), now.addingTimeInterval(60))
                }
                failures.append("\(settings.placeName) could not delete \(key): \(message)")
            }
            row.updatedAt = currentDate()
            try? catalog.update(row)
        }
        return failures
    }

    /// Why no more files may go from the clouds now, in words. Asked before each delete, because the one before can have taken
    /// minutes. The places said that this is the active Mac when it was asleep for `asleep`; a sleep since then, or the news of
    /// another Mac, ends that.
    private func reasonToStopDeletes(asleep: Duration) -> String? {
        do { try requireChangesAllowed() } catch { return error.localizedDescription }
        return timeAsleep - asleep < .seconds(1) ? nil : "This Mac was asleep. Remove the rest again."
    }

    // MARK: - OVH

    /// The places with a delete lock (a bucket with Object Lock).
    private var lockedDestinations: [DestinationSettings] {
        currentConfig.destinations.filter(\.needsDeleteKey)
    }

    /// The start of `RemoteDeletion.lastError` when a place without a delete lock refused the stored key.
    static let keyRefusedMarker = "[key refused] "

    /// The files that only a pasted key can remove: all of the places with a lock, and those whose stored key was refused.
    private func rowsForPastedKey() throws -> (rows: [RemoteDeletion], refusing: [DestinationSettings]) {
        let locked = Set(lockedDestinations.map(\.id))
        let rows = try catalog.pendingRemoteDeletions(destinationIDs: currentConfig.destinations.map(\.id)).filter {
            locked.contains($0.destinationID) || $0.lastError?.hasPrefix(Self.keyRefusedMarker) == true
        }
        let places = Set(rows.map(\.destinationID)).subtracting(locked)
        return (rows, currentConfig.destinations.filter { places.contains($0.id) })
    }

    public func ovhRemovalStatus() async -> OVHRemovalStatus {
        guard let (rows, refusing) = try? rowsForPastedKey(),
              let keys = try? catalog.pendingKeyRemovals(destinationIDs: (lockedDestinations + refusing).map(\.id))
        else { return .none }
        let now = currentDate()
        // Copies of the daily key with an old passphrase go the same way (`Engine+Keys.swift`).
        let dates = rows.map(\.eligibleAt) + keys.map(\.eligibleAt)
        let waiting = dates.filter { $0 > now }
        return OVHRemovalStatus(
            ready: dates.count - waiting.count, waiting: waiting.count, nextReadyDate: waiting.min(),
            refusingPlaces: refusing.map(\.id))
    }

    /// The pasted key is held by a one-off destination inside this call only: never in the config, the keychain,
    /// the catalog or a log, and no error text that Roll stores includes it.
    public func removeFromOVH(accessKeyID: String, secret: String) async throws -> OVHRemovalResult {
        // A recovery waits for the file that goes now (`bringBack`).
        try await recovery.pastedKeyLock.withLock { try await self.removeLocked(accessKeyID: accessKeyID, secret: secret) }
    }

    private func removeLocked(accessKeyID: String, secret: String) async throws -> OVHRemovalResult {
        let keyID = accessKeyID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyID.isEmpty, !secret.isEmpty else { throw EngineError.removalKeyMissing }
        let cold = lockedDestinations + (try rowsForPastedKey().refusing)
        guard !cold.isEmpty else { throw EngineError.noOVHCopy }
        try requireChangesAllowed()
        let asleep = timeAsleep
        let lastDeletion = try await lastRemovableDeletion(destinationIDs: cold.map(\.id))
        let now = currentDate()
        let due = try rowsForPastedKey().rows.filter { $0.eligibleAt <= now }
        let rows = due.filter { ($0.id ?? .max) <= lastDeletion }
        let notSaved = due.count - rows.count
        var removed = 0
        var stillLocked = 0
        var failed = 0
        var message: String?
        let timings = engineHooks.watchdog
        var remotes: [String: any Destination] = [:]
        // Each locked place has its own users: the key of one is refused at the other.
        var refused: Set<String> = []
        for var row in rows where !refused.contains(row.destinationID) {
            guard let settings = cold.first(where: { $0.id == row.destinationID }) else { continue }
            if let reason = reasonToStopDeletes(asleep: asleep) {
                message = reason
                break
            }
            let remote = remotes[settings.id] ?? makeRemovalDestination(settings, accessKeyID: keyID, secret: secret)
            remotes[settings.id] = remote
            let key = row.remoteKey
            // A file without a lock stays in this list when it could not be removed.
            let marker = settings.needsDeleteKey ? "" : Self.keyRefusedMarker
            do {
                try await Watchdog.value(timings, progressBased: false) { _ in try await remote.delete(key: key) }
                row.status = .done
                row.lastError = nil
                removed += 1
            } catch DestinationError.locked(let until) {
                stillLocked += 1
                row.eligibleAt = max(until ?? now.addingTimeInterval(Self.lockedRetry), now.addingTimeInterval(60))
                row.lastError = "\(marker)\(settings.placeName) still keeps this file locked."
            } catch DestinationError.accessDenied {
                failed += 1
                refused.insert(settings.id)
                message = "\(settings.placeName) refused this key. Use the key of a user that may delete there."
                    + (cold.count == 1 ? " Nothing else was removed." : "")
                row.lastError = "\(marker)\(settings.placeName) refused the key."
            } catch {
                failed += 1
                let detail = UploadWorker.describe(error)
                message = message ?? "\(key) could not be removed: \(detail)"
                row.lastError = marker + detail
            }
            row.updatedAt = currentDate()
            try? catalog.update(row)
        }
        if message == nil, failed == 0 {
            for var row in try catalog.pendingKeyRemovals(destinationIDs: cold.map(\.id)) where row.eligibleAt <= now {
                guard await mayRemoveKeyCopy(row), let settings = cold.first(where: { $0.id == row.destinationID }) else { continue }
                if let reason = reasonToStopDeletes(asleep: asleep) {
                    message = reason
                    break
                }
                let remote = remotes[settings.id] ?? makeRemovalDestination(settings, accessKeyID: keyID, secret: secret)
                remotes[settings.id] = remote
                let key = row.remoteKey
                do {
                    try await Watchdog.value(timings, progressBased: false) { _ in try await remote.delete(key: key) }
                    (row.status, row.lastError) = (.done, nil)
                    removed += 1
                } catch DestinationError.locked(let until) {
                    stillLocked += 1
                    row.eligibleAt = max(until ?? now.addingTimeInterval(Self.lockedRetry), now.addingTimeInterval(60))
                    row.lastError = "OVH still keeps this file locked."
                } catch {
                    failed += 1
                    message = message ?? "\(key) could not be removed: \(UploadWorker.describe(error))"
                    row.lastError = UploadWorker.describe(error)
                }
                row.updatedAt = currentDate()
                try? catalog.update(row)
            }
        }
        if message == nil, notSaved > 0 {
            message = "\(notSaved) files wait until a new copy of your library data is in the cloud. Try again in a few minutes."
        }
        if message == nil, stillLocked > 0 {
            message = "\(stillLocked) files are still locked. Album shows them again when their lock ends."
        }
        publishSoon()
        return OVHRemovalResult(removed: removed, stillLocked: stillLocked, failed: failed, message: message)
    }

    private func makeRemovalDestination(_ settings: DestinationSettings, accessKeyID: String, secret: String) -> any Destination {
        if let hook = engineHooks.removalDestination { return hook(settings, accessKeyID, secret) }
        switch settings.kind {
        case .s3:
            return S3Destination(
                id: settings.id,
                settings: S3Settings(
                    endpoint: settings.endpoint ?? "", region: settings.region ?? "", bucket: settings.bucket ?? "",
                    accessKeyID: accessKeyID, storageClass: settings.storageClass ?? DestinationSettings.defaultStorageClass,
                    refusesChecksums: settings.refusesChecksums ?? false, confirmsDeletes: !settings.needsDeleteKey),
                secretAccessKey: secret)
        case .sftp:
            var login = settings
            login.username = accessKeyID
            return Engine.defaultDestination(login, secret)
        case .local:
            return Engine.defaultDestination(settings, nil)
        }
    }
}
