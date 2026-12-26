import Foundation
import RollCore
import RollCrypto
import RollSync

// MARK: - A claim that comes too late

/// After a recovery this Mac says in the clouds that it is the active one (`LibraryRow.claimName`). The clouds can be away for
/// days before that, and the Mac from before can go on with the library meanwhile. The claim would then make an older state the
/// one that counts, so it is compared with the clouds once more right before it is uploaded.
///
/// A claim that is too late is dropped. This Mac is not active then, and "Use this Mac again" brings the newest library first.
extension Engine {
    /// Asked right before library information is uploaded to `place`, for each place. The newest catalog copy (by the number of the
    /// library information, then by its name) is compared with the newest one that the recovery saw, not with the one that the user
    /// chose. What an earlier run of Album found out does not count, and neither does an answer from before a sleep.
    ///
    /// A cloud that does not answer cannot be waited for: it can be gone for good. When no cloud answers, or one gives a copy that
    /// cannot be read now, the claim waits.
    func mayUploadInformation(_ key: String, to place: String) async -> LibraryDataUpload {
        guard !recovery.isLoading else { return .wait(UploadWorker.shortWait) }
        while !Task.isCancelled {
            // In a cloud it counts already, so every place gets it.
            guard claimToCheck(key) != nil, (try? catalog.hasVerifiedJob(remoteKey: key)) != true else { return .go }
            if isClaimLeaving(key, besides: place) { return .wait(UploadWorker.shortWait) }
            // Both places have one time for the next question.
            let now = currentDate()
            if let due = [recovery.asksAgainAt, recovery.claimAsksAt].compactMap(\.self).max(), due > now {
                return .wait(due.timeIntervalSince(now))
            }
            let asleep = timeAsleep
            switch await checkClaim(key, for: place) {
            case .go where timeAsleep - asleep > .seconds(1): continue
            case .go:
                (recovery.claimChecks, recovery.claimAsksAt) = (0, nil)
                recovery.claimsLeft[place] = (key, .now, currentDate())
                return .go
            case let other: return other
            }
        }
        return .wait(UploadWorker.shortWait)
    }

    /// The upload of the claim to another place runs now, after its own check. It cannot be taken back any more, so nothing is
    /// decided until it ends. A place that is silent for longer is not waited for.
    private func isClaimLeaving(_ key: String, besides place: String) -> Bool {
        recovery.claimsLeft.contains { id, left in
            let age = ContinuousClock.now - left.at
            guard id != place, left.key == key, age < Self.claimPatience else { return false }
            guard let job = (try? catalog.jobs(destinationID: id, role: .library))?.first(where: { $0.remoteKey == key }) else { return false }
            // Right after its check, the row does not say it yet.
            return job.status == .uploading || job.status == .uploaded || (job.isOpen && job.updatedAt < left.date && age < .seconds(1))
        }
    }

    private static let claimPatience: Duration = .seconds(60)

    private func checkClaim(_ key: String, for place: String) async -> LibraryDataUpload {
        guard let before = claimToCheck(key) else { return .go }
        // `noteAnswer` said when the clouds are asked again.
        guard let reading = await readLibraryInformation() else { return .wait(UploadWorker.shortWait) }
        // The reading can have decided it.
        guard let row = claimToCheck(key), row.claimName == before.claimName else { return .go }
        if reading.valid.contains(where: { $0.remoteKey == key }) { return .go }
        if let current = reading.current, current.activeMac.id != row.macID,
           LibraryInformation.counts(
               (current.number, current.suffix),
               beforeOptional: row.seenInformation.flatMap { LibraryInformation.parse(name: $0) }) {
            return drop(key, at: place, for: LibraryState.Active(current))
        }
        do {
            guard let newer = try await newerLibrary(than: row, reading: reading) else { return .go }
            return drop(key, at: place, for: newer)
        } catch {
            if recovery.claimAsksAt.map({ $0 <= currentDate() }) ?? true {
                recovery.claimChecks += 1
                recovery.claimAsksAt = currentDate().addingTimeInterval(RetryPolicy.delay(attempt: recovery.claimChecks))
            }
            return .wait(UploadWorker.shortWait)
        }
    }

    /// The library row while `key` is the claim of a recovered library that no cloud is known to have.
    private func claimToCheck(_ key: String) -> LibraryRow? {
        guard let row = (try? catalog.libraryRow()) ?? nil, row.mustClaim, row.recoveredAt != nil, let claim = row.claimName,
              LibraryInformation.remoteKey(name: claim) == key
        else { return nil }
        return row
    }

    private func drop(_ key: String, at place: String, for active: LibraryState.Active) -> LibraryDataUpload {
        guard claimToCheck(key) != nil else { return .go }
        // It left for another place while this check ran.
        if isClaimLeaving(key, besides: place) || (try? catalog.hasVerifiedJob(remoteKey: key)) == true { return .wait(UploadWorker.shortWait) }
        return giveUpClaim(for: active) ? .drop : .wait(60)
    }

    /// The Mac that made a newer catalog copy than the newest one that the recovery saw; nil when there is none.
    private func newerLibrary(than row: LibraryRow, reading: InformationReading) async throws -> LibraryState.Active? {
        let (newer, answered) = try await newerCopy(than: row, in: placesToAsk(), reading: reading)
        guard let newer else {
            // The claim does not wait for the others, and the user hears of them.
            noteUnheard(Set(currentConfig.destinations.map(\.id)).subtracting(answered))
            return nil
        }
        var active = reading.current.flatMap { $0.activeMac.id == row.macID ? nil : LibraryState.Active($0) }
            ?? LibraryState.Active(number: 0, suffix: "", macID: newer.macID ?? "", macName: newer.macName)
        (active.hasNewerWork, active.newerCopy, active.newerCopyPlaces) = (true, newer.name, newer.places)
        active.newerCopyMac = newer.macName
        return active
    }

    /// The newest catalog copy in `places` that another Mac made after the newest one that the recovery saw, and the places that
    /// answered. Throws when none of them did.
    func newerCopy(
        than row: LibraryRow, in places: [BackupPlace], reading: InformationReading
    ) async throws -> (copy: NewerCopy?, answered: Set<String>) {
        guard let daily = ownDailyIdentity() else { throw EngineError.keysMissing }
        let scratch = try makeRecoveryFolder("claim")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let reader = BackupReader(places: places, timings: engineHooks.watchdog, scratch: scratch)
        var list = await reader.listEverywhere(prefix: "catalog/")
        noteRefusals(list.refused)
        // An SFTP server gives an empty list for a folder that is not there.
        let roots = await reader.withoutFolder(places.map(\.id).filter { !list.failed.contains($0) && list.isEmpty(in: $0) })
        let answered = Set(places.map(\.id)).subtracting(list.failed + roots.missing + roots.failed)
        guard !answered.isEmpty else { throw LibraryFinder.checkFailed(places.map(\.id), name: currentConfig.destinations.placeName) }
        // Made under the same library information, the newer copy has the later name. Newer information was looked at before.
        let seen = row.seenCopy ?? "", own = Set(try catalog.allJobs().filter { $0.role == .snapshot }.map(\.remoteKey))
        list.stored = list.stored.filter { $0.key > seen && !own.contains($0.key) }
        var keys = UnlockedKeys(daily: daily, recoveryRecipient: currentConfig.recipients.last ?? "", kind: .both)
        (keys.information, keys.allInformation) = (reading.current, reading.valid)
        var search = CatalogSearch(reader: reader, folder: scratch, keys: keys, list: list)
        defer { search.close() }
        func names(_ copy: String) -> String { LibraryFinder.names(of: list.holders(of: copy).sorted(), name: places.placeName) }
        do {
            // A copy that is damaged or has no photos is no newer library.
            guard let newest = try await search.findNewest(), CatalogSearch.isNewer(
                (newest.name, newest.turn), than: (seen, row.seenCopyTurn.flatMap { LibraryInformation.parse(name: $0) }))
            else { return (nil, answered) }
            let made = try newest.catalog.libraryRow()
            guard made?.macID != row.macID else { return (nil, answered) }
            return (NewerCopy(name: newest.name, places: names(newest.name), macID: made?.macID, macName: made?.macName), answered)
        } catch EngineError.newerAlbumNeeded {
            // Another Mac went on with a newer version of Album.
            let name = list.stored.keys.max() ?? seen
            return (NewerCopy(name: name, places: names(name), macID: nil, macName: nil), answered)
        }
    }

    struct NewerCopy: Sendable {
        var name: String
        /// The places that have it, in words.
        var places: String
        var macID: String?
        var macName: String?
    }

    /// Makes `active` the active Mac. What the user changed on this Mac since the recovery is saved in a file first, and the
    /// message says so. False when that file could not be written: then the claim only waits.
    @discardableResult
    func giveUpClaim(for active: LibraryState.Active) -> Bool {
        guard let row = (try? catalog.libraryRow()) ?? nil, let claim = row.claimName else { return true }
        let isRecovered = row.recoveredAt != nil && row.mustClaim
        var saved: String?
        if isRecovered, (try? catalog.isUnchanged(since: row.loadedDigest, countsUploads: false)) != true {
            guard let file = try? SafetyCopies.write(catalog, in: currentConfig.appSupport, before: "move") else { return false }
            saved = file.lastPathComponent
        }
        // The state first: a Mac that stops between the two steps still has its claim, and it is compared again.
        changeLibraryState {
            $0.active = active
            if isRecovered {
                $0.message = Self.lateClaimMessage(name: active.macName, hasNewerWork: active.hasNewerWork == true, savedAs: saved)
                $0.unheard = nil
            }
        }
        do {
            try catalog.changeLibraryRow { ($0.claimName, $0.mustClaim) = (nil, false) }
        } catch {
            return false
        }
        removeClaimFiles(claim, reason: Self.otherMacReason)
        tellLinks()
        emitEvent(.recoveryChanged)
        publishSoon()
        return true
    }

    /// A claim that does not count any more: its uploads that are still open, and then its file.
    func removeClaimFiles(_ claim: String, reason: String) {
        for job in (try? catalog.allJobs()) ?? [] where job.remoteKey == LibraryInformation.remoteKey(name: claim) {
            if let id = job.id { try? catalog.retireJob(id: id, reason: reason, now: currentDate()) }
        }
        try? FileManager.default.removeItem(at: informationFile(claim))
    }

    static let otherMacReason = "Retired: another Mac uses this library now."
}
