import Foundation
// See `CatalogQueries.swift`.
import GRDB
import RollCore

// MARK: - Files that a place lost

/// The daily look also compares what this library has uploaded with the lists. A file that is not in the list of its place, or is
/// shorter there, can be lost, or the list was wrong. So the place is asked for that file alone, as before the removal of an original.
/// Only when it says no the file counts as lost: the photo goes to that place again, from its original. Nothing is deleted.
extension Engine {
    /// The files that one look asks for. When a place lost more, the next look comes sooner.
    static let lostFilesPerLook = 200
    static let nextLookForLostFiles: TimeInterval = 3600

    /// `before` is what the settings said when `places` were connected: a place that moved since then has another connection.
    func repairLostFiles(
        known: [String: [VerifiedObject]], listing: BackupListing, places: [BackupPlace], before: [DestinationSettings]
    ) async {
        let question = PlaceConfirmation(timings: engineHooks.watchdog)
        var asked = 0, lost: Set<Int64> = []
        defer { if !lost.isEmpty { noteLostFiles(of: lost) } }
        nextPlace: for place in places where listing.places[place.id] != nil {
            for object in known[place.id] ?? []
            where RemoteLayout.folder(ofRemoteKey: object.key) != nil && listing.size(of: object.key, at: place.id) != object.size {
                guard !Task.isCancelled, isActiveMac, !currentConfig.uploadsPaused else { return }
                guard asked < Self.lostFilesPerLook else {
                    changeLibraryState { $0.lastLook = currentDate().addingTimeInterval(Self.nextLookForLostFiles - Self.lookInterval) }
                    return
                }
                guard let job = try? catalog.verifiedJob(id: object.jobID), let assetID = job.assetID else { continue }
                asked += 1
                let answer = await question.ask(place.destination, for: job)
                // A place that does not answer any more, or that moved meanwhile, is asked at the next look.
                guard answer != .noAnswer, let now = currentConfig.destinations.first(where: { $0.id == place.id }),
                      before.contains(where: { $0.id == place.id && $0.sameLocation(as: now) })
                else { continue nextPlace }
                guard answer == .hasNot else { continue }
                try? catalog.giveUp(job, reason: BackupMatcher.missingReason, now: currentDate())
                lost.insert(assetID)
            }
        }
    }

    /// The same for the files that a new Mac reads first (`PlaceGap`): the copies of the daily key and the library information go up again
    /// under their names, and a place without any whole copy of the catalog gets a new one.
    func repairLostKeyFiles(known: [String: [VerifiedObject]], reader: BackupReader, before: [DestinationSettings]) async {
        let question = PlaceConfirmation(timings: engineHooks.watchdog)
        var isSending = false, needsCopy = false
        nextPlace: for place in reader.places {
            let files = (known[place.id] ?? []).filter { RemoteLayout.folder(ofRemoteKey: $0.key) == nil }
            guard let keys = try? await reader.list(place, prefix: KeyGuard.prefix),
                  let information = try? await reader.list(place, prefix: LibraryInformation.prefix),
                  let copies = try? await reader.list(place, prefix: "catalog/")
            else { continue }
            let there = Dictionary((keys + information + copies).map { ($0.key, $0.size) }, uniquingKeysWith: { first, _ in first })
            for file in files where RemoteKeys.snapshotDate(file.key) == nil && there[file.key] == nil {
                guard !isReplaced(file.key, in: keys.map(\.key)) else { continue }
                guard let job = try? catalog.verifiedJob(id: file.jobID), FileManager.default.fileExists(atPath: job.localFile)
                else { continue }
                let answer = await question.ask(place.destination, for: job)
                guard !Task.isCancelled, isActiveMac, !currentConfig.uploadsPaused else { return }
                guard answer != .noAnswer, let now = currentConfig.destinations.first(where: { $0.id == place.id }),
                      before.contains(where: { $0.id == place.id && $0.sameLocation(as: now) })
                else { continue nextPlace }
                guard answer == .hasNot else { continue }
                try? catalog.resetMissing(jobIDs: [file.jobID], place: place.name, now: currentDate())
                isSending = true
            }
            noteUnopenedCopies(keys.map(\.key), at: place.id)
            let own = files.filter { RemoteKeys.snapshotDate($0.key) != nil }
            if !own.isEmpty, !own.contains(where: { there[$0.key] == $0.size }) { needsCopy = true }
        }
        if isSending {
            wakeUploadWorkers()
            publishSoon()
        }
        if needsCopy, isActiveMac, !currentConfig.uploadsPaused { try? await runCatalogBackup() }
    }

    /// A new passphrase takes the copy for the old one away (`confirmNewPassphrase`), also when another Mac changed it.
    private func isReplaced(_ name: String, in names: [String]) -> Bool {
        guard let recipient = currentConfig.recipients.first, let number = KeyObjects.number(of: name, recipient: recipient)
        else { return false }
        return names.contains {
            KeyObjects.number(of: $0, recipient: recipient).map { $0 > number && $0 <= KeyObjects.largestNumber / 2 } == true
        }
    }

    /// A photo that has its original on this Mac, or in another place, gets its files again. One without any original waits for it, and
    /// Album says so.
    private func noteLostFiles(of assetIDs: Set<Int64>) {
        for id in assetIDs {
            guard let asset = try? catalog.asset(id: id), asset.purgedAt == nil, let jobs = try? catalog.jobs(assetID: id),
                  let item = try? catalog.recoveryItem(assetID: id) ?? RecoveryItem(assetID: id, state: .done), item.state == .done
            else { continue }
            let isHere = asset.localPath.map { FileManager.default.fileExists(atPath: $0) } ?? false
            let isInAPlace = jobs.contains { $0.role == .original && ($0.status == .verified || $0.status == .unchecked) }
            guard !isHere, !isInAPlace else { continue }
            try? catalog.saveRecoveryItem(RecoveryItem(assetID: id, state: .waiting, reason: .missing))
        }
        recovery.cachedSummary = nil
        emitEvent(.assetsChanged)
        emitEvent(.recoveryChanged)
        reconcileSoon()
        spaceWorkWanted()
        publishSoon()
    }
}

extension Catalog {
    func verifiedJob(id: Int64) throws -> UploadJob? {
        try database.read { db in try UploadJob.filter(key: id).filter(Column("status") == "verified").fetchOne(db) }
    }
}
