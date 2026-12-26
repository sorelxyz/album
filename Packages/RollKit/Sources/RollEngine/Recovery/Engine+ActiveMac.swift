import Foundation
import RollCore
import RollCrypto

// MARK: - One active Mac

/// Which Mac may change the library, and the library information in the clouds that says so.
///
/// Every Mac reads it at its start, after a sleep, every hour, before it uploads a catalog copy and before it deletes in a
/// cloud. A cloud that does not answer changes nothing. The Mac that is not active only finishes the uploads of its photos.
///
/// The claim of a new Mac is checked once more right before it is uploaded: `Engine+LateClaim.swift`.
extension Engine {
    /// What an upload worker does with a catalog copy or with library information.
    enum LibraryDataUpload: Sendable, Equatable {
        case go
        /// Nobody can say yet whether it still counts: asked again after so many seconds, or as soon as a cloud answers.
        case wait(TimeInterval)
        /// Another Mac is the active one.
        case drop
    }

    static let movedMessage =
        "This library came from another Mac. Type your passphrase or your paper key to use it on this Mac."

    // MARK: - The library row

    /// The catalog was made on other hardware (Migration Assistant, Time Machine): nothing goes to a cloud, and nothing
    /// changes, until the user says that the library is used here.
    var isMovedFromAnotherMac: Bool {
        if let known = recovery.isMoved { return known }
        guard let row = try? catalog.libraryRow() else { return false }
        var isMoved = false
        // Hardware that cannot be read says nothing.
        if let made = row.hardware, let here = engineHooks.mac.digest(macID: row.macID) { isMoved = made != here }
        recovery.isMoved = isMoved
        return isMoved
    }

    /// The row that says which library this is. A library from before this version gets it with its first photo and its keys.
    /// `isLoaded` changes that mark of a row that is there.
    func ensureLibraryRow(isLoaded: Bool? = nil) {
        do {
            if let row = try catalog.libraryRow() {
                guard let isLoaded, row.isLoaded != isLoaded else { return }
                try catalog.changeLibraryRow { $0.isLoaded = isLoaded }
                return
            }
            let mac = engineHooks.mac
            let macID = UUID().uuidString.lowercased()
            try catalog.saveLibraryRow(LibraryRow(
                libraryID: UUID().uuidString.lowercased(), macID: macID, macName: mac.name(), hardware: mac.digest(macID: macID),
                createdAt: currentDate(), isLoaded: isLoaded ?? true, knownDeletionID: catalog.deletionsKnownBeforeRecovery()))
            recovery.isMoved = nil
        } catch {
            // Without the row nothing is written about the library; the next try is in an hour at most.
        }
    }

    // MARK: - Active or not

    var isActiveMac: Bool {
        guard !isMovedFromAnotherMac, libraryState.active?.needsNewerAlbum != true else { return false }
        guard let active = libraryState.active, let row = try? catalog.libraryRow(), active.macID != row.macID else { return true }
        // This Mac took the library over, and its information is still on its way.
        guard let claim = row.claimName.flatMap({ LibraryInformation.parse(name: $0) })
        else { return row.mustClaim }
        return LibraryInformation.counts(claim, before: (active.number, active.suffix))
    }

    /// Every change of the library asks here first.
    func requireChangesAllowed() throws {
        if recovery.isLoading { throw EngineError.recoveryInProgress }
        guard !isActiveMac else { return }
        if libraryState.active?.needsNewerAlbum == true { throw EngineError.newerAlbumNeeded }
        throw EngineError.notActiveMac(name: activeMacName)
    }

    private var activeMacName: String? {
        isMovedFromAnotherMac ? (try? catalog.libraryRow())??.macName : libraryState.active?.macName
    }

    var activeMacStatus: KeysStatus.ActiveMac {
        isActiveMac ? .init(isThisMac: true, name: engineHooks.mac.name()) : .init(isThisMac: false, name: activeMacName)
    }

    /// Nil for this Mac, and for a catalog that came from another one: nobody took that library over.
    var activeMacSince: Date? { isActiveMac || isMovedFromAnotherMac ? nil : libraryState.active?.since }

    /// Only a Mac that has the library makes copies of its catalog. After a recovery it first says in a cloud that it is the
    /// active Mac: a copy names the library information that it was made under.
    var mayMakeCatalogCopies: Bool {
        let row = (try? catalog.libraryRow()) ?? nil
        guard !recovery.isLoading, row?.isLoaded != false, row?.mustClaim != true else { return false }
        return isActiveMac
    }

    var freshAnswer: Duration { engineHooks.freshAnswer }

    /// How long one place gets for its answer while a catalog copy holds a lane.
    private var quickAnswer: Duration { engineHooks.quickAnswer }

    /// Asked right before a catalog copy is uploaded. The copy keeps its lane while the clouds are asked, so that no large original
    /// goes before it. A cloud that does not answer soon is not waited for: it would hold the only lane of the other one.
    func mayUploadCatalogCopy() async -> LibraryDataUpload {
        for isAsked in [false, true] {
            if recovery.isLoading || (try? catalog.libraryRow())??.mustClaim == true { return .wait(UploadWorker.shortWait) }
            guard mayMakeCatalogCopies else { return .drop }
            if hasFreshAnswer { return .go }
            // A question without an answer is asked again later (`askAgainIfDue`).
            if isAsked || recovery.askTask != nil || recovery.asksAgainAt != nil { break }
            await askQuickly(maxAge: freshAnswer)
        }
        return .wait(UploadWorker.shortWait)
    }

    private var hasFreshAnswer: Bool { recovery.informationReadAt.map { ContinuousClock.now - $0 < freshAnswer } ?? false }

    /// Asks with a short time for each place, and goes on in the background when none of them answered in it.
    func askQuickly(maxAge: Duration) async {
        let oldest = ContinuousClock.now - maxAge
        try? await Watchdog.value(engineHooks.watchdog, progressBased: false, limit: quickAnswer * 3 / 2) { [weak self] _ in
            guard let self else { return }
            await self.readLibraryInformation(maxAge: maxAge, isQuick: true)
        }
        guard recovery.informationReadAt.map({ $0 > oldest }) != true, recovery.askTask == nil, !Task.isCancelled else { return }
        // Places that need longer than that get the usual time, without a lane. The copy leaves when one of them answers.
        recovery.askTask = Task { [weak self] in
            guard let self else { return }
            await self.readLibraryInformation(maxAge: maxAge)
            await self.questionEnded()
        }
    }

    private func questionEnded() { recovery.askTask = nil }

    // MARK: - Reading

    /// How long to wait after `failures` + 1 questions without any answer: a minute, then longer, up to the usual hour.
    static func pauseAfterNoAnswer(_ failures: Int) -> TimeInterval { min(60 * pow(2, Double(min(failures, 10))), 3600) }

    /// A cloud said which Mac is active since Album started and since the last sleep. What nobody asked for (the daily purge,
    /// the space rule) waits for that: this Mac can have been off for weeks. News that cannot be read is no answer. Without keys or
    /// a place there is nobody to ask.
    var knowsWhoIsActive: Bool {
        guard hasPlacesToAsk else { return true }
        return recovery.understoodAtSleep.map { timeAsleep - $0 < .seconds(1) } ?? false
    }

    var hasPlacesToAsk: Bool { !currentConfig.recipients.isEmpty && !currentConfig.destinations.isEmpty }

    /// Reads the library information of every place, unless it was read less than `maxAge` ago, and takes note of the
    /// active Mac. Nil: the keys could not be read, or nothing answered. `isQuick`: each place has only `quickAnswer`, and silence is
    /// no reason to ask later.
    @discardableResult
    func readLibraryInformation(maxAge: Duration = .zero, isQuick: Bool = false) async -> InformationReading? {
        let askedAt = ContinuousClock.now
        let lock = isQuick ? recovery.quickInformationLock : recovery.informationLock
        await lock.lock()
        // Another question ran until now, and nobody answered it: that is the answer to this one too.
        let isSilent = recovery.silentAt.map { $0 >= askedAt } ?? false
        let reading = isSilent ? nil : await readInformationNow(maxAge: maxAge, isQuick: isQuick)
        await lock.unlock()
        return reading
    }

    private func readInformationNow(maxAge: Duration, isQuick: Bool) async -> InformationReading? {
        let timings = isQuick ? engineHooks.watchdog.atMost(quickAnswer) : engineHooks.watchdog
        // A place that was silent in a quick question can answer in a usual one.
        if let at = recovery.informationReadAt, ContinuousClock.now - at < maxAge, isQuick || !recovery.isReadingQuick {
            return recovery.lastReading
        }
        guard !currentConfig.recipients.isEmpty else { return nil }
        let asleep = timeAsleep, askedAt = ContinuousClock.now
        guard let daily = ownDailyIdentity() else {
            let isAnswered = await !placesWithoutNews(timings: timings).isEmpty
            recovery.lastReading = nil
            if isAnswered || !isQuick { noteAnswer(isAnswered, isUnderstood: isAnswered, asleep: asleep, askedAt: askedAt) }
            return nil
        }
        let places = placesToAsk()
        guard !places.isEmpty, let scratch = try? makeRecoveryFolder("information") else {
            if !isQuick { noteAnswer(false, asleep: asleep) }
            return nil
        }
        defer { try? FileManager.default.removeItem(at: scratch) }
        let reader = BackupReader(places: places, timings: timings, scratch: scratch)
        var (reading, known) = await reader.information(daily: daily, known: recovery.information)
        // A quick question can have read more meanwhile.
        recovery.information.merge(known) { old, _ in old }
        noteRefusals(reading.refused)
        reading.failed = Set(currentConfig.destinations.map(\.id)).subtracting(reading.answered).sorted()
        guard !reading.answered.isEmpty else {
            if !isQuick { noteAnswer(false, asleep: asleep) }
            return nil
        }
        (recovery.lastReading, recovery.isReadingQuick) = (reading, isQuick && !reading.failed.isEmpty)
        recovery.hasInvalidInformation = !reading.invalid.isEmpty
        note(reading)
        noteAnswer(true, isUnderstood: !reading.understood.isEmpty, asleep: asleep, askedAt: askedAt)
        return reading
    }

    /// Without the daily key nobody can read the information, but its names say whether there is any news. Returns the places
    /// that answered; none of them when there is news.
    func placesWithoutNews(timings: WatchdogTimings? = nil) async -> Set<String> {
        let places = placesToAsk()
        let reader = BackupReader(places: places, timings: timings ?? engineHooks.watchdog, scratch: currentConfig.appSupport)
        let listed = await reader.listEverywhere(prefix: LibraryInformation.prefix)
        noteRefusals(listed.refused)
        let last = libraryState.active.map { (number: $0.number, suffix: $0.suffix) }
        let hasNews = listed.stored.keys.contains {
            LibraryInformation.counts(LibraryInformation.parse(remoteKey: $0), beforeOptional: last)
        }
        return hasNews ? [] : Set(places.map(\.id)).subtracting(listed.failed)
    }

    func noteRefusals(_ places: Set<String>) {
        for id in places { recovery.refusedAt[id] = currentDate() }
    }

    /// The network is back, or the user asks: no question waits for its time any more.
    func askAgainNow() {
        (recovery.asksAgainAt, recovery.questionsWithoutAnswer, recovery.claimAsksAt, recovery.claimChecks) = (nil, 0, nil, 0)
        if (try? catalog.releaseWaitingUploads(isAsked: true)) == true { wakeUploadWorkers() }
        tendLibrarySoon()
    }

    /// `isUnderstood`: a place said all that it knows about the active Mac.
    private func noteAnswer(
        _ isAnswered: Bool, isUnderstood: Bool = false, asleep: Duration, askedAt: ContinuousClock.Instant = .now
    ) {
        guard isAnswered else {
            recovery.silentAt = .now
            // A question for another reason meanwhile does not move the next one.
            guard recovery.asksAgainAt.map({ $0 <= currentDate() }) ?? true else { return }
            recovery.asksAgainAt = currentDate().addingTimeInterval(Self.pauseAfterNoAnswer(recovery.questionsWithoutAnswer))
            recovery.questionsWithoutAnswer += 1
            return
        }
        recovery.informationReadAt = .now
        // News that nobody can read ends what an earlier answer said, also for the links: another Mac can be the active one now.
        (recovery.understoodAtSleep, recovery.understoodAt) = isUnderstood ? (asleep, askedAt) : (nil, nil)
        if isUnderstood { recovery.linksWaitUntil = nil }
        (recovery.asksAgainAt, recovery.questionsWithoutAnswer) = (nil, 0)
        // Uploads that waited for this answer, and the space rule.
        if (try? catalog.releaseWaitingUploads()) == true { wakeUploadWorkers() }
        if space.block == .activeMacNotKnown { spaceWorkWanted() }
        tellLinks()
    }

    /// The daily key of this library, read without a dialog. Nil when the keychain does not give it now.
    func ownDailyIdentity() -> AgeIdentity? {
        guard let recipient = currentConfig.recipients.first, let daily = try? readDailyKey(mayAsk: false),
              daily.recipient.bech32 == recipient
        else { return nil }
        return daily
    }

    private func note(_ reading: InformationReading) {
        guard var row = try? catalog.libraryRow() else { return }
        if let claim = row.claimName, reading.invalid.contains(LibraryInformation.remoteKey(name: claim)) {
            // What arrived is damaged in every place that has it: this Mac says it again, with the next number.
            row.claimName = nil
            try? catalog.changeLibraryRow { $0.claimName = nil }
            removeClaimFiles(claim, reason: "Retired: this information was damaged on its way.")
        }
        guard let current = reading.current else { return }
        // Never back to an older one: the place with the newest may not have answered this time.
        if libraryState.active.map({ LibraryInformation.counts((current.number, current.suffix), before: ($0.number, $0.suffix)) })
            ?? true {
            changeLibraryState { state in
                var active = LibraryState.Active(current)
                if let before = state.active, active.macID != row.macID {
                    // The newer work is still not here, whichever Mac has the library now.
                    (active.newerCopy, active.newerCopyPlaces) = (before.newerCopy, before.newerCopyPlaces)
                    if before.macID == active.macID {
                        (active.hasNewerWork, active.newerCopyMac) = (before.hasNewerWork, before.newerCopyMac)
                    } else if before.newerCopy != nil {
                        active.newerCopyMac = before.newerCopyMac ?? before.macName
                    }
                }
                state.active = active
            }
        }
        let isOurs = current.activeMac.id == row.macID
        let claim = row.claimName
        // Seen in a cloud, or beaten by another Mac: nothing is left to say.
        let isSeen = claim.map { name in reading.valid.contains { $0.name == name } } ?? false
        let isBeaten = claim.map { name in
            LibraryInformation.parse(name: name).map {
                LibraryInformation.counts((current.number, current.suffix), before: $0)
            } ?? true
        } ?? false
        if isBeaten, !isSeen, !isOurs {
            giveUpClaim(for: LibraryState.Active(current))
            return
        }
        let isDecided = isSeen || isBeaten
        // Never back to an older one here too.
        let isNewer = isOurs && LibraryInformation.counts(
            (current.number, current.suffix),
            beforeOptional: row.informationName.flatMap { LibraryInformation.parse(name: $0) })
        if isDecided || isNewer || (!isOurs && !row.mustClaim && row.libraryID != current.libraryID) {
            try? catalog.changeLibraryRow {
                if isDecided { ($0.claimName, $0.mustClaim) = (nil, false) }
                if isNewer { $0.informationName = current.name }
                // Two Macs wrote the first information: the library has one ID.
                $0.libraryID = current.libraryID
            }
        }
    }

    // MARK: - Writing

    /// Reads and writes what the clouds must know about the library, in the background. One run at a time.
    func tendLibrarySoon() {
        guard hasStarted, !recovery.isLoading else { return }
        guard recovery.tendTask == nil else { recovery.tendsAgain = true; return }
        recovery.tendTask = Task { [weak self] in
            await self?.tendLibrary()
            await self?.tendEnded()
        }
    }

    private func tendEnded() {
        recovery.tendTask = nil
        guard recovery.tendsAgain else { return }
        recovery.tendsAgain = false
        tendLibrarySoon()
    }

    func tendLibrary() async {
        guard !currentConfig.recipients.isEmpty, !recovery.isLoading, !isMovedFromAnotherMac,
              (try? catalog.hasAssets()) == true
        else { return }
        ensureLibraryRow()
        guard let reading = await readLibraryInformation(), !Task.isCancelled, isActiveMac else { return }
        do {
            await lookInUnheardPlaces(reading)
            try await writeLibraryInformation(reading)
            try await syncKeyObjects()
        } catch {
            // Tried again in an hour, and after the next import.
        }
        guard !Task.isCancelled else { return }
        await tendPassphraseCopies()
        await lookForNewPhotosIfDue()
        // The first copy of a recovered catalog names this Mac, so it counts from the next recovery on.
        if let row = try? catalog.libraryRow(), row.recoveredAt != nil, !row.mustClaim, lastCatalogCopy == nil, !Task.isCancelled {
            try? await runCatalogBackup()
        }
    }

    private var informationFolder: URL { currentConfig.appSupport.appendingPathComponent("library", isDirectory: true) }

    func informationFile(_ name: String) -> URL {
        informationFolder.appendingPathComponent("\(name).json.age", isDirectory: false)
    }

    private func writeLibraryInformation(_ reading: InformationReading) async throws {
        guard let row = try catalog.libraryRow(), row.isLoaded, let daily = ownDailyIdentity(),
              currentConfig.recipients.count == 2
        else { return }
        let ids = currentConfig.destinations.map(\.id)
        if let claim = row.claimName {
            // Written before: it only has to be on its way to every place.
            let file = informationFile(claim)
            if FileManager.default.fileExists(atPath: file.path) {
                return try enqueueInformation(file, name: claim, destinationIDs: ids)
            }
        } else if !row.mustClaim {
            if let current = reading.current {
                guard current.activeMac.id == row.macID else { return }
                return try await completeInformation(current, reading: reading)
            }
            // The first one: only when every place answered and has none. `active` was seen before, so it exists somewhere.
            guard libraryState.active == nil, reading.failed.isEmpty, reading.answered == Set(ids) else { return }
        }
        // Also after one of this Mac that was damaged on its way.
        let own = try catalog.allJobs().filter { $0.role == .library }
            .compactMap { LibraryInformation.parse(remoteKey: $0.remoteKey)?.number }
        let highest = max(reading.valid.map(\.number).max() ?? 0, libraryState.active?.number ?? 0, own.max() ?? 0)
        let information = LibraryInformation(
            number: highest + 1, suffix: RemoteID.randomSuffix(4), libraryID: row.libraryID,
            dailyRecipient: currentConfig.recipients[0], recoveryRecipient: currentConfig.recipients[1],
            activeMac: .init(id: row.macID, name: engineHooks.mac.name()), date: currentDate(), appVersion: RollBuild.current)
        let file = informationFile(information.name)
        try FileManager.default.createDirectory(at: informationFolder, withIntermediateDirectories: true)
        try StagingStore.writeAtomically(information.sealed(daily: daily), to: file)
        try catalog.changeLibraryRow { $0.claimName = information.name }
        try enqueueInformation(file, name: information.name, destinationIDs: ids)
    }

    private func enqueueInformation(_ file: URL, name: String, destinationIDs ids: [String]) throws {
        let key = LibraryInformation.remoteKey(name: name)
        let lacking = try ids.filter { id in
            try !catalog.jobs(destinationID: id, role: .library).contains { $0.remoteKey == key }
        }
        guard !lacking.isEmpty else { return }
        try stagingStore.enqueueObject(file: file, role: .library, key: key, destinationIDs: lacking, now: currentDate())
        wakeUploadWorkers()
    }

    /// A place that was added later gets the information that counts too: the same bytes.
    private func completeInformation(_ current: LibraryInformation, reading: InformationReading) async throws {
        let lacking = try currentConfig.destinations.map(\.id).filter { id in
            try !catalog.jobs(destinationID: id, role: .library).contains { $0.remoteKey == current.remoteKey }
        }
        guard !lacking.isEmpty else { return }
        let file = informationFile(current.name)
        if !FileManager.default.fileExists(atPath: file.path) {
            guard let data = try await storedInformation(current) else { return }
            try FileManager.default.createDirectory(at: informationFolder, withIntermediateDirectories: true)
            try StagingStore.writeAtomically(data, to: file)
        }
        try enqueueInformation(file, name: current.name, destinationIDs: lacking)
    }

    /// The bytes of library information from a place where they are not damaged. Nil when none gives them now.
    private func storedInformation(_ information: LibraryInformation) async throws -> Data? {
        guard let daily = ownDailyIdentity() else { return nil }
        let key = information.remoteKey
        let scratch = try makeRecoveryFolder("object")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let reader = BackupReader(places: placesToAsk(), timings: engineHooks.watchdog, scratch: scratch)
        let listed = await reader.listEverywhere(prefix: key)
        for place in reader.places where listed.stored[key]?[place.id].map({ $0 <= BackupReader.largestInformation }) == true {
            guard let data = try? await reader.data(key, from: place),
                  (try? LibraryInformation.open(data, remoteKey: key, daily: daily)) == information
            else { continue }
            return data
        }
        return nil
    }

    // MARK: - Chores

    /// Twice a second: cheap unless the catalog changed.
    func recoveryTick() {
        guard !recovery.isLoading else { return }
        askAgainIfDue()
        startFillIn()
        let count = catalogChanges
        let now = Date()
        if count != recovery.tickedAt.count || recovery.hasOpenClaim, now.timeIntervalSince(recovery.tickedAt.at) >= 1 {
            recovery.tickedAt = (count, now)
            lookForClaim(now: now)
            if recoverySummary() != recovery.shownSummary {
                recovery.shownSummary = recoverySummary()
                emitEvent(.recoveryChanged)
            }
            startRemovalIfReady()
        }
        // A place that did not answer when it was connected.
        if now.timeIntervalSince(recovery.checkedPlacesAt) >= 60, (try? catalog.placeChecks().isEmpty) == false {
            recovery.checkedPlacesAt = now
            reconcileSoon()
        }
    }

    /// Asks the clouds again who is active: after a sleep, some time after a question that nobody answered, and then also as soon
    /// as the network is back. It does not keep the Mac awake.
    private func askAgainIfDue() {
        let (asleep, hasNetwork) = (timeAsleep, uploadPolicy.hasNetwork)
        let wasAsleep = asleep - (recovery.asleepAtTick ?? asleep) > .seconds(1)
        let isBack = hasNetwork && !recovery.hadNetwork && (recovery.questionsWithoutAnswer > 0 || recovery.claimAsksAt != nil)
        (recovery.asleepAtTick, recovery.hadNetwork) = (asleep, hasNetwork)
        if wasAsleep || isBack { return askAgainNow() }
        guard recovery.asksAgainAt.map({ currentDate() >= $0 }) == true else { return }
        recovery.asksAgainAt = nil
        tendLibrarySoon()
    }

    /// The information of this Mac arrived in a cloud: look whether it counts. The same for a copy with a new passphrase.
    private func lookForClaim(now: Date) {
        let claim = (try? catalog.libraryRow())??.claimName
        let hasOldCopies = hasRemovableKeyCopies
        let withPassphrase = placesWithNewPassphrase
        recovery.hasOpenClaim = claim != nil || hasOldCopies || libraryState.newPassphraseAt != nil
        if withPassphrase != recovery.passphraseSeenIn {
            recovery.passphraseSeenIn = withPassphrase
            return tendLibrarySoon()
        }
        guard now.timeIntervalSince(recovery.claimLookedAt) >= 30,
              hasOldCopies || claim.map({ name in
                  (try? catalog.hasVerifiedJob(remoteKey: LibraryInformation.remoteKey(name: name))) == true
              }) == true
        else { return }
        recovery.claimLookedAt = now
        tendLibrarySoon()
    }
}
