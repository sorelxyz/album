import Foundation
import RollEngine

// MARK: - Recovery

/// What the stub answers to the recovery and key calls, and what it was asked. The calls that change something are in
/// `changes`: a test of "nothing is written yet" looks at it.
struct StubRecovery {
    var found: Result<FoundLibrary, any Error> = .failure(EngineError.nothingToRecover)
    var recoverFailure: (any Error)?
    var takeOverFailure: (any Error)?
    var status = RecoveryStatus.idle
    var test: Result<RecoveryTestResult, any Error> = .failure(EngineError.nothingToRecover)
    var keys = KeysStatus(activeMac: .init(isThisMac: true, name: nil))
    var changeFailure: (any Error)?
    var paperKeyIsRight = false
    var paperKeyPlaces: [String]?
    /// While true, the check of the paper key does not answer.
    var holdsPaperKey = false
    var paperKeyFailure: (any Error)?
    var backUpFailure: (any Error)?
    /// The keys of the searches and the tests.
    var searched: [RecoveryKey] = []
    var tested: [RecoveryKey] = []
    var checked: [String] = []
    /// "recover copy-1", "take over", "take over without newer work", "new passphrase", "back up now".
    var changes: [String] = []
    /// While true, the search does not answer.
    var holdsSearch = false
    /// The one passphrase that opens the backup, exactly; nil: every key opens it.
    var opensWith: String?

    func check(_ key: RecoveryKey) throws {
        guard let opensWith else { return }
        switch key {
        case .passphrase(let typed), .both(let typed, _):
            guard typed == opensWith else { throw EngineError.passphraseDoesNotMatch }
        case .paperKey: break
        }
    }
    /// Without a real answer `recoveryStatus` and `keysStatus` give their stand-ins, as the XPC client does.
    static let standIn = KeysStatus(activeMac: .init(isThisMac: true, name: nil))
    // MARK: Places
    /// The places of `connectBackupPlace` with their secrets, and what it answers.
    var connected: [(DestinationSettings, String?)] = []
    var connection: Result<DestinationTestResult, any Error> = .success(DestinationTestResult(ok: true, message: "Connected."))
    var removedPlaces: [String] = []
    var removeFailure: (any Error)?
}

extension StubEngine {
    func findLibrary(key: RecoveryKey) async throws -> FoundLibrary {
        state.withLock { $0.recovery.searched.append(key) }
        while state.withLock({ $0.recovery.holdsSearch }) { try await Task.sleep(for: .milliseconds(2)) }
        return try state.withLock { state in
            try state.recovery.check(key)
            return try state.recovery.found.get()
        }
    }
    func recoverLibrary(foundID: String, copyID: String) async throws {
        try state.withLock { state in
            state.recovery.changes.append("recover \(copyID)")
            if let failure = state.recovery.recoverFailure { throw failure }
        }
    }
    func recoveryStatus() async -> RecoveryStatus { state.withLock { $0.answers ? $0.recovery.status : .idle } }
    func testRecovery(key: RecoveryKey) async throws -> RecoveryTestResult {
        try state.withLock { state in
            state.recovery.tested.append(key)
            try state.recovery.check(key)
            return try state.recovery.test.get()
        }
    }
    func keysStatus() async -> KeysStatus { state.withLock { $0.answers ? $0.recovery.keys : StubRecovery.standIn } }
    func changePassphrase(_ new: String) async throws {
        try state.withLock { state in
            state.recovery.changes.append("new passphrase")
            if let failure = state.recovery.changeFailure { throw failure }
        }
    }
    func checkPaperKey(_ text: String) async throws -> PaperKeyCheck {
        while state.withLock({ $0.recovery.holdsPaperKey }) { try await Task.sleep(for: .milliseconds(2)) }
        return try state.withLock { state in
            state.recovery.checked.append(text)
            if let failure = state.recovery.paperKeyFailure { throw failure }
            return PaperKeyCheck(isRight: state.recovery.paperKeyIsRight, places: state.recovery.paperKeyPlaces)
        }
    }
    func takeOverLibrary(withoutNewerWork: Bool) async throws {
        try state.withLock { state in
            state.recovery.changes.append(withoutNewerWork ? "take over without newer work" : "take over")
            if let failure = state.recovery.takeOverFailure { throw failure }
        }
    }
    func backUpLibraryDataNow() async throws {
        try state.withLock { state in
            state.recovery.changes.append("back up now")
            if let failure = state.recovery.backUpFailure { throw failure }
        }
    }
}

// MARK: - The places of a recovery

extension StubEngine {
    func connectBackupPlace(_ d: DestinationSettings, secret: String?) async throws -> DestinationTestResult {
        try state.withLock { state in
            state.recovery.connected.append((d, secret))
            return try state.recovery.connection.get()
        }
    }
    func removeBackupPlace(id: String) async throws {
        try state.withLock { state in
            if let failure = state.recovery.removeFailure { throw failure }
            state.recovery.removedPlaces.append(id)
        }
    }
}

extension FoundLibrary {
    /// Three copies: the suggested one, one from yesterday and an old one.
    static func sample(now: Date = Date()) -> FoundLibrary {
        func copy(_ id: String, daysAgo: Double, photos: Int, suggested: Bool, note: String? = nil) -> LibraryCopy {
            LibraryCopy(
                id: id, date: now.addingTimeInterval(-daysAgo * 86_400), macName: "MacBook Pro", photos: photos, videos: 12,
                collections: 3, edits: 13, people: 5, addedLater: suggested ? 2 : 0, isSuggested: suggested, note: note)
        }
        return FoundLibrary(id: "found", macName: "MacBook Pro", copies: [
            copy("copy-1", daysAgo: 0, photos: 398, suggested: true),
            copy("copy-2", daysAgo: 1, photos: 396, suggested: false, note: "Photos that you deleted for good after this day can come back."),
            copy("copy-3", daysAgo: 9, photos: 350, suggested: false),
        ], needsBothKeys: false)
    }
}
