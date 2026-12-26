import Foundation
import RollCore
import RollCrypto

// MARK: - Recovery

/// Getting the whole library back from the cloud copies.
///
/// 1. `findLibrary` opens the backup with a key and looks for the copy of the catalog that should come back. It writes
///    nothing, and what it learned about the keys stays in memory (`HeldLibrary`).
/// 2. `recoverLibrary` makes the new catalog in a file of its own (`LibraryLoader`) and puts it in place in one step.
///    Before that step this Mac is as it was; after it, the library is here, also when Album stops at any moment.
/// 3. Fill in brings the originals back in the background (`Engine+FillIn.swift`).
///
/// Which Mac is active and the objects that this needs in the clouds: `Engine+ActiveMac.swift`.
extension Engine {
    /// What the recovery keeps between two calls.
    struct RecoveryMemory {
        /// A catalog is being made, or is about to replace the one of this Mac.
        var isLoading = false
        var held: HeldLibrary?
        var heldEnd: Task<Void, Never>?
        /// The library information that was read, by object name. A valid object never changes.
        var information: [String: LibraryInformation] = [:]
        /// When a cloud last answered, and how long this Mac had slept when one last said which Mac is active.
        var informationReadAt: ContinuousClock.Instant?
        var understoodAtSleep: Duration?
        /// When the question was asked that a cloud last answered with it. The links ask again after a minute, and then wait while
        /// nobody answers (`mayWriteLinks`).
        var understoodAt: ContinuousClock.Instant?
        var linksWaitUntil: ContinuousClock.Instant?
        var lastReading: InformationReading?
        /// `lastReading` left out places that did not answer at once.
        var isReadingQuick = false
        let informationLock = AsyncLock()
        /// For the questions of catalog copies. A usual question can wait minutes for a silent place, and a copy holds its lane.
        let quickInformationLock = AsyncLock()
        /// Questions in a row that no cloud answered, and when the next one is due.
        var questionsWithoutAnswer = 0
        var asksAgainAt: Date?
        /// When the last question without any answer ended.
        var silentAt: ContinuousClock.Instant?
        /// Checks of a claim in a row that found no end, and when the next one is due.
        var claimChecks = 0
        var claimAsksAt: Date?
        /// When a place refused the user name or the password.
        var refusedAt: [String: Date] = [:]
        /// The question that a catalog copy waits for.
        var askTask: Task<Void, Never>?
        let sleepMeter = SleepMeter()
        /// What the last tick saw.
        var asleepAtTick: Duration?
        var hadNetwork = true
        /// The space rule and the daily purge are due.
        var removalsWait = false
        /// Set when the newest reading had objects that did not pass the check.
        var hasInvalidInformation = false
        /// The catalog was made on other hardware. Nil: not looked at yet.
        var isMoved: Bool?
        var tendTask: Task<Void, Never>?
        var tendsAgain = false
        /// The information that this Mac wrote was not seen in a cloud yet, or an old copy of the key can go.
        var hasOpenClaim = false
        var claimLookedAt = Date.distantPast
        /// The places that had the copy for a new passphrase when it was last read back.
        var passphraseSeenIn: Set<String> = []
        /// Place → the claim that passed its check for this place in this run of Album, and when.
        var claimsLeft: [String: (key: String, at: ContinuousClock.Instant, date: Date)] = [:]
        /// When places that did not answer were last looked at again.
        var checkedPlacesAt = Date.distantPast
        /// The look through new places that runs now. True when it learned something.
        var placesTask: Task<Bool, Never>?
        var fillTask: Task<Void, Never>?
        /// Photos that Fill in works on now.
        var filling: Set<Int64> = []
        /// The photos among them that the user asked for.
        var wantedWork: [Int64: Task<Void, any Error>] = [:]
        let space = SpaceClaims()
        var fillMessage: String?
        var fillWaitsUntil: Date?
        var cachedSummary: (count: UInt64, value: RecoverySummary)?
        /// The summary that the app was told about.
        var shownSummary = RecoverySummary()
        var tickedAt: (count: UInt64, at: Date) = (.max, .distantPast)
        var removalTask: Task<Void, Never>?
        /// Held while files go with a pasted key.
        let pastedKeyLock = AsyncLock()
        /// The full connection test of each place after a recovery.
        var placeTests: Task<Void, Never>?
        /// The last remote deletion that the automatic removal was allowed to do.
        var removedUpTo: Int64 = 0
        /// Copies of the daily key that could not go now: they are looked at again in an hour, not with every tick.
        var keptKeyCopies: Set<Int64> = []
    }

    /// Tells how long the Mac slept: one clock goes on then, the other one does not.
    struct SleepMeter: Sendable {
        private let continuous = ContinuousClock.now
        private let suspending = SuspendingClock.now
        var asleep: Duration { (ContinuousClock.now - continuous) - (SuspendingClock.now - suspending) }
    }

    var timeAsleep: Duration { engineHooks.timeAsleep?() ?? recovery.sleepMeter.asleep }

    struct RecoverySummary: Equatable {
        /// Pictures that are back, all of this recovery, and photos with something left to do.
        var done = 0, total = 0, open = 0
        /// Photos among the open ones that wait for more room on this Mac.
        var needsSpace = 0
        /// What to say about the photos that wait for their file; nil without any.
        var waiting: String?
    }

    static func missingMessage(_ count: Int) -> String {
        count == 1
            ? "1 photo is \(missingWords). Album keeps its place: import its file again if you have it."
            : "\(count) photos are \(missingWords). Album keeps their place: import their files again if you have them."
    }

    private static let missingWords = "missing in your backup"

    /// True for a `missingMessage` (the app then offers to show the photos).
    public static func isMissingPhotosMessage(_ message: String) -> Bool { message.contains(missingWords) }

    /// Photos that wait for their file, one sentence for each reason.
    static func waitingMessage(missing: Int = 0, neverUploaded: Int = 0, otherCopy: Int = 0, archived: Int = 0) -> String {
        [
            missing > 0 ? missingMessage(missing) : nil,
            neverUploaded == 0 ? nil : neverUploaded == 1
                ? "1 photo never reached a backup place. It comes back when you import its file again."
                : "\(neverUploaded) photos never reached a backup place. They come back when you import their files again.",
            otherCopy == 0 ? nil : otherCopy == 1
                ? "1 photo can only be in a backup place that is not connected or does not answer. Album looks there when it can."
                : "\(otherCopy) photos can only be in a backup place that is not connected or does not answer. Album looks there when it can.",
            archived == 0 ? nil : archived == 1
                ? "1 photo is only in a cold archive, and Album cannot read it there. Import its file again if you have it."
                : "\(archived) photos are only in a cold archive, and Album cannot read them there. Import their files again if you have them.",
        ].compactMap(\.self).joined(separator: " ")
    }

    /// Another Mac went on with the library before this one could say that it is the active one. The app shows the same sentence.
    public static func lateClaimMessage(name: String?, hasNewerWork: Bool, savedAs file: String? = nil) -> String {
        let other = name.map { "“\($0)”" } ?? "Another Mac"
        return (hasNewerWork
            ? "\(other) saved newer work, so this Mac only shows the library now."
            : "\(other) uses the library now, so this Mac only shows it.")
            + (file.map { " Your changes on this Mac are saved in \($0)." } ?? "")
    }

    static func unknownFilesMessage(_ count: Int) -> String {
        count == 1
            ? "1 file in the backup has no readable details, so Album cannot bring it back."
            : "\(count) files in the backup have no readable details, so Album cannot bring them back."
    }

    // MARK: - Unlock and Find

    public func findLibrary(key: RecoveryKey) async throws -> FoundLibrary {
        guard !recovery.isLoading else { throw EngineError.recoveryInProgress }
        dropHeldLibrary()
        let folder = try makeRecoveryFolder("find")
        do {
            var held = try await find(key: key, folder: folder)
            // Another search or a recovery can have started meanwhile: the last one counts.
            guard !recovery.isLoading else { throw EngineError.recoveryInProgress }
            dropHeldLibrary()
            held.foundAt = currentDate()
            recovery.held = held
            let id = held.found.id
            recovery.heldEnd = Task { [weak self] in
                try? await Task.sleep(for: .seconds(HeldLibrary.lifetime))
                guard !Task.isCancelled else { return }
                await self?.dropHeldLibrary(id: id)
            }
            return held.found
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    private func find(key: RecoveryKey, folder: URL) async throws -> HeldLibrary {
        let finder = try libraryFinder(folder: folder)
        let keys = try await finder.unlock(key)
        return try await finder.find(keys)
    }

    func libraryFinder(folder: URL) throws -> LibraryFinder {
        let places = backupPlaces(), leftOut = placesLeftOut()
        guard !places.isEmpty else {
            throw EngineError.invalidDestination(
                leftOut.isEmpty ? "Connect a backup place first." : leftOut.values.sorted().joined(separator: " "))
        }
        let ends = places.map { (id: $0.id, destination: $0.destination) }
        return LibraryFinder(
            reader: BackupReader(places: places, timings: engineHooks.watchdog, scratch: folder), folder: folder,
            now: currentDate(),
            proofHeader: { [weak self] in try await self?.findProofHeader(places: ends, scratch: folder) }, leftOut: leftOut)
    }

    /// The connected places that can be read now, cloud copy 1 first. A place whose password the keychain refuses, or whose
    /// server nobody trusted yet, is not among them.
    func backupPlaces() -> [BackupPlace] {
        currentConfig.destinations
            .filter(\.isTrusted)
            .compactMap { settings in destination(id: settings.id).map { BackupPlace(settings: settings, destination: $0) } }
            .sorted { ($0.tier == .hot ? 0 : 1) < ($1.tier == .hot ? 0 : 1) }
    }

    /// The places that are asked without the user. One that refused the password is not tried again for an hour, unless its settings
    /// change: a server can lock out who tries too often.
    func placesToAsk() -> [BackupPlace] {
        backupPlaces().filter { place in
            recovery.refusedAt[place.id].map { !(0..<Self.refusalLasts).contains(currentDate().timeIntervalSince($0)) } ?? true
        }
    }

    private static let refusalLasts: TimeInterval = 3600

    /// The configured places that are not in `backupPlaces`, and why.
    func placesLeftOut() -> [String: String] {
        var result: [String: String] = [:]
        for settings in currentConfig.destinations {
            if settings.kind == .sftp, settings.hostKey == nil {
                result[settings.id] = "Album did not look in \(settings.placeName): its server is not trusted yet. Test the connection there."
            } else if destination(id: settings.id) == nil {
                result[settings.id] = "Album did not look in \(settings.placeName): it cannot read the password in the keychain."
            }
        }
        return result
    }

    /// Forgets the keys of a search and removes its files.
    private func dropHeldLibrary(id: String? = nil) {
        guard let held = recovery.held, id == nil || held.found.id == id else { return }
        recovery.held = nil
        recovery.heldEnd?.cancel()
        recovery.heldEnd = nil
        try? FileManager.default.removeItem(at: held.folder)
    }

    // MARK: - Work files

    private var recoveryFolder: URL { currentConfig.appSupport.appendingPathComponent("recovery", isDirectory: true) }

    func makeRecoveryFolder(_ name: String) throws -> URL {
        let folder = recoveryFolder.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// At the start: a recovery that was cut off left files that nobody needs. One that was cut off right after the library
    /// came in gets its last steps.
    func sweepRecoveryFiles() {
        try? FileManager.default.removeItem(at: recoveryFolder)
        if (try? catalog.libraryRow())??.mustClaim == true { forgetOldCatalog() }
    }

    // MARK: - Load

    public func recoverLibrary(foundID: String, copyID: String) async throws {
        guard let held = recovery.held, held.found.id == foundID,
              currentDate().timeIntervalSince(held.foundAt) < HeldLibrary.lifetime,
              held.found.copies.contains(where: { $0.id == copyID })
        else {
            if let held = recovery.held, currentDate().timeIntervalSince(held.foundAt) >= HeldLibrary.lifetime {
                dropHeldLibrary()
            }
            throw EngineError.findAgain
        }
        try await bringBack(held, copyID: copyID)
        dropHeldLibrary()
    }

    /// Makes the library of `copyID` the one of this Mac.
    func bringBack(_ held: HeldLibrary, copyID: String) async throws {
        let wanted = [held.keys.daily.recipient.bech32, held.keys.recoveryRecipient]
        let present = currentConfig.recipients
        guard present.isEmpty || present == wanted else { throw EngineError.keysAlreadySetUp }
        let row = try catalog.libraryRow()
        let hasLibrary = try !present.isEmpty && row?.isLoaded != false && catalog.hasAssets()
        // The active Mac has the library: an older copy must not replace it.
        guard !hasLibrary || !isActiveMac else { throw EngineError.keysAlreadySetUp }
        guard !recovery.isLoading, !isSettingUpKeys else { throw EngineError.recoveryInProgress }
        guard !isImporting else { throw EngineError.importInProgress }
        recovery.isLoading = true
        emitEvent(.recoveryChanged)
        // From here nothing on this Mac changes the catalog, and nothing goes to a cloud, until the library is there.
        recovery.tendTask?.cancel()
        await recovery.tendTask?.value
        // A purge and the deletes in the clouds end after the photo that they work on. In the new catalog their numbers mean other
        // photos, and a new one does not start.
        await withDestinationsLockHeld {}
        await recovery.pastedKeyLock.withLock {}
        await stopSpaceWork()
        // The new catalog knows nothing of a file that has its leaving name.
        await settleLeavingOriginals()
        await stopFillIn()
        await stopSharing()
        await stopUploadWorkers()
        await stopThumbnailWork()
        await faces.pause()
        await groups.pause()
        let result: Result<Void, any Error>
        do {
            try await withStagingHeld { try await load(held, copyID: copyID, isSameLibrary: hasLibrary, present: row) }
            result = .success(())
        } catch {
            result = .failure(error)
        }
        recovery.isLoading = false
        recovery.cachedSummary = nil
        recovery.isMoved = nil
        startUploadWorkers()
        if hasStarted { startSharing() }
        await faces.resume()
        await groups.resume()
        emitEvent(.assetsChanged)
        emitEvent(.recoveryChanged)
        publishSoon()
        reconcileSoon()
        tendLibrarySoon()
        startFillIn()
        try result.get()
        testPlacesSoon()
    }

    private func load(_ held: HeldLibrary, copyID: String, isSameLibrary: Bool, present: LibraryRow?) async throws {
        let keys = held.keys
        let folder = try makeRecoveryFolder("load")
        defer { try? FileManager.default.removeItem(at: folder) }
        let places = backupPlaces()
        let mac = engineHooks.mac
        // A catalog that was copied from another Mac gets an id of its own here.
        let macID = isMovedFromAnotherMac ? nil : present?.macID
        let newMacID = macID ?? UUID().uuidString.lowercased()
        let row = LibraryRow(
            libraryID: present?.libraryID ?? UUID().uuidString.lowercased(), macID: newMacID, macName: mac.name(),
            hardware: mac.digest(macID: newMacID), createdAt: currentDate(), recoveredAt: currentDate(),
            dailyRecipient: keys.daily.recipient.bech32, recoveryRecipient: keys.recoveryRecipient, mustClaim: true,
            seenCopy: held.newest?.name,
            seenCopyTurn: held.newest?.turn.map { LibraryInformation.name(number: $0.number, suffix: $0.suffix) },
            seenInformation: keys.information?.name)
        let loader = LibraryLoader(
            reader: BackupReader(places: places, timings: engineHooks.watchdog, scratch: folder), folder: folder,
            now: currentDate(), step: recoveryStep)
        // Links count too: people can have them. And presets: they can be the first thing that somebody imports on a new Mac.
        let hasWork = try catalog.hasAssets() || !catalog.storedPresets().isEmpty, hasLinks = try !catalog.shares().isEmpty
        let local = hasWork || hasLinks
            ? LibraryLoader.LocalLibrary(catalog: catalog, thumbsRoot: currentConfig.thumbsURL, isSameLibrary: isSameLibrary)
            : nil
        // The passphrase copy that this Mac goes on from: the one that was opened now, or the one that it had.
        let openedCopy = keys.passphraseCopy?.number
            ?? (currentConfig.recipients.isEmpty ? nil : currentConfig.wrappedKeys().first?.number)
        let loaded = try await loader.load(
            copy: held.files[copyID], keys: keys, openedCopy: openedCopy, details: held.details, local: local, mac: row)

        // The keys first: a library without its keys could not bring its photos back. Until the next step they are only
        // files that nothing uses.
        try vault.storeDailyIdentity(keys.daily)
        try storeKeyFiles(keys)
        try await recoveryStep(.keysStored)
        if hasWork { try SafetyCopies.write(catalog, in: currentConfig.appSupport, before: "recovery") }
        try await recoveryStep(.replacing)

        // The one step that counts.
        try catalog.replaceContent(withCatalogAt: loaded.file)
        try await recoveryStep(.replaced)

        try adoptRecipients([keys.daily.recipient.bech32, keys.recoveryRecipient])
        try await recoveryStep(.settingsSaved)
        forgetOldCatalog()
        // A place that was added while the library was made was not looked through.
        for settings in currentConfig.destinations where !loaded.listed.contains(settings.id) {
            try catalog.requestPlaceCheck(destinationID: settings.id, now: currentDate())
        }
        let unheard = Set(currentConfig.destinations.map(\.id)).intersection(held.unanswered + held.withoutFolder + placesLeftOut().keys)
        changeLibraryState { library in
            let checked = keys.isTyped && keys.kind != .passphrase ? currentDate() : library.paperKeyCheckedAt
            library = LibraryState(
                active: keys.information.map(LibraryState.Active.init), passphraseSetAt: library.passphraseSetAt,
                paperKeyCheckedAt: checked, lastTest: library.lastTest, lastTestRecipient: library.lastTestRecipient,
                lastTestSetup: library.lastTestSetup, latestDate: library.latestDate, placeChanges: library.placeChanges,
                lastLook: currentDate(), unheard: unheard.isEmpty ? nil : unheard.sorted().map { .init(place: $0) })
        }
        try await recoveryStep(.finished)
    }

    /// What belongs to the catalog from before: the pictures of its faces (their numbers mean other people now), its
    /// staged files, and when its last copy was made. It can run again.
    private func forgetOldCatalog() {
        try? FileManager.default.removeItem(at: FaceScanner.cropFile(thumbsRoot: currentConfig.thumbsURL, faceID: 0)
            .deletingLastPathComponent())
        stagingStore.sweep()
        forgetLastCatalogCopy()
    }

    /// At the start of the engine: a recovery that was cut off after its library came in has its public keys in the catalog.
    static func finishingRecovery(_ config: EngineConfig, catalog: Catalog) throws -> EngineConfig {
        guard config.recipients.isEmpty, let row = try catalog.libraryRow(), row.recoveredAt != nil,
              let daily = row.dailyRecipient, let recovery = row.recoveryRecipient
        else { return config }
        var config = config
        config.recipients = [daily, recovery]
        try config.save(to: config.configURL)
        return config
    }

    var recoveryStep: @Sendable (RecoveryStep) async throws -> Void {
        engineHooks.recoveryStep ?? { _ in }
    }

    // MARK: - Use this Mac again

    public func takeOverLibrary(withoutNewerWork: Bool) async throws {
        guard !currentConfig.recipients.isEmpty else { throw EngineError.keysMissing }
        guard !isActiveMac else { return }
        // Photos of a catalog that came from another Mac cannot be uploaded from here before this.
        if !isMovedFromAnotherMac, try catalog.hasOpenPhotoUploads() { throw EngineError.uploadsNotFinished }
        let held: HeldLibrary
        if let found = recovery.held, currentDate().timeIntervalSince(found.foundAt) < HeldLibrary.lifetime,
           found.keys.daily.recipient.bech32 == currentConfig.recipients[0] {
            held = found
        } else {
            // A disk that came from another Mac is no proof that its user has a key.
            guard !isMovedFromAnotherMac else { throw EngineError.findAgain }
            guard let daily = try vault.dailyIdentity(), daily.recipient.bech32 == currentConfig.recipients[0] else {
                throw EngineError.keysMissing
            }
            dropHeldLibrary()
            let folder = try makeRecoveryFolder("find")
            do {
                let finder = try libraryFinder(folder: folder)
                let keys = try await finder.ownKeys(daily: daily, recoveryRecipient: currentConfig.recipients[1])
                held = try await finder.find(keys)
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
        }
        defer {
            dropHeldLibrary()
            try? FileManager.default.removeItem(at: held.folder)
        }
        guard let copy = held.found.copies.first(where: \.isSuggested) else { throw EngineError.nothingToRecover }
        if !withoutNewerWork { try requireNewerWork(in: held) }
        try await bringBack(held, copyID: copy.id)
    }

    /// This Mac gave the library up for a newer copy, and the place that had it can be silent again. What was found then is an older
    /// library, unless that copy or a later one is in it. A copied disk has a page that shows what was found and which place is silent.
    private func requireNewerWork(in held: HeldLibrary) throws {
        guard !isMovedFromAnotherMac, let active = libraryState.active, let copy = active.newerCopy, held.files[copy] == nil,
              (held.newest?.name ?? "") < copy
        else { return }
        throw EngineError.newerWorkOutOfReach(
            mac: active.newerCopyMac ?? active.macName, places: active.newerCopyPlaces ?? currentConfig.destinations.map(\.placeName).joined(separator: " and "))
    }

    // MARK: - Status

    public func recoveryStatus() async -> RecoveryStatus {
        if recovery.isLoading { return RecoveryStatus(phase: .loading) }
        let summary = recoverySummary()
        let waiting = ((try? catalog.waitingPhotos()) ?? []).compactMap { asset, reason -> WaitingPhoto? in
            guard let id = asset.id, let reason = WaitingPhoto.Reason(rawValue: reason.rawValue) else { return nil }
            return WaitingPhoto(assetID: id, name: asset.originalName, date: asset.captureDate, reason: reason)
        }
        let unknown = (try? catalog.libraryRow())??.unknownFiles ?? 0
        let messages = [
            summary.open > 0 ? recovery.fillMessage : nil, summary.needsSpace > 0 ? spaceMessage : nil, libraryState.message,
            unheardMessage, unknown > 0 ? Self.unknownFilesMessage(unknown) : nil,
            recovery.hasInvalidInformation ? InformationReading.invalidMessage : nil,
        ].compactMap(\.self)
        return RecoveryStatus(
            phase: summary.open > 0 ? .fillingIn(done: summary.done, total: summary.total) : .idle, waiting: waiting,
            message: messages.count < 2 ? messages.first : messages.map { $0.hasSuffix(".") ? $0 : $0 + "." }.joined(separator: " "))
    }

    /// Counted again only after a change of the catalog.
    func recoverySummary() -> RecoverySummary {
        let count = catalogChanges
        if let cached = recovery.cachedSummary, cached.count == count { return cached.value }
        guard let counts = try? catalog.recoveryCounts() else { return recovery.cachedSummary?.value ?? RecoverySummary() }
        let waiting = Self.waitingMessage(
            missing: counts.waiting[.missing] ?? 0, neverUploaded: counts.waiting[.neverUploaded] ?? 0,
            otherCopy: counts.waiting[.otherCopy] ?? 0, archived: counts.waiting[.archived] ?? 0)
        let summary = RecoverySummary(
            done: counts.done, total: counts.total, open: counts.open, needsSpace: counts.needsSpace,
            waiting: waiting.isEmpty ? nil : waiting)
        recovery.cachedSummary = (count, summary)
        return summary
    }

    /// The library is being put together, or photos of it are still on their way.
    var isRecovering: Bool { recovery.isLoading || recoverySummary().open > 0 }
    var isLoadingLibrary: Bool { recovery.isLoading }

    /// Why photos wait for room, in words.
    var spaceMessage: String {
        FillInSpace.message(freeBytes: (engineHooks.freeBytes ?? FreeSpace.bytes)(currentConfig.libraryRoot) ?? .max)
    }

    /// The same without the photos that only wait for more room on this Mac: an original that leaves can make it.
    var isRecoveringMoreThanSpaceAllows: Bool {
        let summary = recoverySummary()
        return recovery.isLoading || summary.open > summary.needsSpace
    }

    func stopRecovery() async {
        dropHeldLibrary()
        recovery.tendTask?.cancel()
        recovery.removalTask?.cancel()
        recovery.placeTests?.cancel()
        recovery.askTask?.cancel()
        await stopFillIn()
        await recovery.tendTask?.value
        await recovery.removalTask?.value
        await recovery.askTask?.value
    }
}

extension LibraryState.Active {
    init(_ information: LibraryInformation) {
        self.init(
            number: information.number, suffix: information.suffix, macID: information.activeMac.id,
            macName: information.activeMac.name, requiredFormat: information.requiredFormat > 1 ? information.requiredFormat : nil,
            since: information.date)
    }
}
