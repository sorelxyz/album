import Foundation
import RollCore
import RollCrypto
import RollEngine
import Synchronization

/// An engine that is not `PreviewEngine`. Most calls fail; `setupState`, `importStatus` and the
/// destination calls answer with what the test set, and `send` pushes an event to every stream.
final class StubEngine: RollEngineAPI, @unchecked Sendable {
    // @unchecked: every mutable value is behind `state`.
    struct Unused: Error {}

    struct State {
        var setup = SetupState(hasKeys: true, destinations: [])
        var importStatus: [String: CardImportStatus] = [:]
        var importStatusCalls = 0
        var cards: [CardSummary] = []
        var saved: [(DestinationSettings, String?)] = []
        /// The `anyway` of each `saveDestination` call, also of the ones that failed.
        var savedAnyway: [Bool] = []
        /// What `saveDestination` throws without `anyway`; nil works.
        var saveFailure: (any Error)?
        var testResult = DestinationTestResult(ok: true, message: "Connected.")
        /// What `setupKeys` returns; nil throws.
        var kit: RecoveryKit?
        /// The passphrase of each `setupKeys` call, and the key file that the last one opens (made as the engine makes it).
        var passphrases: [String] = []
        var keyFile: Data?
        /// While true, `setupKeys` does not answer.
        var holdsSetup = false
        /// The recovery recipients `confirmRecoveryKey` was called with.
        var confirmed: [String] = []
        var confirmFailure: (any Error)?
        var continuations: [AsyncStream<EngineEvent>.Continuation] = []
        // MARK: Key guard
        var existing = ExistingKeys(found: [], unreachable: [])
        /// The passphrase and recovery text of each `restoreKeys` call.
        var restored: [(String, String)] = []
        var restoreFailure: (any Error)?
        /// The `allowUnverifiedRecovery` value of each `restoreKeys` call.
        var restoredAllow: [Bool] = []
        /// When true, `restoreKeys` throws `recoveryKeyCannotBeChecked` unless the call allows it.
        var restoreNeedsConfirmation = false
        // MARK: Faces
        /// The (person, hidden) of each `setPersonHidden` call.
        var hiddenCalls: [(Int64, Bool)] = []
        /// The (person, name) of each `renamePerson` call and the (people, target) of each `mergePeople` call.
        var renamed: [(Int64, String)] = []
        var merged: [([Int64], Int64)] = []
        /// What `renamePerson` and `mergePeople` throw; nil works.
        var peopleFailure: (any Error)?
        // MARK: Helper answers
        /// False: `checkedStatus`, `checkedSetupState` and the others of `EngineAnswerChecking` throw, like a helper that does not answer in time.
        var answers = true
        /// True: the questions of `EngineAnswerChecking` get no answer and no error until it is false again, like a helper that is busy.
        var isSilent = false
        /// The last real answer: what the calls that cannot throw say meanwhile, as in `XPCEngineClient`.
        var lastSetup: SetupState?
        /// The build `status()` reports.
        var build: String?
        // MARK: Import cancel and drag-in
        /// The import ids of each `cancelImport` call.
        var cancelled: [String] = []
        /// The urls of each `startFileImport` call.
        var dropped: [[URL]] = []
        /// What `startFileImport` throws; nil returns `droppedImportID`.
        var dropFailure: (any Error)?
        var droppedImportID = "files-1"
        // MARK: Video playback
        /// What `reviewItems` returns; nil throws.
        var reviewItems: [ReviewItem]?
        /// What `originalURL` returns; nil throws.
        var original: URL?
        // MARK: Space
        var space = SpaceStatus()
        var preview = SpacePreview()
        /// The limits that `setOriginalsLimit` got.
        var limits: [Int64?] = []
        /// Holds the calls about the limit until the test lets them go.
        var held: HeldCalls?
        /// What `editSourceURL` returns; nil answers with `original`.
        var shown: EditSource?
        /// The assets of each `noteUse` call.
        var uses: [[Int64]] = []
        var originalCalls = 0
        /// How long `originalURL` takes.
        var originalDelay: Duration = .zero
        var videoRetries = 0
        // MARK: Library
        /// The delete, restore, add and remove calls in order: "delete 1,2", "add 1 to Dogs".
        var libraryCalls: [String] = []
        /// Runs before `deleteAssets` returns.
        var onDelete: (@Sendable () async -> Void)?
        /// What `edit` returns and `saveEdits` saves, by asset id.
        var edits: [Int64: EditRecipe] = [:]
        /// How many photos each `saveEdits` call had.
        var savedEdits: [Int] = []
        /// What `saveEdits` throws; nil works.
        var saveEditsFailure: (any Error)?
        // MARK: Import
        /// The edits of card photos by item id; nil: `reviewRecipe` and `saveReviewRecipe` throw.
        var reviewRecipes: [String: EditRecipe]?
        /// How many of the next `saveReviewRecipe` calls fail.
        var recipeFailures = 0
        /// The decisions of each `startImport` call; nil: it throws.
        var imports: [[ReviewDecision]]?
        // MARK: Recovery
        var recovery = StubRecovery()
    }

    let state = Mutex(State())
    /// See `StubEngine+Sharing.swift`.
    let sharing = Mutex(StubSharing())
    let catalogPath = URL(filePath: "/nonexistent/catalog.sqlite")

    func send(_ event: EngineEvent) {
        for continuation in state.withLock({ $0.continuations }) { continuation.yield(event) }
    }

    func events() -> AsyncStream<EngineEvent> {
        let (stream, continuation) = AsyncStream<EngineEvent>.makeStream()
        state.withLock { $0.continuations.append(continuation) }
        return stream
    }

    func status() async -> EngineStatus {
        EngineStatus(
            health: isAway ? .attention("The helper does not answer.") : .safe, pendingUploads: 0, lastSnapshotAt: nil, destinations: [], build: state.withLock { $0.build })
    }
    func cards() async -> [CardSummary] { state.withLock { $0.cards } }

    /// True once a stream is open (events sent before are lost).
    var isSubscribed: Bool { state.withLock { !$0.continuations.isEmpty } }
    func reviewItems(cardID: String) async throws -> [ReviewItem] {
        guard let items = state.withLock({ $0.reviewItems }) else { throw Unused() }
        return items
    }
    func reviewThumbnail(cardID: String, itemID: String, maxPixel: Int) async throws -> Data? { throw Unused() }
    func startImport(cardID: String, decisions: [ReviewDecision]) async throws {
        try state.withLock { state in
            guard state.imports != nil else { throw Unused() }
            state.imports?.append(decisions)
        }
    }
    func backupProgress() async -> BackupProgress { .idle }
    func cleanCard(cardID: String, includeOlderBackedUp: Bool) async throws -> CleanResult { throw Unused() }
    func ejectCard(cardID: String) async throws { throw Unused() }
    func addToCollection(assetIDs: [Int64], name: String) async throws { record("add", assetIDs, " to \(name)") }
    func removeFromCollection(assetIDs: [Int64], name: String, deletingIfEmpty: Bool) async throws {
        record("remove", assetIDs, " from \(name)")
    }
    func record(_ call: String, _ ids: [Int64], _ rest: String = "") {
        state.withLock { $0.libraryCalls.append("\(call) \(ids.map(String.init).joined(separator: ","))\(rest)") }
    }
    func renamePerson(id: Int64, name: String) async throws {
        try state.withLock { state in
            if let failure = state.peopleFailure { throw failure }
            state.renamed.append((id, name))
        }
    }
    func originalURL(assetID: Int64) async throws -> URL {
        let (url, delay) = state.withLock { state in
            state.originalCalls += 1
            return (state.original, state.originalDelay)
        }
        if delay > .zero { try await Task.sleep(for: delay) }
        guard let url else { throw Unused() }
        return url
    }
    func setupKeys(passphrase: String) async throws -> RecoveryKit {
        state.withLock { $0.passphrases.append(passphrase) }
        while state.withLock({ $0.holdsSetup }) { try await Task.sleep(for: .milliseconds(2)) }
        let file = try Age.encrypt(
            Data("the daily key".utf8), passphrase: passphrase.precomposedStringWithCanonicalMapping, workFactor: 10)
        return try state.withLock { state in
            guard let kit = state.kit else { throw Unused() }
            state.keyFile = file
            return kit
        }
    }

    func confirmRecoveryKey(recoveryRecipient: String) async throws {
        try state.withLock { state in
            state.confirmed.append(recoveryRecipient)
            if let failure = state.confirmFailure { throw failure }
        }
    }

    func saveDestination(_ d: DestinationSettings, secret: String?, anyway: Bool) async throws {
        try state.withLock { state in
            state.savedAnyway.append(anyway)
            if let failure = state.saveFailure, !anyway { throw failure }
            state.saved.append((d, secret))
        }
    }

    func testDestination(id: String) async throws -> DestinationTestResult {
        state.withLock { $0.testResult }
    }

    /// Without an answer: the last one, or "nothing set up".
    func setupState() async -> SetupState {
        state.withLock { state in
            guard state.answers, !state.isSilent else { return state.lastSetup ?? SetupState(hasKeys: false, destinations: []) }
            state.lastSetup = state.setup
            return state.setup
        }
    }

    func importStatus(cardID: String) async -> CardImportStatus? {
        state.withLock { state in
            state.importStatusCalls += 1
            return state.importStatus[cardID]
        }
    }

    // MARK: - Key guard

    func existingBackupKeys() async -> ExistingKeys {
        guard isAway else { return state.withLock { $0.existing } }
        return ExistingKeys(found: [], unreachable: await setupState().destinations.map(\.id))
    }

    func restoreKeys(passphrase: String, recoveryIdentity: String, allowUnverifiedRecovery: Bool) async throws {
        try state.withLock { state in
            state.restored.append((passphrase, recoveryIdentity))
            state.restoredAllow.append(allowUnverifiedRecovery)
            try state.recovery.check(.passphrase(passphrase))
            if state.restoreNeedsConfirmation, !allowUnverifiedRecovery { throw EngineError.recoveryKeyCannotBeChecked }
            if let failure = state.restoreFailure { throw failure }
        }
    }

    // MARK: - Pause and delete
    func setUploadsPaused(_ paused: Bool) async throws { throw Unused() }
    func deleteAssets(ids: [Int64]) async throws {
        record("delete", ids)
        await state.withLock { $0.onDelete }?()
    }
    func restoreAssets(ids: [Int64]) async throws { record("restore", ids) }
    func purgeDeleted(ids: [Int64]?) async throws -> PurgeResult { throw Unused() }
    func ovhRemovalStatus() async -> OVHRemovalStatus { .none }
    func removeFromOVH(accessKeyID: String, secret: String) async throws -> OVHRemovalResult { throw Unused() }
}

// MARK: - Faces

extension StubEngine {
    func faceScanProgress() async -> FaceScanProgress {
        FaceScanProgress(done: 0, total: 0, modelReady: false, message: nil)
    }
    func mergePeople(_ ids: [Int64], into target: Int64) async throws {
        try state.withLock { state in
            if let failure = state.peopleFailure { throw failure }
            state.merged.append((ids, target))
        }
    }
    func setPersonHidden(id: Int64, hidden: Bool) async throws {
        state.withLock { $0.hiddenCalls.append((id, hidden)) }
    }
    func faceCropURL(faceID: Int64) async throws -> URL { throw Unused() }
}

// MARK: - Helper answers

extension StubEngine: EngineAnswerChecking {
    struct NoAnswer: Error {}

    private var isAway: Bool { state.withLock { !$0.answers || $0.isSilent } }

    private func waitForTheHelper() async throws {
        while state.withLock({ $0.isSilent }) { try await Task.sleep(for: .milliseconds(2)) }
        guard state.withLock({ $0.answers }) else { throw NoAnswer() }
    }

    func checkedStatus() async throws -> EngineStatus {
        try await waitForTheHelper()
        return await status()
    }

    func checkedSetupState() async throws -> SetupState {
        try await waitForTheHelper()
        return await setupState()
    }

    func checkedRecoveryStatus() async throws -> RecoveryStatus {
        try await waitForTheHelper()
        return await recoveryStatus()
    }

    func checkedKeysStatus() async throws -> KeysStatus {
        try await waitForTheHelper()
        return await keysStatus()
    }
}
