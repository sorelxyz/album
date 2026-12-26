import Foundation
import RollCore
import RollCrypto
import RollSync

/// The lost-key guard. A backup that already has keys is never keyed again: key setup is refused and the
/// keys are restored from the wrapped daily key on a destination, with the passphrase and the paper key.
enum KeyGuard {
    static let prefix = "keys/"
    /// How long one place may take to say whether it holds keys. The app waits 15 s for the answer about all of them.
    static let placeLimit: Duration = .seconds(10)
    static let foreignKeysMessage =
        "This place holds a backup made with other keys. Use Restore keys, or choose another folder or bucket."

    static let damagedKeysMessage = "This place has a damaged key file of another backup. Choose another folder or bucket."

    /// Why a key could not be checked (`EngineError.keyNotChecked`).
    static func noWholeFile(in places: String) -> String { "Every file that could prove it in \(places) is damaged." }
    static func damagedKeyFile(in places: String) -> String { "A key file in \(places) is damaged." }

    /// The `keys/daily-identity-*.age` objects on `destination`.
    static func keyFiles(on destination: any Destination) async throws -> [String] {
        try await destination.list(prefix: prefix)
            .map(\.key)
            .filter { $0.hasPrefix(KeyObjects.passphrasePrefix) && $0.hasSuffix(".age") }
            .sorted()
    }

    static func reason(_ error: any Error) -> ExistingKeys.Reason {
        switch error {
        case DestinationError.notConnected(let name): .driveIsAway(name: name)
        case DestinationError.authenticationFailed: .loginRefused
        case DestinationError.serverNotTrusted: .serverNotTrusted
        case DestinationError.serverKeyChanged: .serverKeyChanged
        default: .noAnswer
        }
    }

    /// The objects that say that `destination` holds a backup with keys: every copy of a daily key, and the library information.
    static func signsOfABackup(on destination: any Destination) async throws -> [String] {
        let keys = try await destination.list(prefix: prefix).map(\.key).filter(KeyObjects.isKeyFile)
        let information = try await destination.list(prefix: LibraryInformation.prefix).map(\.key)
            .filter { LibraryInformation.parse(remoteKey: $0) != nil }
        return keys.sorted() + information.sorted()
    }

    /// The copies of another daily key than the own one in a place.
    enum ForeignKeys: Equatable, Sendable {
        case none
        /// Only files that are empty or cut: nobody can say what they were.
        case damaged
        case whole

        /// Why nothing is uploaded there.
        var message: String? {
            switch self {
            case .none: nil
            case .damaged: KeyGuard.damagedKeysMessage
            case .whole: KeyGuard.foreignKeysMessage
            }
        }
    }

    /// Whether `destination` holds a copy of another daily key than the one of `dailyRecipient` (`KeyObjects`). The names decide, unless
    /// every such file was read and is damaged: a read that fails or takes too long changes nothing. Throws only when the list fails.
    static func foreignKeys(
        on destination: any Destination, dailyRecipient: String, timings: WatchdogTimings
    ) async throws -> ForeignKeys {
        let files = try await Watchdog.value(timings, progressBased: false) { _ in try await destination.list(prefix: prefix) }
            .filter { KeyObjects.isForeign($0.key, recipient: dailyRecipient) }
        guard !files.isEmpty else { return .none }
        // A limit of its own: the time that the list took does not count here.
        let areDamaged = try? await Watchdog.value(timings, progressBased: false, limit: min(timings.overall(), placeLimit)) { _ in
            for file in files
            where try await header(of: file, on: destination, scratch: FileManager.default.temporaryDirectory) != nil { return false }
            return true
        }
        return areDamaged == true ? .damaged : .whole
    }

    /// The start of an encrypted file with its complete age header; nil when the file is empty, or was cut before the end of it.
    static func header(of object: RemoteObject, on destination: any Destination, scratch: URL) async throws -> Data? {
        guard object.size > 0 else { return nil }
        let file = scratch.appendingPathComponent("header-\(UUID().uuidString).age", isDirectory: false)
        defer { try? FileManager.default.removeItem(at: file) }
        try await destination.download(key: object.key, to: file, progress: { _ in })
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let head = try handle.read(upToCount: 16 * 1024) ?? Data()
        return Age.hasHeader(head) ? head : nil
    }

    /// How many months back (from this one) the proof search looks for a sidecar in `YYYY/MM/`.
    static let proofMonths = 96
    /// After so many damaged details files the proof search ends.
    static let proofDetails = 100

    /// `YYYY/MM/` of the month `back` months before `date` (UTC), as the remote layout names folders.
    static func monthPrefix(from date: Date, back: Int) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let shifted = calendar.date(byAdding: .month, value: -back, to: date) ?? date
        let p = calendar.dateComponents([.year, .month], from: shifted)
        return String(format: "%04d/%02d/", p.year ?? 0, p.month ?? 0)
    }
}

extension Engine {
    // MARK: - Key guard

    public func existingBackupKeys() async -> ExistingKeys {
        let places = keyGuardDestinations()
        let timings = engineHooks.watchdog
        let limit = min(timings.overall(), KeyGuard.placeLimit)
        let all = currentConfig.destinations
        var found: [String: [String]] = [:]
        var reasons = Dictionary(
            all.filter { !$0.isTrusted }.map { ($0.id, ExistingKeys.Reason.serverNotTrusted) }, uniquingKeysWith: { a, _ in a })
        await withTaskGroup(of: (String, Result<[String], any Error>).self) { group in
            for place in places {
                group.addTask {
                    (place.id, await Watchdog.run(timings, progressBased: false, limit: limit) { _ in
                        try await KeyGuard.signsOfABackup(on: place.destination)
                    }.result)
                }
            }
            for await (id, answer) in group {
                switch answer {
                case .success(let keys): found[id] = keys
                case .failure(let error): reasons[id] = KeyGuard.reason(error)
                }
            }
        }
        return ExistingKeys(
            found: places.flatMap { place in (found[place.id] ?? []).map { KeyFileRef(destinationID: place.id, key: $0) } },
            unreachable: all.map(\.id).filter { reasons[$0] != nil }, reasons: reasons)
    }

    /// Called at the start of `setupKeys`: new keys are never made for a backup that has keys.
    func refuseNewKeysIfBackupExists() async throws {
        let existing = await existingBackupKeys()
        if !existing.found.isEmpty { throw EngineError.existingBackupFound }
        // Fail closed: a place that cannot be listed may hold keys. So may a server that Album does not log in to yet.
        if !existing.unreachable.isEmpty {
            throw EngineError.backupCheckFailed(existing.unreachable.map(currentConfig.destinations.placeName).joined(separator: " and "))
        }
    }

    public func restoreKeys(passphrase: String, recoveryIdentity: String, allowUnverifiedRecovery: Bool) async throws {
        let normalized = passphrase.precomposedStringWithCanonicalMapping
        guard !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw EngineError.emptyPassphrase
        }
        // Held for this call only. It is never stored or logged.
        guard let recovery = try? AgeIdentity(bech32: recoveryIdentity.trimmingCharacters(in: .whitespacesAndNewlines))
        else { throw EngineError.recoveryKeyDoesNotMatch }
        try beginKeyRestore()
        defer { endKeyRestore() }

        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("roll-restore-keys-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let places = keyGuardDestinations()
        let opened = try await openWrappedKey(passphrase: normalized, places: places, scratch: scratch)
        let daily = opened.daily

        // Both keys must open the header of a file that is already in the backup. Only the header is read:
        // no plaintext is made.
        let header = try await findProofHeader(places: places, scratch: scratch)
        if let header {
            guard Age.opensHeader(of: header, identities: [daily]) else { throw EngineError.passphraseDoesNotMatch }
            guard Age.opensHeader(of: header, identities: [recovery]) else { throw EngineError.recoveryKeyDoesNotMatch }
        } else if !allowUnverifiedRecovery {
            // Every listing worked and the backup has no encrypted file: the key cannot be checked.
            throw EngineError.recoveryKeyCannotBeChecked
        }
        try commitRestoredKeys(
            daily: daily, recoveryRecipient: recovery.recipient.bech32, wrapped: opened.file, number: opened.number,
            copies: opened.copies, hasLibrary: header != nil)
    }

    /// Downloads the wrapped daily keys and returns the first that `passphrase` opens, newest first, with its bytes and its
    /// number: this Mac goes on from it. `copies` are all passphrase copies of the same key, with the places that have them: what
    /// is in the other ones is not known.
    private func openWrappedKey(
        passphrase: String, places: [(id: String, destination: any Destination)], scratch: URL
    ) async throws -> (daily: AgeIdentity, file: Data, number: Int, copies: [String: Set<String>]) {
        var sawKeyFile = false
        var lastError: (any Error)?
        var damaged = DamagedKeyFiles()
        var holders: [String: Set<String>] = [:]
        for place in places {
            do {
                for key in try await KeyGuard.keyFiles(on: place.destination) { holders[key, default: []].insert(place.id) }
            } catch { lastError = error }
        }
        for place in places {
            for key in KeyObjects.newestFirst(holders.filter { $0.value.contains(place.id) }.map(\.key)) {
                let file = scratch.appendingPathComponent("wrapped-\(UUID().uuidString).age")
                do {
                    try await place.destination.download(key: key, to: file, progress: { _ in })
                } catch { lastError = error; continue }
                sawKeyFile = true
                let data = try Data(contentsOf: file)
                try? FileManager.default.removeItem(at: file)
                let opened = await damaged.open(data, of: key, in: place.id) { try Age.decrypt($0, passphrase: passphrase) }
                guard let opened, let daily = KeyObjects.identity(in: opened),
                      let number = KeyObjects.number(of: key, recipient: daily.recipient.bech32)
                else { continue }
                let copies = holders.filter { KeyObjects.number(of: $0.key, recipient: daily.recipient.bech32) != nil }
                let own = KeyObjects.ownNumber(ofCopy: number, among: copies.keys, recipient: daily.recipient.bech32)
                return (daily, data, own, copies)
            }
        }
        if let places = damaged.places {
            throw EngineError.keyNotChecked(
                KeyGuard.damagedKeyFile(in: LibraryFinder.names(of: places, name: currentConfig.destinations.placeName)))
        }
        if sawKeyFile { throw EngineError.passphraseDoesNotMatch }
        if let lastError { throw lastError }
        throw EngineError.invalidDestination("No saved folder or bucket holds keys for a backup.")
    }

    /// The first bytes (the age header) of one catalog snapshot, else of one existing sidecar. A file that is empty or cut in its header
    /// is no proof, and the next one is tried. Nil only when every listing worked and the backup holds neither. A listing or download
    /// that fails throws `backupCheckFailed`, unless another place gave a proof: "could not look" is never "nothing there". Files
    /// without any whole one throw `keyNotChecked`: they do not say that a key is wrong.
    /// Lists are small: `catalog/`, then one `YYYY/MM/` at a time, newest first. Never a whole year.
    func findProofHeader(
        places: [(id: String, destination: any Destination)], scratch: URL
    ) async throws -> Data? {
        var failed: String?
        var damaged: Set<String> = []
        var detailsLeft = KeyGuard.proofDetails
        let now = Date()
        var steps: [(prefix: String, suffix: String)] = [("catalog/", ".sqlite.age")]
        steps += (0..<KeyGuard.proofMonths).map { (KeyGuard.monthPrefix(from: now, back: $0), ".json.age") }
        for (index, step) in steps.enumerated() {
            for place in places {
                do {
                    let objects = try await place.destination.list(prefix: step.prefix).filter {
                        // `._name` is a file of macOS, not of the backup.
                        $0.key.hasSuffix(step.suffix) && !($0.key as NSString).lastPathComponent.hasPrefix("._")
                    }
                    for object in objects where index == 0 || detailsLeft > 0 {
                        if let header = try await KeyGuard.header(of: object, on: place.destination, scratch: scratch) { return header }
                        damaged.insert(place.id)
                        if index > 0 { detailsLeft -= 1 }
                    }
                } catch {
                    failed = failed ?? currentConfig.destinations.placeName(place.id)
                }
            }
            if detailsLeft == 0 { break }
        }
        if let failed { throw EngineError.backupCheckFailed(failed) }
        guard damaged.isEmpty else {
            throw EngineError.keyNotChecked(
                KeyGuard.noWholeFile(in: LibraryFinder.names(of: damaged.sorted(), name: currentConfig.destinations.placeName)))
        }
        return nil
    }
}

/// The key files that a typed key was tried on and that are damaged in every place that gave them. One of them can be the file that
/// the key opens, so the key is not called wrong.
struct DamagedKeyFiles {
    private var damaged: [String: Set<String>] = [:]
    private var whole: Set<String> = []

    /// The places with those files; nil without any. A name that Album does not give proves nothing.
    var places: [String]? {
        let left = damaged.filter { !whole.contains($0.key) && KeyObjects.hasUsualNumber($0.key) }.values.reduce(into: Set()) { $0.formUnion($1) }
        return left.isEmpty ? nil : left.sorted()
    }

    /// `place` has the same bytes under `name` as a place before.
    mutating func noteSameFile(_ name: String, in place: String) { damaged[name]?.insert(place) }

    /// Opens the bytes of the key file `name` from `place`; nil when the key is another one, or the file is damaged. A second of work on
    /// purpose (scrypt).
    mutating func open(
        _ data: Data, of name: String, in place: String, decrypt: @escaping @Sendable (Data) throws -> Data
    ) async -> Data? {
        let result = await Task.detached { Result { try decrypt(data) } }.value
        switch result {
        case .success(let opened):
            whole.insert(name)
            return opened
        case .failure(AgeError.noMatchingIdentity): whole.insert(name)
        case .failure: damaged[name, default: []].insert(place)
        }
        return nil
    }
}
