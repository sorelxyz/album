import Foundation
import RollCore
import RollCrypto
import RollIngest
import RollSync

// MARK: - Space

/// The space of the originals on this Mac: the limit, the small copies that stay in their place, and the background work
/// that makes both true. What leaves, and when, is `removeOriginal` alone.
extension Engine {
    /// What the space work keeps in memory.
    struct SpaceMemory {
        var task: Task<Void, Never>?
        /// Something changed that the running pass does not know: it ends soon, and the next one starts at once.
        var isWanted = true
        /// The changes of the catalog that the last pass saw, and when it ended.
        var seenChanges: UInt64 = .max
        var endedAt: ContinuousClock.Instant?
        /// Looked at again at this time, also when nothing changes.
        var nextPass = Date.distantPast
        /// Why the last pass could not make room.
        var block: SpaceBlock?
        /// So many passes ended one after the other because a place was away.
        var awayPasses = 0
        /// A copy filled the disk, whatever macOS says about the free space: no other one before this time.
        var diskIsFullUntil: Date?
        /// Originals that something uses now (`withOriginal`). They stay.
        var holds: [Int64: Int] = [:]
        /// Originals on their way back.
        var downloads: [Int64: OriginalDownload] = [:]
        /// How many of them load now; the others wait for their turn.
        var downloading = 0
        /// Why the last pass could not bring every original back before a place is changed.
        var notBack: NotBack?
    }

    /// Editing copies on their way to one place at the same time: the encrypted files need space too.
    static let openCopyUploads = 40
    /// After this many photos that a place turned out not to have, a pass ends: something is wrong with that place.
    static let missingAnswers = 3
    static let spaceInterval: TimeInterval = 3600

    // MARK: - API

    public func spaceStatus() async -> SpaceStatus {
        let counts = (try? catalog.spaceCounts()) ?? SpaceCounts()
        let limit = currentConfig.originalsLimit
        var block: SpaceBlock?
        if let limit, counts.usedBytes > limit { block = spaceBlock() ?? space.block }
        // `placeChange` says it.
        if case .placeChanges = block { block = nil }
        let areCopiesMissing = counts.copiesReady < counts.copiesPossible
        let copiesWait = areCopiesMissing && block?.isLowSpace != true
            ? copiesBlock(for: .photo, makesRoom: false).flatMap { $0.isLowSpace ? $0 : nil } : nil
        return SpaceStatus(
            usedBytes: counts.usedBytes, limitBytes: limit, originalsHere: counts.originalsHere,
            originalsOnlyInBackup: counts.originalsOnlyInBackup, editingCopiesReady: counts.copiesReady,
            editingCopiesTotal: counts.copiesPossible, originalsWithoutCopy: counts.originalsWithoutCopy,
            failedVideos: counts.failedVideos, failedPhotos: counts.failedPhotos, copiesBytes: counts.copiesBytes,
            copiesWait: copiesWait?.message, damagedOriginals: counts.damagedNames, blockedReason: block?.message,
            placeChange: placeChangeMessage)
    }

    /// What `setOriginalsLimit(bytes)` would do, as far as it is known now: the same order and the same rules for the small
    /// copies as in `makeRoom`. Only originals that are in both places are promised, and "now" only when both places answer.
    public func previewOriginalsLimit(_ bytes: Int64) async throws -> SpacePreview {
        let ids = currentConfig.destinations.map(\.id), hasBothPlaces = BackupRule.bothCopiesConfigured(ids)
        var used = try catalog.localBytes()
        var preview = SpacePreview(block: spaceBlock())
        // Why the small copies of some have to wait, and whether the one of any other can be made.
        var blocks: [MediaKind: SpaceBlock] = [:], isAnyPossible = false
        var first: Int64?
        for candidate in leavingOrder(try catalog.leavingCandidates(placeIDs: ids).filter({ !$0.hasFailed })) {
            guard used > bytes else { break }
            guard hasBothPlaces, candidate.isInBothPlaces else {
                preview.waiting += 1
                continue
            }
            used -= candidate.byteSize
            first = first ?? candidate.assetID
            guard !candidate.hasCopy else {
                preview.leaving += 1
                preview.leavingBytes += candidate.byteSize
                continue
            }
            preview.afterCopies += 1
            preview.afterCopiesBytes += candidate.byteSize
            if let why = copiesBlock(for: candidate.kind, makesRoom: true) { blocks[candidate.kind] = why } else { isAnyPossible = true }
        }
        preview.copiesBlock = blocks[.photo] ?? blocks[.video]
        // "Of videos" says that the photos go on. Without any, it is about all.
        if !isAnyPossible, preview.copiesBlock == .lowSpaceForVideos { preview.copiesBlock = .lowSpace(gigabytes: 20) }
        // The limit is kept without them.
        if used <= bytes { preview.waiting = 0 }
        if preview.block == nil, let first { preview.block = await placeThatIsAway(assetID: first, limit: SpaceRule.questionTime) }
        return preview
    }

    /// Nil: "Keep all originals". Nothing leaves from now on. An original that left before stays only in the backup until
    /// something needs it: a zoom, an export, an AI edit or the user (`originalURL`).
    public func setOriginalsLimit(_ bytes: Int64?) async throws {
        try changeConfig {
            $0.originalsLimit = bytes.map { max(0, $0) }
        }
        space.block = nil
        spaceWorkWanted()
        emitEvent(.spaceChanged)
    }

    /// The small copies that did not work are tried once more.
    public func retrySmallCopies() async throws {
        try catalog.retryFailedCopies()
        spaceWorkWanted()
        emitEvent(.spaceChanged)
    }

    /// The user looks at these, edits them or exports them: they are the last ones to leave.
    public func noteUse(assetIDs: [Int64]) async {
        _ = try? catalog.noteUse(assetIDs: assetIDs, now: currentDate())
    }

    /// What can be opened at once: the original when it is on this Mac, else the small copy. Without both, the small copy
    /// comes from a cloud, and as the last way the original.
    public func editSourceURL(assetID: Int64) async throws -> EditSource {
        guard let asset = try catalog.asset(id: assetID) else { throw CatalogError.notFound("asset \(assetID)") }
        await noteUse(assetIDs: [assetID])
        return try await editSource(asset)
    }

    /// `editSourceURL` that does not count as a use.
    func editSource(_ asset: Asset) async throws -> EditSource {
        guard let assetID = asset.id else { throw CatalogError.notFound("asset") }
        if let path = asset.localPath, FileManager.default.fileExists(atPath: path) {
            return .original(URL(fileURLWithPath: path))
        }
        if let copy = localCopies.readyURL(asset) { return .editingCopy(copy) }
        if asset.kind == .photo, let copy = await downloadedCopy(asset) { return .editingCopy(copy) }
        return .original(try await resolveOriginal(assetID: assetID))
    }

    private func downloadedCopy(_ asset: Asset) async -> URL? {
        let places = backupPlaces()
        guard !places.isEmpty, let daily = ownDailyIdentity(), let scratch = try? makeRecoveryFolder("copy") else { return nil }
        defer { try? FileManager.default.removeItem(at: scratch) }
        let download = EditingCopyDownload(
            catalog: catalog, reader: BackupReader(places: places, timings: engineHooks.watchdog, scratch: scratch),
            copies: localCopies, daily: daily)
        guard (try? await download.fetch(asset)) == true else { return nil }
        emitEvent(.spaceChanged)
        return localCopies.readyURL(asset)
    }

    /// The error that a person reads when no place answers. `nonisolated(nonsending)`: it runs where the caller does.
    nonisolated(nonsending) static func sayingOutOfReach<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch DestinationError.unreachable {
            throw EngineError.originalOutOfReach
        } catch is WatchdogError {
            throw EngineError.originalOutOfReach
        }
    }

    /// Keeps the original on this Mac while `body` uses it: an export or an upload that opens the file more than once.
    func withOriginal<T>(assetID: Int64, _ body: (URL) async throws -> T) async throws -> T {
        space.holds[assetID, default: 0] += 1
        defer {
            let left = (space.holds[assetID] ?? 1) - 1
            space.holds[assetID] = left > 0 ? left : nil
        }
        return try await body(try await originalURL(assetID: assetID))
    }

    // MARK: - The background work

    func spaceWorkWanted() {
        space.isWanted = true
        startSpaceWork()
    }

    /// From the engine's tick. A pass starts when something asked for it, when the catalog changed, and every hour.
    func startSpaceWork() {
        guard hasStarted, space.task == nil, !recovery.isLoading, !isImporting, !isMovedFromAnotherMac else { return }
        let hasChanged = catalogChanges != space.seenChanges
        // Uploads change the catalog all the time. While a place is away nothing can leave, so the pause grows (10 seconds, 20,
        // and so on up to about 10 minutes).
        let pause = engineHooks.tick * (20 << min(space.awayPasses, 6))
        let isQuiet = space.endedAt.map { ContinuousClock.now - $0 > pause } ?? true
        guard space.isWanted || (hasChanged && isQuiet) || currentDate() >= space.nextPass else { return }
        space.isWanted = false
        space.seenChanges = catalogChanges
        space.task = Task { [weak self] in
            await self?.spacePass()
            await self?.spacePassEnded()
        }
    }

    /// No pass runs and none is asked for.
    var isSpaceWorkDone: Bool { space.task == nil && !space.isWanted }

    private func spacePassEnded() {
        space.task = nil
        space.endedAt = .now
        if case .noAnswer = space.block { space.awayPasses += 1 } else { space.awayPasses = 0 }
        if copiesBlock(for: .video, makesRoom: true) != nil {
            // Nobody tells when the Mac is on power again.
            space.nextPass = currentDate().addingTimeInterval(300)
            return
        }
        let next = [MediaKind.photo, .video].compactMap { (try? catalog.nextCopyAttempt(kind: $0)) ?? nil }.min()
        space.nextPass = min(
            currentDate().addingTimeInterval(Self.spaceInterval),
            max(next ?? .distantFuture, currentDate().addingTimeInterval(60)))
    }

    /// Ends the work and waits for it. A video encode that is cut off hard can take the encoder of this Mac with it.
    func stopSpaceWork() async {
        let downloads = space.downloads.values.map(\.task)
        for download in downloads { download.cancel() }
        space.task?.cancel()
        await space.task?.value
        for download in downloads { _ = await download.result }
        space.isWanted = true
    }

    /// True while the running pass should go on with small things.
    var spaceGoesOn: Bool { !Task.isCancelled && !space.isWanted && !isImporting && !recovery.isLoading }

    private func spacePass() async {
        noteDateForRecoveryTest()
        try? catalog.giveUpInterruptedCopies()
        await settleLeavingOriginals()
        await bringBackForPlaces()
        await bringBackForPlaceChange()
        await makeRoom()
        await sendEditingCopies()
        await makeEditingCopies()
    }

    // MARK: Room

    private func makeRoom() async {
        guard let limit = currentConfig.originalsLimit, let used = try? catalog.localBytes(), used > limit else {
            noteBlock(nil)
            return
        }
        if let block = spaceBlock() { return noteBlock(block) }
        var block = SpaceBlock.onlyFixedOriginals
        // The one that the user can do something about.
        var refused: String?
        var tooSlow: String?
        var interrupted: String?
        var missing = 0
        var removed = 0
        defer { if removed > 0 { emitEvent(.assetsChanged); emitEvent(.spaceChanged) } }
        /// Low space for photos says more than low space for videos.
        func note(_ why: SpaceBlock) {
            if why != .lowSpaceForVideos || !block.isLowSpace { block = why }
        }
        let candidates = (try? catalog.leavingCandidates(placeIDs: currentConfig.destinations.map(\.id))) ?? []
        // A place was away. It is asked before the next original is read for nothing.
        if space.awayPasses > 0, let first = candidates.first(where: \.isInBothPlaces),
           let block = await placeThatIsAway(assetID: first.assetID) { return noteBlock(block) }
        for candidate in leavingOrder(candidates) {
            guard spaceGoesOn else { return }
            var reason = await reasonAfterRemoval(candidate)
            if reason == .noCopy {
                // Enough left meanwhile: no encode for nothing.
                if let left = try? catalog.localBytes(), left <= limit { return noteBlock(nil) }
                // The small copy comes first. It is made only for an original that has everything else.
                if let why = copiesBlock(for: candidate.kind, makesRoom: true) { note(why); continue }
                guard await makeCopy(assetID: candidate.assetID) else {
                    if let why = copiesBlock(for: candidate.kind, makesRoom: true) { note(why) }
                    if let name = nameOfInterrupted(candidate.assetID) { interrupted = interrupted ?? name }
                    continue
                }
                reason = await removeOriginal(assetID: candidate.assetID)
            }
            switch reason {
            case nil:
                removed += 1
                if removed.isMultiple(of: 25) { emitEvent(.spaceChanged) }
            case .noNeed: return noteBlock(nil)
            case .blocked(let why): return noteBlock(why)
            case .notConfirmed(let place): return noteBlock(.noAnswer(place: place))
            case .missing:
                missing += 1
                if missing >= Self.missingAnswers { return noteBlock(.waitsForBackup) }
                block = .waitsForBackup
            case .refused: refused = try? refused ?? catalog.asset(id: candidate.assetID)?.originalName
            case .answersTooOld: tooSlow = try? tooSlow ?? catalog.asset(id: candidate.assetID)?.originalName
            case .stopped, .placesChanged: return
            case .damaged, .noCopy, .notHere, .deleted, .held: continue
            case .inUse, .recovering, .uploading, .notInBothPlaces, .onItsCard, .fileChanged, .notSettled:
                if block == .onlyFixedOriginals { block = .waitsForBackup }
            }
        }
        let left = (try? catalog.localBytes()) ?? 0
        guard left > limit else { return noteBlock(nil) }
        noteBlock(
            refused.map { .refused(name: $0) } ?? interrupted.map { .interrupted(name: $0) } ?? tooSlow.map { .slowPlaces(name: $0) }
                ?? block)
    }

    /// The least recently used first. When a small copy cannot be made now, or when the disk is so full that not every one
    /// can, the originals that have theirs come before the others: they need nothing, and they make room for the rest. One
    /// whose copy stopped this Mac is the last.
    private func leavingOrder(_ candidates: [LeavingCandidate]) -> [LeavingCandidate] {
        let blocks = [MediaKind.photo, .video].reduce(into: [:]) { $0[$1] = copiesBlock(for: $1, makesRoom: true) }
        func rank(_ candidate: LeavingCandidate) -> Int {
            if candidate.hasCopy { return 0 }
            if candidate.isInterrupted { return 3 }
            return blocks[candidate.kind] != nil ? 2 : blocks.isEmpty ? 0 : 1
        }
        let ranked = candidates.map { (rank: rank($0), candidate: $0) }
        return (0...3).flatMap { rank in ranked.filter { $0.rank == rank }.map(\.candidate) }
    }

    private func nameOfInterrupted(_ assetID: Int64) -> String? {
        guard (try? catalog.localCopy(assetID: assetID))?.state == .interrupted else { return nil }
        return try? catalog.asset(id: assetID)?.originalName
    }

    /// `removeOriginal`, without the long work for a photo that the catalog already keeps here.
    private func reasonAfterRemoval(_ candidate: LeavingCandidate) async -> StayReason? {
        let ids = currentConfig.destinations.map(\.id)
        if !candidate.hasCopy,
           let reason = try? catalog.reasonToStay(assetID: candidate.assetID, placeIDs: ids, now: currentDate()) { return reason }
        return await removeOriginal(assetID: candidate.assetID)
    }

    private func noteBlock(_ block: SpaceBlock?) {
        guard space.block != block else { return }
        space.block = block
        emitEvent(.spaceChanged)
    }

    // MARK: Small copies

    /// On power, and not when the Mac is hot.
    var mayMakeCopies: Bool {
        guard engineHooks.copies != nil else { return false }
        if let hook = engineHooks.mayMakeCopies { return hook() }
        let process = ProcessInfo.processInfo
        return !PowerNetworkPolicy.readBattery().onBattery && !process.isLowPowerModeEnabled
            && process.thermalState != .serious && process.thermalState != .critical
    }

    /// For Fill in, which has its own rule for the space.
    var mayMakeCopiesNow: Bool { mayMakeCopies && !isImporting }

    /// Why the space work makes no small copy now. Nil: nothing speaks against it. `makesRoom`: the original leaves right
    /// after it. Then the copy of a photo may use some of the space that is kept free, or a full disk would stay full. An
    /// encode of a video never does.
    private func copiesBlock(for kind: MediaKind, makesRoom: Bool) -> SpaceBlock? {
        guard mayMakeCopies else { return .waitsForPower }
        if let until = space.diskIsFullUntil, currentDate() < until { return .lowSpace(gigabytes: 20) }
        let isLower = makesRoom && kind == .photo, floor = isLower ? FillInSpace.floorToMakeRoom : FillInSpace.floor
        guard let free = (engineHooks.freeBytes ?? FreeSpace.bytes)(currentConfig.appSupport), free < floor else { return nil }
        return makesRoom && kind == .video ? .lowSpaceForVideos : .lowSpace(gigabytes: isLower ? 10 : 20)
    }

    /// Makes a small copy, and ends the encode in an orderly way when an import starts, when the Mac goes on battery or into
    /// Low Power Mode, or when it gets hot. Then it throws `CancellationError`.
    func makeSmallCopy(_ asset: Asset, from original: URL) async throws -> LocalCopies.Made {
        let copies = localCopies, tick = engineHooks.tick
        let work = Task { try await copies.make(asset, from: original) }
        let watch = Task {
            while mayMakeCopiesNow {
                guard (try? await Task.sleep(for: tick)) != nil else { return }
            }
            work.cancel()
        }
        defer { watch.cancel() }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    /// Makes the small copy of a photo or video from its original on this Mac. True when it is ready.
    private func makeCopy(assetID: Int64) async -> Bool {
        guard let asset = try? catalog.asset(id: assetID), let path = asset.localPath,
              // A copy that is ready and does not pass its check is made again.
              (try? catalog.localCopy(assetID: assetID))?.state == .ready || (try? localCopies.isDue(asset)) == true
        else { return false }
        let made: LocalCopies.Made?
        do {
            made = try await makeSmallCopy(asset, from: URL(fileURLWithPath: path))
        } catch {
            if error is LocalCopies.DiskFull { space.diskIsFullUntil = currentDate().addingTimeInterval(Self.spaceInterval) }
            made = nil
        }
        if made == .damagedOriginal { try? catalog.noteDamagedOriginal(assetID: assetID, now: currentDate()) }
        guard made != nil else { return false }
        emitEvent(.spaceChanged)
        return made == .ready
    }

    /// The editing copies of all photos, the newest first, also with "Keep all originals": they go to the backup too, so
    /// that a recovery has something to show and to edit long before the originals are there. Small videos are made only when
    /// one is needed (`makeRoom`).
    private func makeEditingCopies() async {
        while spaceGoesOn, copiesBlock(for: .photo, makesRoom: false) == nil,
              let asset = try? catalog.nextPhotoWithoutCopy(
                  version: localCopies.maker.photoVersion, build: localCopies.build, now: currentDate()),
              let id = asset.id {
            _ = await makeCopy(assetID: id)
            // A row must be there now, or the same photo comes again.
            guard (try? localCopies.isDue(asset)) == false || (try? catalog.isDamagedOriginal(assetID: id)) == true else { return }
            await sendEditingCopies()
        }
    }

    private func sendEditingCopies() async {
        guard engineHooks.copies != nil, isActiveMac, !isRecoveringMoreThanSpaceAllows, !currentConfig.recipients.isEmpty,
              let recipients = try? currentConfig.recipients.map({ try AgeRecipient(bech32: $0) }),
              let unlisted = try? catalog.placeChecks()
        else { return }
        let staging = stagingStore, catalog = self.catalog, copies = localCopies, now = currentDate()
        try? catalog.retireCopiesWithoutFile(now: now)
        guard let open = try? catalog.openCopyUploads() else { return }
        // Each place has its own number: one that is away does not stop the other.
        var places: [Int64: [String]] = [:]
        var waiting: [Int64] = []
        for id in currentConfig.destinations.map(\.id) where !unlisted.contains(id) {
            let limit = Self.openCopyUploads - (open[id] ?? 0)
            for photo in (try? catalog.copiesToUpload(destinationIDs: [id], limit: limit)) ?? [] {
                if places[photo] == nil { waiting.append(photo) }
                places[photo, default: []].append(id)
            }
        }
        guard !waiting.isEmpty else { return }
        let (photos, wanted) = (waiting, places)
        await withStagingHeld {
            _ = try? await LocalCopies.detached {
                for id in photos {
                    try Task.checkCancellation()
                    guard let asset = try catalog.asset(id: id), asset.deletedAt == nil else { continue }
                    guard let copy = copies.readyURL(asset) else {
                        // Somebody deleted it: it is made again when the original is here.
                        try catalog.removeLocalCopy(assetID: id)
                        continue
                    }
                    try? staging.stageEditingCopy(copy, asset: asset, recipients: recipients, destinationIDs: wanted[id] ?? [], now: now)
                }
            }
        }
        wakeUploadWorkers()
    }

    // MARK: Places that lack a photo

    /// A place that moved, or that lost a file, gets its photos from the originals on this Mac. An original that is only in
    /// the backup comes back for that, a few at a time, and leaves again by the space rule.
    private func bringBackForPlaces() async {
        guard isActiveMac, !isRecovering, !currentConfig.uploadsPaused, ownDailyIdentity() != nil,
              let unlisted = try? catalog.placeChecks()
        else { return }
        let ids = currentConfig.destinations.map(\.id).filter { !unlisted.contains($0) }
        guard let photos = try? catalog.onlyInBackupAndNotEverywhere(destinationIDs: ids, limit: 10), !photos.isEmpty else { return }
        for id in photos {
            guard spaceGoesOn, let asset = try? catalog.asset(id: id) else { return }
            let free = (engineHooks.freeBytes ?? FreeSpace.bytes)(currentConfig.libraryRoot) ?? .max
            guard FillInSpace.keepsOriginal(byteSize: asset.byteSize, freeBytes: free),
                  (try? await resolveOriginal(assetID: id)) != nil
            else { break }
            try? catalog.checkRelocatedAgain(assetID: id)
        }
        wakeUploadWorkers()
        reconcileSoon()
    }
}
