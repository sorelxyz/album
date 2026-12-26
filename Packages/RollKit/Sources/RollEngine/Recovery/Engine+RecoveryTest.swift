import Foundation
import RollCore
import RollCrypto
import RollSync

// MARK: - Test recovery

extension RecoveryTestResult.Ending {
    init(_ error: any Error) {
        self = switch error {
        case EngineError.nothingToRecover: .nothingToRecover
        case EngineError.newerAlbumNeeded: .newerAlbum
        case EngineError.backupCheckFailed, DestinationError.unreachable, DestinationError.notConnected, is WatchdogError, is URLError:
            .stopped
        case _ where ImportPipeline.isDiskFull(error): .diskFull
        default: .failed
        }
    }
}

extension RecoveryTestResult {
    /// A file with the right size and the wrong content was found: the daily look compares only names and sizes.
    public var hasDamagedFile: Bool { problems.contains { $0.hasSuffix(Self.damaged) } }
    fileprivate static let damaged = " is damaged or missing."
}

/// Goes through Unlock, Find and Load in a temporary folder, looks whether each place alone would be enough, and checks some
/// originals of each cloud copy. It writes nothing in a cloud, nothing in the catalog, and the active Mac stays the same.
extension Engine {
    /// Originals that are downloaded from each place.
    static let testedOriginals = 3

    public func testRecovery(key: RecoveryKey) async throws -> RecoveryTestResult {
        guard !recovery.isLoading else { throw EngineError.recoveryInProgress }
        let setup = currentTestSetup
        let folder = try makeRecoveryFolder("test")
        defer { try? FileManager.default.removeItem(at: folder) }
        let finder = try libraryFinder(folder: folder)
        // A key that opens nothing is no test: the user typed something else.
        let keys = try await finder.unlock(key)
        let result: RecoveryTestResult
        do {
            result = try await test(keys, typed: key, finder: finder, folder: folder)
        } catch {
            if !(error is CancellationError) {
                record(RecoveryTestResult(
                    ok: false, date: currentDate(), photosInCatalog: 0, photosFound: [:], filesChecked: 0, keyKind: keys.kind,
                    problems: Self.testProblem(error).map { [$0] } ?? [], usedOldPassphrase: isOldPassphrase(keys),
                    ending: .init(error)), keys: keys, setup: setup)
            }
            throw error
        }
        record(result, keys: keys, setup: setup)
        return result
    }

    /// The reason of a test that ended early. Nil when only a developer understands it: the page has words for each ending.
    private static func testProblem(_ error: any Error) -> String? {
        switch error {
        case EngineError.backupCheckFailed(let places): "\(places) did not answer."
        case let error as EngineError: error.localizedDescription
        default: nil
        }
    }

    /// What the settings show, and what the space on this Mac depends on. A good test with an old passphrase is not kept: that
    /// one stops working when its copy is removed. `setup` is from before the test: a change while it ran is a change after it.
    private func record(_ result: RecoveryTestResult, keys: UnlockedKeys, setup: TestedSetup) {
        guard currentConfig.recipients.first == keys.daily.recipient.bech32 else { return }
        changeLibraryState {
            if !result.ok || result.usedOldPassphrase != true {
                $0.lastTest = result
                $0.lastTestRecipient = keys.daily.recipient.bech32
                ($0.lastTestSetup, $0.latestDate) = (setup, nil)
            }
            // As in "Check paper key": it counts when the key opens every place.
            let hasGap = result.gaps?.contains { $0.parts.contains(.paperKeyCopy) } == true
            if keys.kind != .passphrase, !hasGap { $0.paperKeyCheckedAt = result.date }
        }
        // Originals can wait for a good test.
        spaceWorkWanted()
    }

    /// Nil when no passphrase was typed. The newest copy can still be on its way to the backup.
    private func isOldPassphrase(_ keys: UnlockedKeys) -> Bool? {
        guard let opened = keys.passphraseCopy?.number else { return nil }
        return newestPassphrase(keys).map { opened < $0 } ?? false
    }

    private func test(
        _ keys: UnlockedKeys, typed key: RecoveryKey, finder: LibraryFinder, folder: URL
    ) async throws -> RecoveryTestResult {
        // Before the lists: a file that arrives after them is not lost.
        let sent = try currentConfig.destinations.reduce(into: [String: Set<String>]()) { sent, place in
            let jobs = try [ObjectRole.key, .library, .snapshot].flatMap { try catalog.jobs(destinationID: place.id, role: $0) }
            sent[place.id] = Set(jobs.filter { $0.status == .verified }.map(\.remoteKey))
        }
        let held = try await finder.find(keys)
        guard let copy = held.found.copies.first(where: \.isSuggested) else { throw EngineError.nothingToRecover }

        let mac = LibraryRow(
            libraryID: UUID().uuidString.lowercased(), macID: UUID().uuidString.lowercased(), macName: nil, hardware: nil,
            createdAt: currentDate())
        let loaded = try await LibraryLoader(reader: finder.reader, folder: folder, now: currentDate(), step: { _ in })
            .load(
                copy: held.files[copy.id], keys: keys, openedCopy: keys.passphraseCopy?.number, details: held.details, local: nil,
                mac: mac)
        let recovered = try Catalog(path: loaded.file)
        defer { try? recovered.close() }

        let configured = currentConfig.destinations.map(\.id)
        let answered = configured.filter { loaded.listed.contains($0) }
        var counts = try recovered.photosFound(destinationIDs: answered)
        var problems: [String] = []
        var ok = true
        func fail(_ problem: String) {
            ok = false
            problems.append(problem)
        }
        let silent = Set(held.unanswered + held.withoutFolder)
        let name = currentConfig.destinations.placeName
        for id in configured where !answered.contains(id) || silent.contains(id) {
            fail(finder.leftOut[id]
                ?? (held.withoutFolder.contains(id) ? LibraryFinder.noFolderMessage(name(id)) : "\(name(id)) did not answer."))
        }
        if let recipient = currentConfig.recipients.first, recipient != keys.daily.recipient.bech32 {
            fail("The backup places hold a backup with other keys than this Mac.")
        }
        if let damage = held.damage { fail(damage) }
        keys.problems.forEach(fail)
        // The result later permits that originals leave this Mac: each backup place can be the only one that is left.
        let places = finder.reader.places.filter { answered.contains($0.id) && !silent.contains($0.id) }
        var gaps: [PlaceGap] = []
        for (place, parts) in await parts(in: places, key: key, keys: keys, reader: finder.reader) {
            guard let parts else {
                fail("\(place.name) did not answer.")
                counts.found[place.id] = nil
                continue
            }
            gaps += PlaceGap.gaps(
                parts.missing.map { ($0, state(of: $0, names: parts.names, sent: sent[place.id] ?? [], keys: keys)) },
                place: place.id, name: place.name)
        }
        gaps.forEach { fail($0.problem) }
        let reasons = try recovered.waitingPhotos().map(\.reason)
        for (reason, text) in [
            (RecoveryItem.Reason.missing, "in no backup place any more"), (.neverUploaded, "not in the backup yet"),
            (.otherCopy, "only in a backup place that did not answer"), (.archived, "only in a cold archive"),
        ] {
            let count = reasons.count { $0 == reason }
            if count > 0 { fail("\(Self.photos(count)) \(text).") }
        }
        if loaded.report.unknownOriginals > 0 { fail(Self.unknownFilesMessage(loaded.report.unknownOriginals)) }
        for id in answered {
            let wrong = loaded.report.wrongSizes[id] ?? []
            if !wrong.isEmpty {
                fail("\(wrong.count == 1 ? "1 file" : "\(wrong.count) files") in \(name(id)) \(wrong.count == 1 ? "has" : "have") "
                    + "the wrong size: \(Self.list(wrong)).")
            }
            // The result later permits that originals leave this Mac: each backup place must have every photo.
            if (counts.found[id] ?? 0) < counts.all {
                fail("\(name(id)) has \(counts.found[id] ?? 0) of \(counts.all) photos.")
            }
        }
        let notSaved = try photosMissing(in: recovered)
        if notSaved > 0 { fail("\(Self.photos(notSaved)) on this Mac and not in the backup yet.") }

        let (checked, wrong) = try await checkOriginals(of: recovered, reader: finder.reader, daily: keys.daily, listed: loaded.listed)
        wrong.forEach(fail)
        if checked == 0, counts.all > 0, wrong.isEmpty { fail("No original could be checked.") }

        return RecoveryTestResult(
            ok: ok, date: currentDate(), photosInCatalog: counts.all, photosFound: counts.found, filesChecked: checked,
            keyKind: keys.kind, problems: problems, usedOldPassphrase: isOldPassphrase(keys), gaps: gaps)
    }

    /// What each place has of the files that a new Mac reads first; nil when it did not answer.
    private func parts(
        in places: [BackupPlace], key: RecoveryKey, keys: UnlockedKeys, reader: BackupReader
    ) async -> [(place: BackupPlace, parts: PlaceParts?)] {
        let catalogs = await reader.listEverywhere(prefix: "catalog/")
        let found = await withTaskGroup(of: (String, PlaceParts?).self) { group in
            for place in places where !catalogs.failed.contains(place.id) {
                group.addTask { (place.id, try? await reader.parts(in: place, key: key, keys: keys, catalogs: catalogs)) }
            }
            return await group.reduce(into: [String: PlaceParts]()) { $0[$1.0] = $1.1 }
        }
        return places.map { ($0, found[$0.id]) }
    }

    /// Whether this Mac sends a missing file by itself. `sent` are the files that it uploaded there, `names` the ones that are there now.
    private func state(of part: PlaceGap.Part, names: Set<String>, sent: Set<String>, keys: UnlockedKeys) -> PlaceGap.State {
        let recipient = keys.daily.recipient.bech32
        func isOne(_ name: String) -> Bool {
            switch part {
            case .passphraseCopy: KeyObjects.number(of: name, recipient: recipient) != nil
            case .paperKeyCopy: KeyObjects.paperNumber(of: name, recipient: recipient) != nil
            case .libraryInformation: LibraryInformation.parse(remoteKey: name) != nil
            case .catalogCopy: RemoteKeys.snapshotDate(name) != nil
            }
        }
        // Another Mac sends the files, and this one does not know what is on its way.
        guard isActiveMac, currentConfig.recipients.first == recipient else { return names.contains(where: isOne) ? .stays : .lost }
        var own = sent.filter(isOne)
        if part == .passphraseCopy {
            // After a recovery with the paper key this Mac has none to send.
            guard let number = currentConfig.wrappedKeys().first?.number else { return .stays }
            own.formIntersection([KeyObjects.passphraseCopy(recipient: recipient, number: number)])
        }
        return own.isEmpty ? .onItsWay : own.isDisjoint(with: names) ? .lost : .stays
    }

    /// The number of the newest passphrase copy in the backup and on this Mac. Nobody can say who made a name near the largest number.
    private func newestPassphrase(_ keys: UnlockedKeys) -> Int? {
        let recipient = keys.daily.recipient.bech32
        let own = currentConfig.recipients.first == recipient ? currentConfig.wrappedKeys().map(\.number) : []
        return (keys.passphraseCopies.keys.compactMap { KeyObjects.number(of: $0, recipient: recipient) } + own)
            .filter { $0 <= KeyObjects.largestNumber / 2 }.max()
    }

    /// "A.JPG, B.JPG, C.JPG and 4 more": the first names of a list that can be long.
    static func list(_ names: [String]) -> String {
        let names = Set(names).sorted(), first = names.prefix(namedFiles), more = names.count - first.count
        guard more == 0 else { return first.joined(separator: ", ") + " and \(more) more" }
        return first.count < 2 ? first.joined() : first.dropLast().joined(separator: ", ") + " and " + first[first.count - 1]
    }

    private static let namedFiles = 3

    private static func photos(_ count: Int) -> String { count == 1 ? "1 photo is" : "\(count) photos are" }

    /// Photos of this library that did not come back in the test.
    private func photosMissing(in recovered: Catalog) throws -> Int {
        guard try catalog.libraryRow()?.isLoaded != false, isActiveMac else { return 0 }
        let there = Set(try recovered.allAssets().map(\.contentHash))
        return try catalog.allAssets().count { $0.deletedAt == nil && !$0.aiHeld && !there.contains($0.contentHash) }
    }

    /// Downloads random originals from each place that can be read now, decrypts them and compares their content.
    private func checkOriginals(
        of recovered: Catalog, reader: BackupReader, daily: AgeIdentity, listed: Set<String>
    ) async throws -> (checked: Int, problems: [String]) {
        let filler = PhotoFiller(
            catalog: recovered, reader: reader, daily: daily, libraryRoot: reader.scratch, thumbsRoot: reader.scratch,
            configured: [], copies: localCopies, clock: { Date() }, freeBytes: engineHooks.freeBytes ?? FreeSpace.bytes,
            claims: recovery.space, thumbnailsMade: { _ in }, step: { _ in })
        let assets = Dictionary(
            try recovered.allAssets().compactMap { asset in asset.id.map { ($0, asset) } }, uniquingKeysWith: { a, _ in a })
        let jobs = try recovered.allJobs().filter { $0.role == .original && $0.status == .unchecked }
        var checked = 0
        var problems: [String] = []
        for place in reader.places where !place.isArchive && listed.contains(place.id) {
            for job in jobs.filter({ $0.destinationID == place.id }).shuffled().prefix(Self.testedOriginals) {
                guard let asset = job.assetID.flatMap({ assets[$0] }) else { continue }
                do {
                    if try await filler.isGood(job, at: place, asset: asset) {
                        checked += 1
                    } else {
                        problems.append("\(asset.originalName) in \(place.name)" + RecoveryTestResult.damaged)
                    }
                } catch {
                    problems.append(
                        "\(asset.originalName) could not be read from \(place.name): \(UploadWorker.describe(error))")
                }
            }
        }
        return (checked, problems)
    }

    /// The last test was good, it is not too old, and it was made with the keys and places that this library has now.
    var recoveryTestIsCurrent: Bool { recoveryTestReason == nil }
}
