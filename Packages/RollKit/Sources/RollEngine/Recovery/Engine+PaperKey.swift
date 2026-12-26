import Foundation
import RollCore
import RollCrypto
import RollSync

// MARK: - The copy of the daily key for the paper key

/// With this copy the paper key alone opens a backup. Everybody who knows the public paper key can make such a file with any
/// key in it, so a file under its name proves nothing until the paper key opened it. This Mac uploads only its own copy: the
/// one that it made, or the one that opened in a recovery. Where the name is taken it uses the next number.
extension Engine {
    /// The text is compared first, and forgotten. Then it must open a copy of the daily key in every backup place. Throws
    /// `EngineError.paperKeyNotChecked` for the right key when a place did not answer, or has no copy that it opens. That
    /// place then gets a good one.
    public func checkPaperKey(_ text: String) async throws -> PaperKeyCheck {
        let recipients = currentConfig.recipients
        guard recipients.count == 2 else { throw EngineError.keysMissing }
        guard let compact = RecoveryKey.paperKey(in: text), let paper = try? AgeIdentity(bech32: compact),
              paper.recipient.bech32 == recipients[1]
        else { return PaperKeyCheck(isRight: false) }
        let scratch = try makeRecoveryFolder("paper")
        defer { try? FileManager.default.removeItem(at: scratch) }
        // The answer names the places that are asked now, also when they change meanwhile.
        let ids = currentConfig.destinations.map(\.id), name = currentConfig.destinations.placeName
        let reader = BackupReader(places: backupPlaces(), timings: engineHooks.watchdog, scratch: scratch)
        let opens = await withTaskGroup(of: (String, Bool?).self) { group in
            for place in reader.places {
                group.addTask { (place.id, try? await reader.opensPaperCopy(in: place, paper: paper, recipient: recipients[0])) }
            }
            return await group.reduce(into: [String: Bool]()) { result, answer in result[answer.0] = answer.1 }
        }
        guard currentConfig.recipients == recipients else { throw EngineError.keysMissing }
        let problems = ids.compactMap { id -> String? in
            switch opens[id] {
            case true?: nil
            case false?: "It opens no key file in \(name(id))."
            case nil: "\(name(id)) did not answer."
            }
        }
        for id in ids where opens[id] == false && isActiveMac {
            for (job, _) in paperJobs(at: id) where job.status == .verified {
                if let id = job.id { try? catalog.retireVerifiedKeyCopy(id: id, now: currentDate()) }
            }
            tendLibrarySoon()
        }
        guard problems.isEmpty else { throw EngineError.paperKeyNotChecked(problems.joined(separator: " ")) }
        changeLibraryState { $0.paperKeyCheckedAt = currentDate() }
        return PaperKeyCheck(isRight: true, places: ids.map(name))
    }

    /// While a new passphrase waits: a backup place has the copy for the paper key.
    var isPaperKeyInBackup: Bool? {
        guard libraryState.newPassphraseAt != nil else { return nil }
        return currentConfig.destinations.contains { paperJobs(at: $0.id).contains { $0.job.status == .verified } }
    }

    private func paperJobs(at destinationID: String) -> [(job: UploadJob, number: Int)] {
        guard let recipient = currentConfig.recipients.first else { return [] }
        return ((try? catalog.keyJobs(destinationID: destinationID)) ?? []).compactMap { job in
            KeyObjects.paperNumber(of: job.remoteKey, recipient: recipient).map { (job, $0) }
        }
    }

    /// Makes sure that this Mac's own copy is on its way to every place that answers. The passphrase copy goes with `reconcile`.
    func syncKeyObjects() async throws {
        let recipients = currentConfig.recipients
        guard recipients.count == 2 else { return }
        let file = currentConfig.paperCopyURL
        if !FileManager.default.fileExists(atPath: file.path) {
            guard let daily = ownDailyIdentity() else { return }
            try StagingStore.writeAtomically(
                Age.encrypt(
                    KeyObjects.identityFile(daily, openedWith: "paper key"), recipients: [AgeRecipient(bech32: recipients[1])]),
                to: file)
        }
        let (sum, size) = try StagingStore.sha256(of: file)
        let crc64 = try CRC64NVME.checksum(file: file)
        let reader = BackupReader(places: placesToAsk(), timings: engineHooks.watchdog, scratch: currentConfig.appSupport)
        for place in reader.places {
            let open = paperJobs(at: place.id).filter { $0.job.sha256Hex == sum && $0.job.status != .retired }
            // Verified, or on its way.
            guard open.allSatisfy({ $0.job.status == .failed }) else { continue }
            guard let listed = try? await reader.list(place, prefix: KeyGuard.prefix) else { continue }
            func isStored(_ key: String) async throws -> Bool {
                let request = UploadRequest(localFile: file, key: key, byteCount: size, sha256Hex: sum, crc64: crc64)
                return try await Watchdog.value(engineHooks.watchdog, progressBased: false) { _ in
                    try await place.destination.verify(request)
                }
            }
            do {
                var isUploading = false
                for (job, _) in open {
                    // An upload that failed for another reason goes on.
                    let isListed = listed.contains { $0.key == job.remoteKey }
                    if isListed, let id = job.id, try await !isStored(job.remoteKey) {
                        try catalog.retireJob(id: id, reason: Catalog.takenName, now: currentDate())
                    } else {
                        isUploading = true
                    }
                }
                if isUploading { continue }
                let used = paperJobs(at: place.id).map(\.number)
                let there = listed.compactMap { object in
                    KeyObjects.paperNumber(of: object.key, recipient: recipients[0]).map { (number: $0, object: object) }
                }
                var number = KeyObjects.nextNumber(after: used + there.map(\.number))
                // The place can have this Mac's own copy: the one that opened in a recovery.
                for (stored, object) in there where object.size == size && !used.contains(stored) {
                    if try await isStored(object.key) { number = stored; break }
                }
                guard currentConfig.recipients == recipients, !recovery.isLoading else { return }
                try stagingStore.enqueueObject(
                    file: file, role: .key, key: KeyObjects.paperCopy(recipient: recipients[0], number: number),
                    destinationIDs: [place.id], now: currentDate())
                wakeUploadWorkers()
            } catch {
                // This place is looked at again in an hour. The others do not wait for it.
            }
        }
    }
}

extension BackupReader {
    /// True when the paper key opens a file in this place that holds the daily key `recipient` belongs to. Throws when the place
    /// did not answer.
    func opensPaperCopy(in place: BackupPlace, paper: AgeIdentity, recipient: String) async throws -> Bool {
        let names = try await list(place, prefix: KeyGuard.prefix).map(\.key)
            .filter { KeyObjects.paperNumber(of: $0, recipient: recipient) != nil }
        for name in KeyObjects.newestFirst(names) {
            let file = try await data(name, from: place)
            guard let plain = try? Age.decrypt(file, identities: [paper]) else { continue }
            if KeyObjects.identity(in: plain)?.recipient.bech32 == recipient { return true }
        }
        return false
    }
}
