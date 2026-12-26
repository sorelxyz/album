import Foundation
import RollCore
import RollSync

// MARK: - The one place that removes an original for space

/// The steps of a removal. Tests stop between any two of them.
enum RemovalStep: String, CaseIterable, Sendable {
    // Nothing has changed yet.
    case fileChecked, copyChecked, placesConfirmed
    // The catalog says that the original is not here; the file still is.
    case catalogChanged
    // The file has its leaving name.
    case renamed
    case fileRemoved
    case finished
}

extension Engine {
    /// Removes the original of one photo or video from this Mac, when every condition of the space rule holds. Nothing else
    /// in Album removes an original without the user asking for it.
    ///
    /// 1. The library: a limit is set and passed, two places are configured and one of them answers at once, the recovery test is
    ///    current, a place said in this run that this is the active Mac and it has nothing left to say about that, no recovery
    ///    runs and no photo waits for its file, uploads are not paused, nothing is imported.
    /// 2. The photo in the catalog (`Catalog.reasonToStay`): verified in both places, not deleted, not held, not in use, no
    ///    open upload, off its card, with a small copy.
    /// 3. The file: a real file in the library folder, reached without a link, with exactly the imported content.
    /// 4. The small copy opens and belongs to this content.
    /// 5. The places, last, because their answer must be the newest: this Mac is still the active one for each of them, and both
    ///    have the original and the details file with the right checksum. A place that answers "no" gets the photo again.
    /// 6. Points 1 and 2 again, in the same moment and the same transaction that takes the original out of the catalog.
    ///    Then exactly the file of point 3 goes.
    ///
    /// The catalog changes first: a stop at any moment leaves a file too many (`settleLeavingOriginals`), never a photo
    /// that the catalog believes to be here.
    ///
    /// Returns nil when the original is gone, else why it stays.
    func removeOriginal(assetID: Int64) async -> StayReason? {
        let step = engineHooks.removalStep ?? { _ in }
        let places = currentConfig.destinations
        do {
            if let reason = try whyOriginalStays(assetID: assetID, places: places) { return reason }
            guard let asset = try catalog.asset(id: assetID), let path = asset.localPath else { return .notHere }

            // 3. The file.
            let root = currentConfig.libraryRoot
            let file: OriginalFile
            do {
                file = try OriginalFile(path: path, root: root)
                let hash = try await LocalCopies.detached { try file.hash() }
                guard hash == asset.contentHash, Int64(file.identity.size) == asset.byteSize else {
                    try catalog.noteDamagedOriginal(assetID: assetID, now: currentDate())
                    emitEvent(.spaceChanged)
                    return .damaged
                }
            } catch let failure as OriginalFile.Failure {
                return failure == .missing ? .notHere : .fileChanged
            }
            try step(.fileChecked)

            // 4. The small copy.
            guard await localCopies.check(asset) else { return .noCopy }
            try step(.copyChecked)

            // 5. The places.
            if let reason = await reasonOfInformation() { return reason }
            let answered: ContinuousClock.Instant
            switch await confirm(assetID: assetID, places: places) {
            case .not(let reason): return reason
            case .confirmed(let oldest): answered = oldest
            }
            // A long video takes minutes to confirm. Another Mac can have taken the library meanwhile.
            if let reason = await reasonOfInformation() { return reason }
            try Task.checkCancellation()
            try step(.placesConfirmed)

            // 6. From here to the end nothing else of the engine runs: there is no `await`.
            guard .now - answered < engineHooks.answersCount(asset.byteSize) else {
                try catalog.noteRefusal(assetID: assetID, isSlowPlaces: true, now: currentDate())
                return .answersTooOld
            }
            if let reason = try whyOriginalStays(assetID: assetID, places: places) { return reason }
            guard file.isUnchanged else { return .fileChanged }
            if let reason = try catalog.startLeaving(
                assetID: assetID, path: path, placeIDs: places.map(\.id), now: currentDate()) { return reason }
            do {
                try step(.catalogChanged)
                try file.remove(as: Self.leavingName(assetID)) { try step(.renamed) }
            } catch let failure as OriginalFile.Failure {
                // The file did not go. When it changed, or does not have its own name again, the next start or pass looks at it.
                guard case .system = failure else { return .fileChanged }
                if file.isInPlace { try catalog.cancelLeaving(assetID: assetID, path: path) }
                try catalog.noteRefusal(assetID: assetID, now: currentDate())
                return .refused
            }
            try step(.fileRemoved)
            try catalog.finishLeaving(assetID: assetID)
            try step(.finished)
            return nil
        } catch {
            return .stopped
        }
    }

    private static func leavingName(_ assetID: Int64) -> String { ".album-leaving-\(assetID)" }

    /// Which Mac is the active one, as the places say it. Not older than a few seconds. A new Mac can have said in one place
    /// only that it is the active one: every place must answer.
    private func reasonOfInformation() async -> StayReason? {
        guard let silent = await placesWithoutWord(maxAge: engineHooks.informationCounts).first else { return nil }
        return .blocked(ownDailyIdentity() == nil ? .keysNotReadable : .noAnswer(place: currentConfig.destinations.placeName(silent)))
    }

    /// Points 1 and 2 of `removeOriginal`, as they are now.
    private func whyOriginalStays(assetID: Int64, places: [DestinationSettings]) throws -> StayReason? {
        guard let limit = currentConfig.originalsLimit, try catalog.localBytes() > limit else { return .noNeed }
        // The answers of a place count for that place only.
        guard currentConfig.destinations == places else { return .placesChanged }
        if let block = spaceBlock() { return .blocked(block) }
        // A drive counts only after a look at its files (`confirmedIDs`). Until then it is a place that did not answer.
        let confirmed = confirmedIDs
        if let place = places.first(where: { !confirmed.contains($0.id) }) { return .notConfirmed(place: place.placeName) }
        guard space.holds[assetID] == nil else { return .inUse }
        return try catalog.reasonToStay(assetID: assetID, placeIDs: places.map(\.id), now: currentDate())
    }

    /// Why no original at all may leave now. Nil: nothing speaks against it.
    func spaceBlock() -> SpaceBlock? {
        if let block = backupBlock() { return block }
        guard !isRecoveringMoreThanSpaceAllows else { return .recovering }
        guard recoverySummary().waiting == nil else { return .photosWait }
        if let reason = recoveryTestReason { return .recoveryTest(reason) }
        guard !isImporting else { return .importing }
        return placeChangeBlock
    }

    /// Why no original may be in the backup alone: for the removal, and for a recovery that does not bring every original to
    /// this Mac.
    func backupBlock() -> SpaceBlock? {
        let places = currentConfig.destinations
        guard BackupRule.bothCopiesConfigured(places.map(\.id)) else { return .needsTwoPlaces }
        guard places.contains(where: \.isReadableAtOnce) else { return .needsReadablePlace }
        // A copy of the catalog on another Mac must not remove anything, and neither must the Mac that was used before.
        guard isActiveMac else { return .notActiveMac }
        // It can have been off for weeks, or another Mac can take the library before this one has said that it did.
        guard knowsWhoIsActive, let row = try? catalog.libraryRow(), !row.mustClaim, row.claimName == nil else {
            return .activeMacNotKnown
        }
        guard !currentConfig.uploadsPaused else { return .uploadsPaused }
        guard ownDailyIdentity() != nil else { return .keysNotReadable }
        return nil
    }

    /// For Fill in. It has just downloaded and opened the original with the key of this Mac, or its editing copy: that is
    /// the recovery test of this photo.
    var mayLeaveOriginalsInBackup: Bool {
        backupBlock() == nil && confirmedIDs.count == currentConfig.destinations.count
    }

    // MARK: - Both places, now

    /// Whether a place is away, asked for the small details file of one photo. Not a word about the photo itself: it saves
    /// the reading of an original for a removal that cannot come to its end. A drive counts as away until its files were
    /// compared with the catalog.
    ///
    /// `limit`: for a question that a person waits for. A place that needs longer for an answer counts as away.
    func placeThatIsAway(assetID: Int64, limit: Duration? = nil) async -> SpaceBlock? {
        let places = currentConfig.destinations, confirmed = confirmedIDs
        if let place = places.first(where: { !confirmed.contains($0.id) }) { return .noAnswer(place: place.placeName) }
        // It has no short limit, and it names no place.
        if limit == nil, case .blocked(let block) = await reasonOfInformation() { return block }
        guard case .not(.notConfirmed(let place)) = await confirm(assetID: assetID, places: places, detailsOnly: true, limit: limit)
        else { return nil }
        return .noAnswer(place: place)
    }

    /// Asks both places for this photo (`PlaceConfirmation`). A file that a place turned out not to have is uploaded again.
    private func confirm(
        assetID: Int64, places: [DestinationSettings], detailsOnly: Bool = false, limit: Duration? = nil
    ) async -> PlaceConfirmation.Outcome {
        guard let jobs = try? catalog.jobs(assetID: assetID).filter({ $0.status == .verified }) else { return .not(.stopped) }
        var asked: [PlaceConfirmation.Place] = []
        for settings in places {
            guard let destination = destination(id: settings.id) else {
                return .not(.notConfirmed(place: settings.placeName))
            }
            asked.append(.init(id: settings.id, name: settings.placeName, destination: destination))
        }
        let known = detailsOnly ? Set(jobs.filter { $0.role != .sidecar }.compactMap(\.id)) : []
        let timings = limit.map { WatchdogTimings(firstByte: .zero, stall: $0, tick: min(engineHooks.watchdog.tick, $0 / 10)) }
        return await PlaceConfirmation(timings: timings ?? engineHooks.watchdog, counts: engineHooks.answersCount).confirm(
            jobs: jobs, places: asked, known: known
        ) { [weak self] job in await self?.uploadAgain(job) }
    }

    /// For a card file whose original is not on this Mac: both places have the photo now, and this Mac can bring it back.
    /// Returns when the older answer came.
    func confirmedInBackup(assetID: Int64) async -> ContinuousClock.Instant? {
        guard mayLeaveOriginalsInBackup, case .confirmed(let at) = await confirm(assetID: assetID, places: currentConfig.destinations),
              mayLeaveOriginalsInBackup
        else { return nil }
        return at
    }

    /// The place does not have what the catalog says: the photo goes there again, from the original that stays here.
    private func uploadAgain(_ job: UploadJob) {
        try? catalog.giveUp(
            job, reason: "Retired: the file in this backup place is damaged or missing.", now: currentDate())
        reconcileSoon()
    }

    // MARK: - After a stop

    /// Removals that stopped half-way: a file that is still there and has the right content is the original again. It leaves
    /// later like any other, with every condition asked again. A file with other content stays where it is. Nothing is
    /// forgotten before the file has a name that a person can see, or is gone.
    func settleLeavingOriginals() async {
        guard let leaving = try? catalog.leavingOriginals(), !leaving.isEmpty else { return }
        for (assetID, path) in leaving {
            guard let asset = try? catalog.asset(id: assetID) else { continue }
            let root = currentConfig.libraryRoot, hash = asset.contentHash
            let place: String
            switch OriginalFile.putBack(path: path, root: root, leavingName: Self.leavingName(assetID)) {
            case .nothing: place = path
            case .back(let path): place = path
            case .notYet: continue
            }
            let isOriginal = try? await LocalCopies.detached {
                do {
                    return try OriginalFile(path: place, root: root).hash() == hash
                } catch OriginalFile.Failure.missing {
                    return false
                } catch OriginalFile.Failure.notInLibrary {
                    return false
                }
            }
            // Not readable now: asked again at the next pass.
            guard let isOriginal else { continue }
            if isOriginal, asset.localPath == nil {
                try? catalog.cancelLeaving(assetID: assetID, path: place)
            } else {
                try? catalog.finishLeaving(assetID: assetID)
            }
        }
    }
}
