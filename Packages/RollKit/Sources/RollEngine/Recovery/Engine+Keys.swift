import Foundation
import RollCore
import RollCrypto
import RollSync

// MARK: - Keys in Settings

/// The copies of the daily key: on this Mac (`EngineConfig.wrappedKeys`, `paperCopyURL`) and in the clouds (`KeyObjects`).
/// A copy is never overwritten: a new passphrase makes a new copy with the next number.
extension Engine {
    public func keysStatus() async -> KeysStatus {
        let library = libraryState
        return KeysStatus(
            passphraseSetAt: library.passphraseSetAt ?? firstPassphraseDate(), paperKeyCheckedAt: library.paperKeyCheckedAt,
            lastTest: library.lastTest, testReason: recoveryTestReason, activeMac: activeMacStatus, activeSince: activeMacSince,
            movedFromAnotherMac: isMovedFromAnotherMac, passphraseInBackup: isPassphraseInBackup,
            newPassphraseSince: library.newPassphraseAt,
            otherMacHasNewerWork: isActiveMac || isMovedFromAnotherMac ? nil : library.active?.hasNewerWork,
            oldPassphraseInBackup: isOldPassphraseInBackup, paperKeyInBackup: isPaperKeyInBackup,
            placesWithoutPassphrase: placesWithoutPassphrase, keysOpenEveryPlace: keysOpenEveryPlace)
    }

    /// After a recovery with the paper key this Mac has no passphrase copy, so a place that was connected later gets none. A place that
    /// is not looked through yet can have one.
    private var placesWithoutPassphrase: [String]? {
        guard isActiveMac, !currentConfig.recipients.isEmpty, currentConfig.wrappedKeys().isEmpty else { return nil }
        let unlisted = unlistedPlaces, name = currentConfig.destinations.placeName
        let places = currentConfig.destinations.map(\.id).filter { id in
            !unlisted.contains(id)
                && !passphraseJobs(at: id).contains { $0.job.status == .verified || $0.job.lastError == Catalog.unopenedCopy }
        }
        return places.isEmpty ? nil : places.map(name)
    }

    /// For each key: this Mac sent its copy to every place, or the last test with it was good. False after a test that found a place
    /// which a key does not open.
    private var keysOpenEveryPlace: Bool? {
        guard let recipient = currentConfig.recipients.first, !currentConfig.destinations.isEmpty else { return nil }
        let test = libraryState.lastTestRecipient == recipient ? libraryState.lastTest : nil
        if test?.gaps?.contains(where: { !Set($0.parts).isDisjoint(with: [.passphraseCopy, .paperKeyCopy]) }) == true { return false }
        let tested = recoveryTestIsCurrent ? test?.keyKind : nil
        func isInEveryPlace(_ isCopy: (String) -> Bool) -> Bool {
            isActiveMac && currentConfig.destinations.allSatisfy { place in
                ((try? catalog.keyJobs(destinationID: place.id)) ?? []).contains { $0.status == .verified && isCopy($0.remoteKey) }
            }
        }
        let newest = currentConfig.wrappedKeys().first.map { KeyObjects.passphraseCopy(recipient: recipient, number: $0.number) }
        return (tested == .passphrase || tested == .both || libraryState.newPassphraseAt == nil && isInEveryPlace { $0 == newest })
            && (tested == .paperKey || tested == .both || isInEveryPlace { KeyObjects.paperNumber(of: $0, recipient: recipient) != nil })
    }

    /// Remembers the passphrase copies in a place that this Mac cannot open, as a recovery does (`noteKeyCopies`): only a Mac without
    /// a copy of its own has to know them. `names` is everything under `keys/` there.
    func noteUnopenedCopies(_ names: [String], at place: String) {
        guard let recipient = currentConfig.recipients.first, currentConfig.wrappedKeys().isEmpty else { return }
        try? catalog.noteUnopenedCopies(
            names.filter { KeyObjects.number(of: $0, recipient: recipient) != nil }, at: place, now: currentDate())
    }

    /// False until a recovery can use the copy of the new passphrase (`confirmNewPassphrase`).
    private var isPassphraseInBackup: Bool? {
        guard libraryState.newPassphraseAt == nil else { return false }
        guard let recipient = currentConfig.recipients.first, let number = currentConfig.wrappedKeys().first?.number else { return nil }
        return try? catalog.hasVerifiedJob(remoteKey: KeyObjects.passphraseCopy(recipient: recipient, number: number))
    }

    /// A library from before this version: its passphrase file was written when the keys were made. After a recovery that
    /// date says nothing. While a new passphrase waits, the date is the one of the passphrase that opens the backup: not of another new
    /// one that the user changed again before its copy arrived.
    private func firstPassphraseDate() -> Date? {
        guard !currentConfig.recipients.isEmpty, (try? catalog.libraryRow())??.recoveredAt == nil else { return nil }
        let files = currentConfig.wrappedKeys()
        let copy = libraryState.newPassphraseAt == nil ? files.first : files.last { file in
            currentConfig.destinations.contains { place in
                passphraseJobs(at: place.id).contains { $0.number == file.number && $0.job.status == .verified }
            }
        }
        return (try? copy?.file.resourceValues(forKeys: [.creationDateKey]))?.creationDate
    }

    /// While a new passphrase waits: a backup place has the copy for an earlier one. Nil when it only has copies that this Mac did not
    /// open.
    private var isOldPassphraseInBackup: Bool? {
        guard libraryState.newPassphraseAt != nil, let newest = currentConfig.wrappedKeys().first?.number else { return nil }
        let old = currentConfig.destinations.flatMap { passphraseJobs(at: $0.id) }.filter { $0.number < newest }
        if old.contains(where: { $0.job.status == .verified }) { return true }
        return old.contains { $0.job.lastError == Catalog.unopenedCopy } ? nil : false
    }

    /// Encrypts the daily key to a new passphrase. The photos stay as they are. The old copy goes from cloud copy 1 when
    /// the new one is there; in cloud copy 2 the user removes it with a key that may delete (`removeFromOVH`).
    public func changePassphrase(_ new: String) async throws {
        try requireChangesAllowed()
        let normalized = new.precomposedStringWithCanonicalMapping
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw EngineError.emptyPassphrase }
        guard let recipient = currentConfig.recipients.first, let daily = try vault.dailyIdentity(),
              daily.recipient.bech32 == recipient
        else { throw EngineError.keysMissing }
        let workFactor = engineHooks.keyWorkFactor
        let wrapped = try await Task.detached {
            let file = KeyObjects.identityFile(daily, openedWith: "passphrase")
            let wrapped = try Age.encrypt(file, passphrase: normalized, workFactor: workFactor)
            // The old copy goes later, so this one is opened once before it counts.
            guard try Age.decrypt(wrapped, passphrase: normalized) == file else { throw EngineError.passphraseDoesNotMatch }
            return wrapped
        }.value
        try requireChangesAllowed()
        guard currentConfig.recipients.first == recipient else { throw EngineError.keysMissing }
        // No await from here to the file: two changes at the same time get two numbers.
        // The numbers of copies that this Mac only found in the backup are taken too.
        let used = try catalog.allJobs().filter { $0.role == .key }
            .compactMap { KeyObjects.number(of: $0.remoteKey, recipient: recipient) }
        let number = KeyObjects.nextNumber(after: used, own: currentConfig.wrappedKeys().first?.number ?? 1)
        // The new passphrase counts from here on, also after a crash: `reconcile` uploads the copy with the highest number.
        try StagingStore.writeAtomically(wrapped, to: currentConfig.wrappedKeyURL(number: number))
        // Nobody can recover with it before its copy is in a place (`confirmNewPassphrase`).
        changeLibraryState { $0.newPassphraseAt = currentDate() }
        // The old copies go as soon as this one is in a cloud.
        (recovery.keptKeyCopies, recovery.claimLookedAt, recovery.passphraseSeenIn) = ([], .distantPast, [])
        reconcileSoon()
        tendLibrarySoon()
        publishSoon()
    }

    // MARK: - Files on this Mac

    /// Only before keys count, or when they are replaced by the ones of a recovered library: every key file on this Mac
    /// then belongs to keys that were never used.
    func removeKeyFiles() {
        for (_, file) in currentConfig.wrappedKeys() { try? FileManager.default.removeItem(at: file) }
        try? FileManager.default.removeItem(at: currentConfig.paperCopyURL)
    }

    /// The key files of a recovered library. A copy that did not open here never becomes a file of this Mac: nobody knows what
    /// is in it. The one that opened replaces every other one, also one of this Mac with the same number.
    func storeKeyFiles(_ keys: UnlockedKeys) throws {
        if currentConfig.recipients.isEmpty { removeKeyFiles() }
        if let copy = keys.passphraseCopy {
            try StagingStore.writeAtomically(copy.data, to: currentConfig.wrappedKeyURL(number: copy.number), replacing: true)
            for (number, file) in currentConfig.wrappedKeys() where number != copy.number {
                try FileManager.default.removeItem(at: file)
            }
        }
        if let copy = keys.paperCopy { try StagingStore.writeAtomically(copy, to: currentConfig.paperCopyURL, replacing: true) }
    }

    // MARK: - Old passphrases

    /// The passphrase copies that the catalog knows at a place, with their numbers.
    private func passphraseJobs(at destinationID: String) -> [(job: UploadJob, number: Int)] {
        guard let recipient = currentConfig.recipients.first else { return [] }
        return ((try? catalog.keyJobs(destinationID: destinationID)) ?? []).compactMap { job in
            KeyObjects.number(of: job.remoteKey, recipient: recipient).map { (job, $0) }
        }
    }

    /// Finds the copies with an older passphrase, and deletes them in cloud copy 1 where the newest copy is.
    func tendPassphraseCopies() async {
        await renumberTakenCopy()
        await confirmNewPassphrase()
        recordOldPassphraseCopies()
        let hot = currentConfig.destinations.filter { !$0.needsDeleteKey }
        let rows = ((try? catalog.pendingKeyRemovals(destinationIDs: hot.map(\.id))) ?? []).filter(isReplacedKeyCopy)
        recovery.keptKeyCopies = []
        guard !rows.isEmpty, await placesWithoutWord(maxAge: freshAnswer).isEmpty, isActiveMac else { return keep(rows) }
        for var row in rows {
            guard await mayRemoveKeyCopy(row), let remote = destination(id: row.destinationID) else { keep([row]); continue }
            let key = row.remoteKey
            do {
                try await Watchdog.value(engineHooks.watchdog, progressBased: false) { _ in try await remote.delete(key: key) }
                (row.status, row.lastError) = (.done, nil)
            } catch {
                row.lastError = UploadWorker.describe(error)
                keep([row])
            }
            row.updatedAt = currentDate()
            try? catalog.update(row)
        }
    }

    /// The new passphrase counts as set when a recovery takes its copy in every place that answers: the name is one of this daily key,
    /// and the bytes are the ones that the passphrase opened on this Mac. An old copy stays until then.
    private func confirmNewPassphrase() async {
        guard let since = libraryState.newPassphraseAt, let recipient = currentConfig.recipients.first else { return }
        recovery.passphraseSeenIn = placesWithNewPassphrase
        guard !currentConfig.destinations.isEmpty, let newest = currentConfig.wrappedKeys().first,
              let file = try? Data(contentsOf: newest.file), let scratch = try? makeRecoveryFolder("passphrase")
        else { return }
        defer { try? FileManager.default.removeItem(at: scratch) }
        let key = KeyObjects.passphraseCopy(recipient: recipient, number: newest.number)
        guard KeyObjects.number(of: key, recipient: recipient) == newest.number else { return }
        let reader = BackupReader(places: placesToAsk(), timings: engineHooks.watchdog, scratch: scratch)
        let listed = await reader.listEverywhere(prefix: KeyGuard.prefix)
        noteRefusals(listed.refused)
        var isRead = false
        for place in reader.places where !listed.failed.contains(place.id) {
            // It is still on its way there.
            guard listed.stored[key]?[place.id] != nil else { return }
            guard let stored = try? await reader.data(key, from: place) else { continue }
            guard stored == file else { return }
            isRead = true
        }
        guard isRead, libraryState.newPassphraseAt == since, currentConfig.wrappedKeys().first?.number == newest.number else { return }
        changeLibraryState { ($0.passphraseSetAt, $0.newPassphraseAt) = (since, nil) }
        publishSoon()
    }

    /// The places where the copy for a passphrase that is not confirmed yet was uploaded. Empty when there is no such passphrase.
    var placesWithNewPassphrase: Set<String> {
        guard libraryState.newPassphraseAt != nil else { return [] }
        return Set(currentConfig.destinations.map(\.id).filter { newestCopy(at: $0) != nil })
    }

    private func keep(_ rows: [KeyRemoval]) { recovery.keptKeyCopies.formUnion(rows.compactMap(\.id)) }

    /// Records the copies that a newer passphrase replaced: the ones that this Mac uploaded, and the ones that it found in the
    /// backup. Not while the backup has a newer copy that this Mac did not open: then the user can know only an older one.
    private func recordOldPassphraseCopies() {
        guard libraryState.newPassphraseAt == nil, let newest = currentConfig.wrappedKeys().first?.number else { return }
        let places = currentConfig.destinations.map { (settings: $0, copies: passphraseJobs(at: $0.id)) }
        guard places.allSatisfy({ $0.copies.allSatisfy { $0.number <= newest } }) else { return }
        for (settings, copies) in places {
            for (job, number) in copies where number < newest {
                if job.status == .verified || job.lastError == Catalog.unopenedCopy {
                    addRemoval(of: job.remoteKey, at: settings, uploadedAt: job.status == .verified ? job.updatedAt : nil)
                } else if job.status != .retired, !Self.mayHaveReached(job, tier: Tier(settings)), let id = job.id {
                    // It never left this Mac. One that may have arrived is uploaded to its end first.
                    try? catalog.retireJob(id: id, reason: "Retired: a newer passphrase replaced this copy.", now: currentDate())
                }
            }
        }
    }

    private func addRemoval(of key: String, at settings: DestinationSettings, uploadedAt: Date?) {
        let now = currentDate()
        // A date that is too early only means one refusal by the lock, which then gives the right one.
        let eligible = settings.needsDeleteKey ? uploadedAt.map(Self.coldEligibleAt) ?? now : now
        try? catalog.addKeyRemoval(KeyRemoval(
            id: nil, destinationID: settings.id, remoteKey: key, eligibleAt: eligible, updatedAt: now))
    }

    /// The upload of the newest copy at this place, when it is verified there.
    private func newestCopy(at destinationID: String) -> (job: UploadJob, number: Int, file: URL)? {
        guard let newest = currentConfig.wrappedKeys().first,
              let job = passphraseJobs(at: destinationID).first(where: { $0.number == newest.number })?.job, job.status == .verified
        else { return nil }
        return (job, newest.number, newest.file)
    }

    /// True when the row is a copy of this library's daily key with an older passphrase, and the newest one was verified at the
    /// same place. Not while nobody knows whether the newest one opens the backup.
    private func isReplacedKeyCopy(_ row: KeyRemoval) -> Bool {
        guard libraryState.newPassphraseAt == nil, let recipient = currentConfig.recipients.first, let number = KeyObjects.number(of: row.remoteKey, recipient: recipient)
        else { return false }
        return newestCopy(at: row.destinationID).map { number < $0.number } ?? false
    }

    /// Asked right before a copy with an older passphrase is deleted. The user may know only that passphrase, so the place must
    /// have the newest copy now, as this Mac made or opened it, and no newer one that this Mac does not know.
    func mayRemoveKeyCopy(_ row: KeyRemoval) async -> Bool {
        guard isReplacedKeyCopy(row), let recipient = currentConfig.recipients.first, let newest = newestCopy(at: row.destinationID),
              let remote = destination(id: row.destinationID),
              (try? StagingStore.sha256(of: newest.file))?.0 == newest.job.sha256Hex
        else { return false }
        let request = Self.request(newest.job, file: newest.file)
        let isThere = try? await Watchdog.value(engineHooks.watchdog, progressBased: false) { _ in
            let numbers = try await remote.list(prefix: KeyGuard.prefix)
                .compactMap { KeyObjects.number(of: $0.key, recipient: recipient) }
            guard numbers.max() == newest.number else { return false }
            return try await remote.verify(request)
        }
        // The passphrase can have changed meanwhile.
        return isThere == true && newestCopy(at: row.destinationID)?.number == newest.number
    }

    static func request(_ job: UploadJob, file: URL) -> UploadRequest {
        UploadRequest(
            localFile: file, key: job.remoteKey, byteCount: job.byteCount, sha256Hex: job.sha256Hex, crc64: job.crc64Unsigned)
    }

    /// The new copy arrived in cloud copy 1: the old ones can go there.
    var hasRemovableKeyCopies: Bool {
        let hot = currentConfig.destinations.filter { !$0.needsDeleteKey }.map(\.id)
        return ((try? catalog.pendingKeyRemovals(destinationIDs: hot)) ?? []).contains { row in
            !(row.id.map(recovery.keptKeyCopies.contains) ?? false) && isReplacedKeyCopy(row)
        }
    }

    /// Two Macs without a network can both have made the copy with the next number. A place that has the one of the other Mac does
    /// not take this one, so this Mac's copy gets a number that is free. The other one stays: somebody may know its passphrase.
    private func renumberTakenCopy() async {
        guard let recipient = currentConfig.recipients.first, let newest = currentConfig.wrappedKeys().first else { return }
        for settings in currentConfig.destinations {
            guard let job = passphraseJobs(at: settings.id).first(where: { $0.number == newest.number })?.job, job.status == .failed,
                  let remote = destination(id: settings.id)
            else { continue }
            let request = Self.request(job, file: newest.file)
            let listed = try? await Watchdog.value(engineHooks.watchdog, progressBased: false) { _ -> [String]? in
                let keys = try await remote.list(prefix: KeyGuard.prefix).map(\.key)
                guard keys.contains(request.key) else { return nil }
                return try await remote.verify(request) ? nil : keys
            }
            guard let keys = listed ?? nil, let id = job.id, currentConfig.wrappedKeys().first?.number == newest.number else { continue }
            let used = keys.compactMap { KeyObjects.number(of: $0, recipient: recipient) }
                + currentConfig.destinations.flatMap { passphraseJobs(at: $0.id).map(\.number) }
            do {
                // The file first: with the highest number it counts, and `reconcile` uploads it everywhere.
                try StagingStore.writeAtomically(
                    Data(contentsOf: newest.file), to: currentConfig.wrappedKeyURL(number: KeyObjects.nextNumber(after: used, own: newest.number)))
                try catalog.retireJob(id: id, reason: Catalog.takenName, now: currentDate())
            } catch {
                return
            }
            return reconcileSoon()
        }
    }

    // MARK: - Back up now

    /// How long "Back up now" waits for the copy to arrive in a cloud.
    static let backUpNowLimit: TimeInterval = 120

    /// Makes a copy of the catalog and returns when it is verified in one cloud.
    public func backUpLibraryDataNow() async throws {
        try requireChangesAllowed()
        guard !currentConfig.recipients.isEmpty else { throw EngineError.keysMissing }
        guard try catalog.hasAssets(), try catalog.libraryRow()?.isLoaded != false else {
            throw EngineError.libraryDataNotUploaded("this Mac has no photos of the library yet.")
        }
        guard !currentConfig.destinations.isEmpty else {
            throw EngineError.libraryDataNotUploaded("no backup place is set up.")
        }
        if currentConfig.uploadsPaused { throw EngineError.libraryDataNotUploaded(Self.describe(.userPaused)) }
        askAgainNow()
        let end = ContinuousClock.now + .seconds(Self.backUpNowLimit)
        // Right after a recovery, the cloud must first know that this is the active Mac.
        while try catalog.libraryRow()?.mustClaim == true, ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(200))
            try requireChangesAllowed()
        }
        let before = try catalog.newestCatalogCopy()
        try await runCatalogBackup()
        guard let key = try catalog.newestCatalogCopy(), key != before else {
            throw EngineError.libraryDataNotUploaded("the copy could not be made.")
        }
        while ContinuousClock.now < end {
            if try catalog.hasVerifiedJob(remoteKey: key) { return publishSoon() }
            try await Task.sleep(for: .milliseconds(200))
            // Another Mac took the library over: the copy of this one is not uploaded.
            try requireChangesAllowed()
        }
        let error = try catalog.allJobs().last { $0.remoteKey == key }?.lastError.map(Catalog.withoutMarker)
        let reason = await backupProgress().pause.map(Self.describe) ?? error
            ?? "the upload takes longer than usual. It goes on in the background."
        throw EngineError.libraryDataNotUploaded(reason)
    }
}
