import Foundation
import RollCore
import RollCrypto
import RollSync

// MARK: - Fill in

/// Brings the pictures and the originals of a recovered library back in the background, and checks what the clouds have
/// (`PhotoFiller`). It goes on after a restart: `recoveryItem` says what is left.
extension Engine {
    /// Photos at the same time.
    static let fillLanes = 3
    /// The wait after a full disk, or when the keys cannot be read.
    static let fillRetry: TimeInterval = 600
    /// The wait for the word that this Mac is the active one.
    static let fillRetryWithoutWord: TimeInterval = 3

    /// Does nothing while it runs, when nothing is left, and while it waits.
    func startFillIn() {
        guard hasStarted, !recovery.isLoading, recovery.fillTask == nil, recoverySummary().open > 0, !isMovedFromAnotherMac,
              recovery.fillWaitsUntil.map({ currentDate() >= $0 }) ?? true
        else { return }
        recovery.fillTask = Task { [weak self] in
            await self?.fillIn()
            await self?.fillInEnded()
        }
    }

    func stopFillIn() async {
        let task = recovery.fillTask
        task?.cancel()
        for work in recovery.wantedWork.values { work.cancel() }
        await task?.value
        while !recovery.filling.isEmpty { try? await Task.sleep(for: .milliseconds(20)) }
        recovery.fillWaitsUntil = nil
    }

    private func fillInEnded() {
        recovery.fillTask = nil
    }

    private func fillIn() async {
        if let reason = fillPause() {
            // The user stopped the backup too, and that is what can cost a photo.
            recovery.fillMessage = reason == .userPaused
                ? "Paused. New photos are not backed up either." : "Your photos come back later: \(Self.describe(reason))"
            recovery.fillWaitsUntil = currentDate().addingTimeInterval(5)
            return
        }
        guard let filler = makeFiller() else {
            recovery.fillMessage = "Album cannot read its key in the keychain, or no backup place is connected."
            recovery.fillWaitsUntil = currentDate().addingTimeInterval(60)
            return
        }
        defer { try? FileManager.default.removeItem(at: filler.reader.scratch) }
        recovery.fillWaitsUntil = nil
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<Self.fillLanes {
                group.addTask { [weak self] in
                    while !Task.isCancelled, let id = await self?.nextToFill() { await self?.fill(id, with: filler) }
                }
            }
        }
        guard !Task.isCancelled else { return }
        await fillInPassEnded()
    }

    /// Fill in waits for the same things as the uploads.
    private func fillPause() -> PauseReason? {
        let needsNetwork = currentConfig.destinations.contains { $0.kind != .local }
        return uploadPolicy.pauseReason(needsNetwork: needsNetwork)
    }

    private func makeFiller() -> PhotoFiller? {
        let places = placesToAsk()
        guard !places.isEmpty, let daily = ownDailyIdentity(), let scratch = try? makeRecoveryFolder("photos") else { return nil }
        return PhotoFiller(
            catalog: catalog, reader: BackupReader(places: places, timings: engineHooks.watchdog, scratch: scratch), daily: daily,
            libraryRoot: currentConfig.libraryRoot, thumbsRoot: currentConfig.thumbsURL,
            configured: currentConfig.destinations.map(\.id), copies: localCopies,
            rule: { [weak self] in await self?.fillInRule() ?? FillInRule(limit: nil, inBackup: .notKnownYet) },
            mayMakeCopies: { [weak self] in await self?.mayMakeCopiesNow ?? false },
            makeCopy: { [weak self] in try await self?.makeSmallCopy($0, from: $1) ?? .not }, clock: { [weak self] in self?.fillClock() ?? Date() },
            freeBytes: engineHooks.freeBytes ?? FreeSpace.bytes, claims: recovery.space,
            thumbnailsMade: { [weak self] in await self?.emitEvent(.thumbnailsChanged(contentHashes: [$0.contentHash])) },
            step: recoveryStep)
    }

    /// The space rule for the originals of a recovery. Its conditions are those of a removal (`backupBlock`), without the two that
    /// cannot hold now: that no recovery runs, and that its test is current. The key of this Mac has just opened these files.
    func fillInRule() async -> FillInRule {
        let limit = currentConfig.originalsLimit
        // Without small copies there is nothing to show in the place of an original.
        guard engineHooks.copies != nil else { return FillInRule(limit: limit, inBackup: .mustCome) }
        if backupBlock() == .activeMacNotKnown {
            // Right after a recovery this Mac first says in a cloud that it is the active one.
            await readLibraryInformation(maxAge: .seconds(2))
            if backupBlock() == .activeMacNotKnown { return FillInRule(limit: limit, inBackup: .notKnownYet) }
        }
        return FillInRule(limit: limit, inBackup: mayLeaveOriginalsInBackup ? .mayStay : .mustCome)
    }

    private func nextToFill() -> Int64? {
        guard !recovery.isLoading, fillPause() == nil, recovery.fillWaitsUntil == nil,
              case let busy = recovery.filling.union(recovery.space.wantedIDs),
              let due = try? catalog.dueRecoveryItems(now: currentDate(), limit: busy.count + 1),
              let item = due.first(where: { !busy.contains($0.assetID) })
        else { return nil }
        recovery.filling.insert(item.assetID)
        return item.assetID
    }

    private func fill(_ assetID: Int64, with filler: PhotoFiller) async {
        defer { recovery.filling.remove(assetID) }
        do {
            try await filler.work(on: assetID)
            recovery.fillMessage = nil
        } catch {
            guard !Task.isCancelled, !(error is CancellationError), !(error is SpaceClaims.GivesWay) else { return }
            noteFillFailure(assetID, error: error)
        }
    }

    private func noteFillFailure(_ assetID: Int64, error: any Error) {
        let retry = currentDate().addingTimeInterval(Self.fillRetry)
        guard var item = try? catalog.recoveryItem(assetID: assetID), item.state == .fill || item.state == .check || item.needsCheck
        else { return }
        if error is PhotoFiller.NotKnownYet {
            item.nextAttemptAt = currentDate().addingTimeInterval(Self.fillRetryWithoutWord)
        } else if let error = error as? PhotoFiller.NeedsSpace {
            // The others that waited for room need no look of their own.
            if item.needsSpace, error.isForAll { try? catalog.postponeRecoveryItemsThatNeedSpace(until: retry) }
            (item.needsSpace, item.nextAttemptAt, item.lastError) = (true, retry, nil)
        } else if error is PhotoFiller.DiskFull || ImportPipeline.isDiskFull(error) {
            // The originals on this Mac can leave meanwhile (`isRecoveringMoreThanSpaceAllows`). Fill in itself goes on: what needs
            // no download has to come to its end for that.
            recovery.fillMessage = nil
            if item.localCandidate == nil, (error as? PhotoFiller.DiskFull)?.isForAll != false {
                try? catalog.postponeRecoveryDownloads(until: retry)
            }
            (item.needsSpace, item.nextAttemptAt, item.lastError) = (true, retry, nil)
        } else {
            let message = UploadWorker.describe(error)
            recovery.fillMessage = message
            item.nextAttemptAt = currentDate().addingTimeInterval(RetryPolicy.delay(attempt: item.attempts))
            item.attempts += 1
            item.lastError = message
        }
        try? catalog.saveRecoveryItem(item)
    }

    /// Nothing is due any more: finished, or the rest waits for its next try.
    private func fillInPassEnded() async {
        recovery.cachedSummary = nil
        guard recoverySummary().open == 0 else {
            if recovery.fillWaitsUntil == nil {
                let next = (try? catalog.nextRecoveryAttempt()) ?? nil
                recovery.fillWaitsUntil = max(next ?? .distantPast, currentDate().addingTimeInterval(1))
            }
            return
        }
        recovery.fillMessage = nil
        guard (try? catalog.clearFinishedRecovery()) == true else { return }
        recovery.cachedSummary = nil
        emitEvent(.assetsChanged)
        emitEvent(.recoveryChanged)
        // Photos that came from details files have no people yet, and what one cloud lacks can go there now.
        await faces.schedule()
        await groups.schedule()
        reconcileSoon()
        tendLibrarySoon()
        publishSoon()
    }

    // MARK: - A photo that the user wants now

    /// Before an original is used: a photo that is still in the clouds comes first, and this call waits for it.
    func bringBackNow(assetID: Int64) async throws {
        recovery.space.want(assetID)
        defer { recovery.space.doNotWant(assetID) }
        while recovery.filling.contains(assetID), try catalog.recoveryItem(assetID: assetID)?.state == .fill {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard var item = try catalog.recoveryItem(assetID: assetID), item.state == .fill || item.state == .waiting else { return }
        guard item.state == .fill else {
            throw EngineError.noCopyAvailable(try catalog.asset(id: assetID)?.originalName ?? "this photo")
        }
        guard !recovery.isLoading else { throw EngineError.recoveryInProgress }
        guard let filler = makeFiller() else { throw EngineError.keysMissing }
        defer { try? FileManager.default.removeItem(at: filler.reader.scratch) }
        // When this try fails, the photo is the next one in the background.
        item.wantedAt = currentDate()
        item.nextAttemptAt = nil
        try catalog.saveRecoveryItem(item)
        // A task of its own, so that a stop of the engine can end it.
        let work = Task { try await filler.work(on: assetID, isWanted: true) }
        recovery.filling.insert(assetID)
        recovery.wantedWork[assetID] = work
        defer {
            recovery.wantedWork[assetID] = nil
            recovery.filling.remove(assetID)
        }
        try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
        if try catalog.isWaitingForFile(assetID: assetID) {
            throw EngineError.noCopyAvailable(try catalog.asset(id: assetID)?.originalName ?? "this photo")
        }
    }
}
