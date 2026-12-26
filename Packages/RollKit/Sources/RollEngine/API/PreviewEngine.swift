import CoreGraphics
import Foundation
import ImageIO
import RollCore
import RollIngest
import Synchronization
import UniformTypeIdentifiers

public enum PreviewEngineError: Error, Equatable, Sendable {
    case unknownCard(String)
    case unknownItem(String)
    case importInProgress
    case emptyName
    case emptyPassphrase
}

/// An in-memory engine for UI work and SwiftUI previews.
///
/// It shows one fake LUMIX card with 29 items. `startImport` runs a scripted import and
/// backup: it emits `.importProgress`, then `.backupProgress` on a timer (one update per
/// `tickInterval`), then `.statusChanged` and `.assetsChanged`. Nothing touches the disk.
///
/// With a `PreviewLibrary` (UI work on a sample catalog), the calls that change photos change that library, so the app
/// shows them.
public final class PreviewEngine: RollEngineAPI {
    public static let cardID = "preview-card"
    public static let itemCount = 29

    public let catalogPath: URL
    /// The sample library that the app shows; nil without one.
    public let library: PreviewLibrary?
    private let tickInterval: Duration
    private let state: Mutex<State>

    private struct State {
        var card: CardSummary?
        var items: [ReviewItem]
        var status: EngineStatus
        var progress: BackupProgress = .idle
        var subscribers: [UUID: AsyncStream<EngineEvent>.Continuation] = [:]
        var importTask: Task<Void, Never>?
        var libraryBackup: Task<Void, Never>?
        var keptPending: Set<String> = []
        var keptVerified: Set<String> = []
        var skipped: Set<String> = []
        var collections: [String: Set<Int64>] = [:]
        var personNames: [Int64: String] = [:]
        var destinations: [String: DestinationSettings] = [:]
        var hasKeys = true
        /// Files the running script has copied to "this Mac".
        var copiedCount = 0
        /// Recipes of card photos in the review, by item id.
        var reviewRecipes: [String: EditRecipe] = [:]
        // MARK: - Pause and delete
        var deleted: Set<Int64> = []
        var ovhReady = 0
        // MARK: - Import cancel and drag-in
        /// The import the script runs: the card id, or the id of an import of dropped files.
        var runningImportID: String?
        var cancelRequested = false
        // MARK: - Recovery
        var keys = KeysStatus(
            passphraseSetAt: Date(timeIntervalSinceNow: -3 * 86_400), activeMac: .init(isThisMac: true, name: "This Mac"))
        /// When the scripted recovery put the library in place.
        var recoveredAt: Date?
        var answers = PreviewRecovery()
        /// The ids of imports of dropped files.
        var fileImportIDs: Set<String> = []
        // MARK: - Sharing
        var shares: [ShareSummary] = []
        var shareStorage: ShareStorageSettings?
        /// Videos that are too large, and what "Test sharing" says when it fails.
        var tooLarge: [String] = []
        /// The videos of `tooLarge` are all that the album has.
        var hasOnlyTooLarge = false
        var shareTestProblem: String?
        /// Looks like a helper that does not answer.
        var isSilentAboutShares = false
        // MARK: - Space
        var space = PreviewEngine.exampleSpace(ProcessInfo.processInfo.environment["ROLL_DEV_SPACE"])
        /// Originals that `ROLL_DEV_AWAY` took away and that came back.
        var broughtBack: Set<Int64> = []
    }

    public init(
        tickInterval: Duration = .milliseconds(250),
        catalogPath: URL = FileManager.default.temporaryDirectory
            .appending(path: "RollPreview/catalog.sqlite"),
        library: PreviewLibrary? = nil
    ) {
        self.tickInterval = tickInterval
        self.catalogPath = library?.catalogFile ?? catalogPath
        self.library = library
        let items = Self.makeItems()
        let new = items.filter { !$0.alreadyBackedUp }
        let card = CardSummary(
            id: Self.cardID, volumeName: "LUMIX", cameraModel: "DC-S5M2X",
            cameraSerial: "XS2P0012345", newCount: new.count,
            newBytes: new.reduce(0) { $0 + $1.byteSize },
            alreadyBackedUpCount: items.count - new.count
        )
        let destinations = [
            DestinationSettings(id: "hot", kind: .sftp, host: "backup.example.net", port: 23, username: "roll", path: "roll"),
            DestinationSettings(
                id: "cold", kind: .s3, endpoint: "https://s3.example.net", region: "eu-west",
                bucket: "roll-cold", accessKeyID: "PREVIEW"
            ),
        ]
        let status = EngineStatus(
            health: .safe, pendingUploads: 0, lastSnapshotAt: Self.baseDate,
            destinations: [
                DestinationStatus(id: "hot", kind: .sftp, reachable: true, verifiedBytes: 412_000_000_000),
                DestinationStatus(id: "cold", kind: .s3, reachable: true, verifiedBytes: 409_000_000_000),
            ]
        )
        var initial = State(card: card, items: items, status: status)
        initial.destinations = Dictionary(uniqueKeysWithValues: destinations.map { ($0.id, $0) })
        initial.personNames = [1: "Maya", 2: "Nora"]
        let goesOn = library?.backupGoesOn
        if goesOn != nil { initial.status.health = .backingUp }
        state = Mutex(initial)
        if let goesOn { followLibraryBackup(goesOn: goesOn) }
    }

    deinit {
        state.withLock { state in
            state.importTask?.cancel()
            state.libraryBackup?.cancel()
            for continuation in state.subscribers.values { continuation.finish() }
        }
    }

    // MARK: - Events

    public func events() -> AsyncStream<EngineEvent> {
        let (stream, continuation) = AsyncStream<EngineEvent>.makeStream(bufferingPolicy: .bufferingNewest(256))
        let id = UUID()
        state.withLock { $0.subscribers[id] = continuation }
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.subscribers.removeValue(forKey: id) }
        }
        return stream
    }

    private func emit(_ events: EngineEvent...) {
        let subscribers = state.withLock { Array($0.subscribers.values) }
        for event in events {
            for continuation in subscribers { continuation.yield(event) }
        }
    }

    // MARK: - Status

    public func status() async -> EngineStatus {
        state.withLock { $0.status }
    }

    public func backupProgress() async -> BackupProgress {
        state.withLock { $0.progress }
    }

    /// Shows a pause banner in the UI. Pass `nil` to resume.
    public func simulatePause(_ reason: PauseReason?) {
        let progress = state.withLock { state in
            state.progress.pause = reason
            return state.progress
        }
        emit(.backupProgress(progress))
    }

    // MARK: - Cards

    public func cards() async -> [CardSummary] {
        state.withLock { $0.card.map { [$0] } ?? [] }
    }

    public func reviewItems(cardID: String) async throws -> [ReviewItem] {
        try state.withLock { state in
            guard state.card?.id == cardID else { throw PreviewEngineError.unknownCard(cardID) }
            return state.items
        }
    }

    public func reviewThumbnail(cardID: String, itemID: String, maxPixel: Int) async throws -> Data? {
        let (index, item) = try state.withLock { state in
            guard state.card?.id == cardID else { throw PreviewEngineError.unknownCard(cardID) }
            guard let index = state.items.firstIndex(where: { $0.id == itemID }) else {
                throw PreviewEngineError.unknownItem(itemID)
            }
            return (index, state.items[index])
        }
        return Self.renderThumbnail(index: index, kind: item.kind, maxPixel: maxPixel)
    }

    public func startImport(cardID: String, decisions: [ReviewDecision]) async throws {
        let keep = Set(decisions.filter(\.keep).map(\.itemID))
        try state.withLock { state in
            guard state.card?.id == cardID else { throw PreviewEngineError.unknownCard(cardID) }
            guard state.importTask == nil else { throw PreviewEngineError.importInProgress }
            let kept = state.items.filter { keep.contains($0.id) && !$0.alreadyBackedUp }
            state.keptPending = Set(kept.map(\.id))
            state.copiedCount = 0
            // A kept photo's recipe becomes the asset's edit; a skipped one's is dropped.
            for decision in decisions {
                let recipe = state.reviewRecipes.removeValue(forKey: decision.itemID)
                guard decision.keep, let recipe else { continue }
                edits.withLock { $0[Self.assetID(forItemID: decision.itemID)] = recipe }
            }
            state.skipped = Set(state.items.filter { !keep.contains($0.id) && !$0.alreadyBackedUp }.map(\.id))
            for decision in decisions where decision.keep {
                for name in decision.collections {
                    state.collections[name, default: []].insert(Self.assetID(forItemID: decision.itemID))
                }
            }
            state.status.health = .backingUp
            state.status.pendingUploads = kept.count * 2
            state.runningImportID = cardID
            state.cancelRequested = false
            // The task is stored under the same lock, so a second start always sees it.
            let status = state.status
            state.importTask = Task { [weak self] in
                self?.emit(.statusChanged(status))
                await self?.runScript(cardID: cardID, items: kept)
            }
        }
    }

    public func cleanCard(cardID: String, includeOlderBackedUp: Bool) async throws -> CleanResult {
        let (result, card) = try state.withLock { state -> (CleanResult, CardSummary) in
            guard var card = state.card, card.id == cardID else { throw PreviewEngineError.unknownCard(cardID) }
            var deletable = state.keptVerified
            if includeOlderBackedUp {
                deletable.formUnion(state.items.filter(\.alreadyBackedUp).map(\.id))
            }
            let result = CleanResult(
                deleted: deletable.count, refused: state.keptPending.count, skippedNotKept: state.skipped.count
            )
            state.items.removeAll { deletable.contains($0.id) }
            state.keptVerified.subtract(deletable)
            card.alreadyBackedUpCount = state.items.filter(\.alreadyBackedUp).count
            state.card = card
            return (result, card)
        }
        emit(.cardInserted(card))
        return result
    }

    public func ejectCard(cardID: String) async throws {
        try state.withLock { state in
            guard state.card?.id == cardID else { throw PreviewEngineError.unknownCard(cardID) }
            state.card = nil
        }
        emit(.cardRemoved(id: cardID))
    }

    // MARK: - Library

    public func addToCollection(assetIDs: [Int64], name: String) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw PreviewEngineError.emptyName }
        state.withLock { $0.collections[trimmed, default: []].formUnion(assetIDs) }
        try library?.catalog.addAssets(assetIDs, toCollection: trimmed)
        emit(.assetsChanged)
    }

    public func removeFromCollection(assetIDs: [Int64], name: String, deletingIfEmpty: Bool) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        state.withLock {
            $0.collections[trimmed]?.subtract(assetIDs)
            if deletingIfEmpty, $0.collections[trimmed]?.isEmpty == true { $0.collections[trimmed] = nil }
        }
        try library?.catalog.removeAssets(assetIDs, fromCollection: trimmed, deletingIfEmpty: deletingIfEmpty)
        emit(.assetsChanged)
    }

    public func renamePerson(id: Int64, name: String) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw PreviewEngineError.emptyName }
        state.withLock { $0.personNames[id] = trimmed }
        _ = try library?.catalog.renameOrMergePerson(id: id, name: trimmed)
        emit(.assetsChanged)
    }

    public func originalURL(assetID: Int64) async throws -> URL {
        try await bringBack(assetID)
        return Self.devOriginal(assetID) ?? library?.localFile(assetID: assetID)
            ?? FileManager.default.temporaryDirectory.appending(path: "RollPreview/originals/asset-\(assetID).RW2")
    }

    /// Originals for UI work: `asset-<id>.<any>` in the folder of `ROLL_DEV_ORIGINALS` (Debug), else none.
    private static func devOriginal(_ assetID: Int64) -> URL? {
        #if DEBUG
        guard let path = ProcessInfo.processInfo.environment["ROLL_DEV_ORIGINALS"] else { return nil }
        let files = try? FileManager.default.contentsOfDirectory(at: URL(filePath: path), includingPropertiesForKeys: nil)
        return files?.first { $0.deletingPathExtension().lastPathComponent == "asset-\(assetID)" }
        #else
        return nil
        #endif
    }

    // MARK: - Keys and destinations

    public func setupKeys(passphrase: String) async throws -> RecoveryKit {
        guard !passphrase.isEmpty else { throw PreviewEngineError.emptyPassphrase }
        // Placeholder strings only: the preview engine never makes real keys.
        return RecoveryKit(
            // As long as a real one, for the page that shows it.
            recoveryIdentityBech32: "AGE-SECRET-KEY-1JUSTTHEPREVIEWPREVIEWONLYNOTAREALKEYPREVIEWONLYNOTAREALKEY",
            dailyRecipient: "age1previewdailyrecipient",
            recoveryRecipient: "age1previewrecoveryrecipient"
        )
    }

    public func confirmRecoveryKey(recoveryRecipient: String) async throws {}

    public func saveDestination(_ d: DestinationSettings, secret: String?, anyway: Bool) async throws {
        let status = state.withLock { state in
            state.destinations[d.id] = d
            if let index = state.status.destinations.firstIndex(where: { $0.id == d.id }) {
                state.status.destinations[index].kind = d.kind
            } else {
                state.status.destinations.append(DestinationStatus(id: d.id, kind: d.kind, reachable: nil, verifiedBytes: 0))
            }
            return state.status
        }
        emit(.statusChanged(status))
    }

    public func testDestination(id: String) async throws -> DestinationTestResult {
        let settings = state.withLock { $0.destinations[id] }
        guard let settings else {
            return DestinationTestResult(ok: false, message: "No destination with the ID \"\(id)\".")
        }
        let target = settings.host ?? settings.bucket ?? settings.path ?? settings.id
        return DestinationTestResult(
            ok: true, message: "Preview: connected to \(target).",
            hostKeyFingerprint: settings.kind == .sftp ? HostKeyFingerprint.sha256(openSSHPublicKey: Self.previewHostKey) : nil)
    }

    /// A made-up ed25519 host key line for the preview's SFTP destination.
    static let previewHostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFByZXZpZXcgaG9zdCBrZXkgLSBub3QgcmVhbCEhIQ"

    public func setupState() async -> SetupState {
        state.withLock { state in
            SetupState(hasKeys: state.hasKeys, destinations: state.destinations.values.sorted { $0.id > $1.id })
        }
    }

    /// The preview card's kept files: all are on this Mac once imported, and safe when the script ends.
    public func importStatus(cardID: String) async -> CardImportStatus? {
        state.withLock { state in
            if state.fileImportIDs.contains(cardID) {
                let kept = state.keptPending.count + state.keptVerified.count
                let onMac = state.importTask == nil ? kept : state.copiedCount
                return CardImportStatus(
                    kept: kept, localVerified: min(onMac, kept), fullyBackedUp: state.keptVerified.count,
                    deletableNow: 0, olderBackedUp: 0, olderBackedUpSince: nil)
            }
            guard state.card?.id == cardID else { return nil }
            let kept = state.keptPending.count + state.keptVerified.count
            let onMac = state.importTask == nil ? kept : state.copiedCount
            let older = state.items.filter { $0.alreadyBackedUp && !state.keptVerified.contains($0.id) }.count
            let inAlbum = older + min(onMac, kept)
            // Like the engine: with one place nothing is safe, and no card is cleaned.
            guard BackupRule.bothCopiesConfigured(Array(state.destinations.keys)) else {
                return CardImportStatus(
                    kept: kept, localVerified: min(onMac, kept), fullyBackedUp: 0, deletableNow: 0, olderBackedUp: 0,
                    olderBackedUpSince: nil, onCard: state.items.count, notInAlbum: state.items.count - inAlbum,
                    inAlbumNotSafe: inAlbum, notInAlbumMark: state.items.count - inAlbum)
            }
            return CardImportStatus(
                kept: kept, localVerified: min(onMac, kept), fullyBackedUp: state.keptVerified.count,
                deletableNow: state.keptVerified.count, olderBackedUp: older,
                olderBackedUpSince: older > 0 ? Self.baseDate : nil, onCard: state.items.count,
                notInAlbum: state.items.count - inAlbum, inAlbumNotSafe: inAlbum - older - state.keptVerified.count,
                notInAlbumMark: state.items.count - inAlbum)
        }
    }

    // MARK: - Edits

    /// Saved recipes by asset id (in memory only; the preview has no thumbnails to make again).
    private let edits = Mutex<[Int64: EditRecipe]>([:])

    public func edit(assetID: Int64) async throws -> EditRecipe? {
        edits.withLock { $0[assetID] }
    }

    public func saveEdit(assetID: Int64, recipe: EditRecipe) async throws {
        edits.withLock { $0[assetID] = recipe.isIdentity ? nil : recipe }
        emit(.assetsChanged)
    }

    public func revertEdit(assetID: Int64) async throws {
        edits.withLock { _ = $0.removeValue(forKey: assetID) }
        emit(.assetsChanged)
    }

    // MARK: - Edits in the import review

    private let reviewRenderer = ReviewRenderer()

    /// The index and item of a card photo.
    private func reviewPhoto(_ cardID: String, _ itemID: String) throws -> Int {
        try state.withLock { state in
            guard state.card?.id == cardID else { throw PreviewEngineError.unknownCard(cardID) }
            guard let index = state.items.firstIndex(where: { $0.id == itemID }) else {
                throw PreviewEngineError.unknownItem(itemID)
            }
            guard state.items[index].kind == .photo else { throw EditError.notAPhoto(state.items[index].fileName) }
            return index
        }
    }

    public func reviewRecipe(cardID: String, itemID: String) async throws -> EditRecipe? {
        _ = try reviewPhoto(cardID, itemID)
        return state.withLock { $0.reviewRecipes[itemID] }
    }

    public func saveReviewRecipe(cardID: String, itemID: String, recipe: EditRecipe) async throws {
        _ = try reviewPhoto(cardID, itemID)
        state.withLock { $0.reviewRecipes[itemID] = recipe.isIdentity ? nil : recipe }
    }

    public func reviewEditSource(cardID: String, itemID: String) async throws -> EditSourceInfo {
        let index = try reviewPhoto(cardID, itemID)
        return try await reviewRenderer.open(key: itemID) { try Self.previewOriginal(index: index, itemID: itemID) }
    }

    public func renderReviewItem(
        cardID: String, itemID: String, recipe: EditRecipe, maxPixel: Int, wholeFrame: Bool
    ) async throws -> Data {
        let index = try reviewPhoto(cardID, itemID)
        return try await reviewRenderer.render(key: itemID, recipe: recipe, maxPixel: maxPixel, wholeFrame: wholeFrame) {
            try Self.previewOriginal(index: index, itemID: itemID)
        }
    }

    private static func previewOriginal(index: Int, itemID: String) throws -> Data {
        guard let data = renderThumbnail(index: index, kind: .photo, maxPixel: 2048) else {
            throw PreviewEngineError.unknownItem(itemID)
        }
        return data
    }

    // MARK: - Script

    // The backup of the sample library (`PreviewLibrary.letNewestWait`): its numbers, and when it goes on, a few photos in
    // each tick, the oldest first, to Cloud copy 1 faster than to Cloud copy 2. A pause of the user stops it.
    private func followLibraryBackup(goesOn: Bool) {
        let task = Task { [weak self, tickInterval] in
            var turn = 0
            while !Task.isCancelled, let self, let library {
                let waits = state.withLock { $0.status.uploadsPaused || $0.progress.pause != nil }
                var more = true
                if goesOn, !waits, turn > 0 {
                    let count = max(1, ((try? library.catalog.assetCount()) ?? 0) / 100)
                    let hot = (try? library.finishUploads(count * 2, to: "hot")) ?? false
                    let cold = (try? library.finishUploads(count, to: "cold")) ?? false
                    more = hot || cold
                }
                turn += 1
                if var progress = try? library.backupProgress(bytesPerSecond: waits ? 0 : 12_000_000) {
                    progress = state.withLock { state in
                        (progress.pause, progress.files) = (state.progress.pause, state.progress.files)
                        state.progress = progress
                        return progress
                    }
                    emit(.backupProgress(progress))
                }
                if !more {
                    let status = state.withLock { state in
                        state.status.health = .safe
                        state.progress = .idle
                        return state.status
                    }
                    emit(.statusChanged(status), .backupProgress(.idle))
                }
                guard goesOn, more else { return }
                try? await Task.sleep(for: tickInterval)
            }
        }
        state.withLock { $0.libraryBackup = task }
    }

    /// Files with an upload error, for the backup page.
    public func simulateStuckFiles(_ files: [FileBackupState]) {
        let progress = state.withLock { state in
            state.progress.files = files
            return state.progress
        }
        emit(.backupProgress(progress))
    }

    /// The engine needs the user.
    public func simulateAttention(_ message: String) {
        let status = state.withLock { state in
            state.status.health = .attention(message)
            return state.status
        }
        emit(.statusChanged(status))
    }

    /// Other backup places than the two clouds: none, one, or an external drive that is there or not.
    public func simulatePlaces(
        _ places: [DestinationSettings], health: Health, missingDrive: String? = nil, pendingUploads: Int = 0
    ) {
        let status = state.withLock { state in
            state.destinations = Dictionary(uniqueKeysWithValues: places.map { ($0.id, $0) })
            state.status.destinations = places.map { place in
                let away = place.volumeID != nil && missingDrive != nil
                return DestinationStatus(
                    id: place.id, kind: place.kind, reachable: away ? nil : true, verifiedBytes: 0,
                    missingDrive: away ? missingDrive : nil)
            }
            state.status.health = health
            state.status.pendingUploads = pendingUploads
            return state.status
        }
        emit(.statusChanged(status))
    }

    private static let backupTicks = 20

    private func runScript(cardID: String, items: [ReviewItem]) async {
        let importBytes = items.reduce(Int64(0)) { $0 + $1.byteSize }
        let tickSeconds = Double(tickInterval.components.seconds)
            + Double(tickInterval.components.attoseconds) / 1e18
        let perSecond = { (bytes: Int64) in tickSeconds > 0 ? Double(bytes) / tickSeconds : 0 }

        // Import: one file per tick, until a cancel.
        var copiedBytes: Int64 = 0
        var copied = 0
        for (index, item) in items.enumerated() {
            guard await tick() else { return }
            if state.withLock({ $0.cancelRequested }) { break }
            copiedBytes += item.byteSize
            copied = index + 1
            state.withLock { $0.copiedCount = index + 1 }
            emit(.importProgress(ImportProgress(
                cardID: cardID, copied: index + 1, total: items.count,
                bytesCopied: copiedBytes, bytesTotal: importBytes, currentFile: item.fileName
            )))
        }
        let cancelled = copied < items.count
        let items = Array(items.prefix(copied))
        let bytesTotal = copiedBytes
        let recounted = state.withLock { state -> CardSummary? in
            state.runningImportID = nil
            guard cancelled else { return nil }
            // Cancelled: only the copied files are imported; the others stay new on the card.
            state.keptPending = Set(items.map(\.id))
            for index in state.items.indices where state.keptPending.contains(state.items[index].id) {
                state.items[index].alreadyBackedUp = true
            }
            state.status.pendingUploads = items.count * 2
            return state.card.map { Self.recount($0, items: state.items) }.map { card in
                state.card = card
                return card
            }
        }
        emit(.importProgress(ImportProgress(
            cardID: cardID, copied: copied, total: copied, bytesCopied: copiedBytes, bytesTotal: copiedBytes,
            currentFile: nil, finished: true, cancelled: cancelled)))
        if let recounted, recounted.id == cardID { emit(.cardInserted(recounted)) }

        // Backup: the hot copy finishes in half the ticks, the cold copy in all of them.
        for step in 0...Self.backupTicks {
            if step > 0 { guard await tick() else { return } }
            let hot = min(1, Double(step) / Double(Self.backupTicks / 2))
            let cold = Double(step) / Double(Self.backupTicks)
            let progress = Self.progress(items: items, bytesTotal: bytesTotal, hot: hot, cold: cold, perSecond: perSecond)
            let current = state.withLock { state in
                // Keep a pause set by simulatePause(_:).
                state.progress = BackupProgress(
                    local: progress.local, hot: progress.hot, cold: progress.cold,
                    files: progress.files, pause: state.progress.pause
                )
                return state.progress
            }
            emit(.backupProgress(current))
        }

        let (status, card) = state.withLock { state -> (EngineStatus, CardSummary?) in
            state.keptVerified.formUnion(state.keptPending)
            for index in state.items.indices where state.keptPending.contains(state.items[index].id) {
                state.items[index].alreadyBackedUp = true
            }
            state.keptPending = []
            state.status.health = .safe
            state.status.pendingUploads = 0
            state.status.lastSnapshotAt = Date()
            for index in state.status.destinations.indices {
                state.status.destinations[index].verifiedBytes += bytesTotal
            }
            if let card = state.card {
                state.card = Self.recount(card, items: state.items)
            }
            state.importTask = nil
            return (state.status, state.card)
        }
        if let card { emit(.cardInserted(card)) }
        emit(.statusChanged(status), .assetsChanged)
    }

    /// The card's counts from its items.
    private static func recount(_ card: CardSummary, items: [ReviewItem]) -> CardSummary {
        var card = card
        let new = items.filter { !$0.alreadyBackedUp }
        card.newCount = new.count
        card.newBytes = new.reduce(0) { $0 + $1.byteSize }
        card.alreadyBackedUpCount = items.count - new.count
        return card
    }

    /// Sleeps one tick. Returns false when the script is cancelled.
    private func tick() async -> Bool {
        do {
            try await Task.sleep(for: tickInterval)
            return true
        } catch {
            return false
        }
    }

    private static func progress(
        items: [ReviewItem], bytesTotal: Int64, hot: Double, cold: Double,
        perSecond: (Int64) -> Double
    ) -> BackupProgress {
        let count = items.count
        func stage(_ fraction: Double, speedBytes: Int64) -> StageProgress {
            StageProgress(
                done: Int((Double(count) * fraction).rounded(.down)), total: count,
                bytesDone: Int64(Double(bytesTotal) * fraction), bytesTotal: bytesTotal,
                bytesPerSecond: fraction < 1 ? perSecond(speedBytes) : 0
            )
        }
        let perTick = count == 0 ? 0 : bytesTotal / Int64(backupTicks)
        // Files finish one after another: file i holds the part of the stage between i/n and (i+1)/n.
        func fileFraction(_ stage: Double, _ index: Int) -> Double {
            min(1, max(0, stage * Double(count) - Double(index)))
        }
        let files = items.enumerated().map { index, item in
            FileBackupState(
                assetID: assetID(forItemID: item.id), fileName: item.fileName, local: 1,
                hot: fileFraction(hot, index), cold: fileFraction(cold, index),
                // Like the engine: a note is an upload error.
                note: nil,
                // The preview has no real verification: a file counts as safe when both scripted copies end.
                fullyBackedUp: fileFraction(hot, index) >= 1 && fileFraction(cold, index) >= 1
            )
        }
        return BackupProgress(
            local: stage(1, speedBytes: 0), hot: stage(hot, speedBytes: perTick * 2),
            cold: stage(cold, speedBytes: perTick), files: files, pause: nil
        )
    }

    // MARK: - Pause and delete

    public func setUploadsPaused(_ paused: Bool) async throws {
        let (status, progress) = state.withLock { state in
            state.status.uploadsPaused = paused
            if paused {
                state.progress.pause = .userPaused
            } else if state.progress.pause == .userPaused {
                state.progress.pause = nil
            }
            return (state.status, state.progress)
        }
        emit(.statusChanged(status), .backupProgress(progress))
    }

    /// Without a library, the preview only remembers the ids.
    public func deleteAssets(ids: [Int64]) async throws {
        state.withLock { $0.deleted.formUnion(ids) }
        _ = try library?.catalog.markDeleted(ids: ids, now: Date())
        emit(.assetsChanged)
    }

    public func restoreAssets(ids: [Int64]) async throws {
        state.withLock { $0.deleted.subtract(ids) }
        _ = try library?.catalog.markRestored(ids: ids, now: Date())
        emit(.assetsChanged)
    }

    public func purgeDeleted(ids: [Int64]?) async throws -> PurgeResult {
        let purged = state.withLock { state -> Int in
            let taken = ids.map { Set($0).intersection(state.deleted) } ?? []
            state.deleted.subtract(taken)
            state.ovhReady += taken.count * 2
            return taken.count
        }
        if let library { _ = try library.purge(ids: ids) }
        emit(.assetsChanged)
        return PurgeResult(purged: purged)
    }

    public func ovhRemovalStatus() async -> OVHRemovalStatus {
        let ready = state.withLock { $0.ovhReady }
        return OVHRemovalStatus(ready: ready, waiting: 0, nextReadyDate: nil)
    }

    public func removeFromOVH(accessKeyID: String, secret: String) async throws -> OVHRemovalResult {
        guard !accessKeyID.isEmpty, !secret.isEmpty else {
            return OVHRemovalResult(removed: 0, stillLocked: 0, failed: 0, message: "Paste both keys.")
        }
        let removed = state.withLock { state -> Int in
            defer { state.ovhReady = 0 }
            return state.ovhReady
        }
        return OVHRemovalResult(removed: removed, stillLocked: 0, failed: 0, message: nil)
    }

    // MARK: - Fake card data

    static let baseDate = Date(timeIntervalSince1970: 1_797_750_720) // 2026-12-20 07:12 UTC

    /// Asset IDs in the preview are 1000 + the item number on the card.
    static func assetID(forItemID itemID: String) -> Int64 {
        let digits = itemID.filter(\.isNumber)
        return 1000 + (Int64(digits) ?? 0)
    }

    private static func makeItems() -> [ReviewItem] {
        (1...itemCount).map { number in
            let isVideo = number % 6 == 0
            let id = "item-\(number)"
            let stem = String(format: "P105%04d", number)
            return ReviewItem(
                id: id,
                fileName: stem + (isVideo ? ".MOV" : ".RW2"),
                kind: isVideo ? .video : .photo,
                captureDate: baseDate.addingTimeInterval(Double(number) * 97),
                byteSize: isVideo ? 350_000_000 + Int64(number) * 1_048_576 : 46_000_000 + Int64(number) * 13_791,
                alreadyBackedUp: number <= 4
            )
        }
    }

    /// Pictures for UI work: the JPEG files of the folder in `ROLL_DEV_CARD` (Debug), else none.
    private static let samplePictures: [URL] = {
        #if DEBUG
        guard let path = ProcessInfo.processInfo.environment["ROLL_DEV_CARD"] else { return [] }
        let files = try? FileManager.default.contentsOfDirectory(at: URL(filePath: path), includingPropertiesForKeys: nil)
        return (files ?? []).filter { $0.pathExtension.lowercased() == "jpg" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        #else
        return []
        #endif
    }()

    private static func samplePicture(index: Int, maxPixel: Int) -> Data? {
        guard !samplePictures.isEmpty,
              let source = CGImageSourceCreateWithURL(samplePictures[index % samplePictures.count] as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: max(1, min(maxPixel, 2048)),
              ] as CFDictionary)
        else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// A flat grey PNG whose shade depends on the item, so previews tell items apart.
    private static func renderThumbnail(index: Int, kind: MediaKind, maxPixel: Int) -> Data? {
        if let picture = samplePicture(index: index, maxPixel: maxPixel) { return picture }
        let long = max(1, min(maxPixel, 2048))
        let short = max(1, kind == .video ? long * 9 / 16 : long * 2 / 3)
        guard
            let context = CGContext(
                data: nil, width: long, height: short, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            )
        else { return nil }
        let shade = 0.15 + 0.7 * Double(index % 10) / 9
        context.setFillColor(gray: shade, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: long, height: short))
        guard let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}

// MARK: - Key guard

extension PreviewEngine {
    /// The preview engine has no backup: nothing is found, unless `simulateRecovery` says so.
    public func existingBackupKeys() async -> ExistingKeys { state.withLock { $0.answers.existing } }

    public func restoreKeys(passphrase: String, recoveryIdentity: String, allowUnverifiedRecovery: Bool) async throws {}
}

// MARK: - Faces

extension PreviewEngine {
    /// Every preview photo is scanned.
    public func faceScanProgress() async -> FaceScanProgress {
        FaceScanProgress(done: Self.itemCount, total: Self.itemCount, modelReady: true, message: nil)
    }

    public func mergePeople(_ ids: [Int64], into target: Int64) async throws {
        state.withLock { state in
            for id in ids where id != target {
                if state.personNames[target] == nil { state.personNames[target] = state.personNames[id] }
                state.personNames[id] = nil
            }
        }
        try library?.catalog.mergePeople(ids, into: target)
        emit(.assetsChanged)
    }

    public func setPersonHidden(id: Int64, hidden: Bool) async throws {
        try library?.catalog.setPersonHidden(id: id, hidden: hidden)
        emit(.assetsChanged)
    }

    /// A flat grey JPEG in the temporary folder.
    public func faceCropURL(faceID: Int64) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "RollPreview/faces/\(faceID).jpg")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let png = Self.renderThumbnail(index: Int(faceID), kind: .photo, maxPixel: 256),
              let source = CGImageSourceCreateWithData(png as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw PreviewEngineError.unknownItem("face \(faceID)") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw PreviewEngineError.unknownItem("face \(faceID)") }
        return url
    }
}

// MARK: - Favourites and AI edits

extension PreviewEngine {
    public func setFavourite(assetIDs: [Int64], isFavourite: Bool) async throws {
        _ = try library?.catalog.setFavourite(ids: assetIDs, isFavourite: isFavourite)
        emit(.assetsChanged)
    }

    /// Without a library there is no place for the picture: the call fails as it does for a photo that is not there.
    public func addAIEdit(sourceID: Int64, imageFile: URL, prompt: String) async throws -> Int64 {
        guard let library else { throw PreviewEngineError.unknownItem("photo \(sourceID)") }
        let id = try await library.addAIEdit(sourceID: sourceID, imageFile: imageFile, prompt: prompt)
        emit(.assetsChanged)
        return id
    }

    public func releaseAIEdits(ids: [Int64]) async throws {
        _ = try library?.catalog.releaseAIEdits(ids: ids)
    }
}

// MARK: - Import cancel and drag-in

extension PreviewEngine {
    /// Stops the scripted import after the file it is on; the copied files back up, the others stay new.
    public func cancelImport(importID: String) async throws {
        let task = state.withLock { state -> Task<Void, Never>? in
            guard state.runningImportID == importID else { return nil }
            state.cancelRequested = true
            return state.importTask
        }
        // Returns once the copy part of the script has stopped (the backup part goes on).
        while let task, state.withLock({ $0.runningImportID == importID && $0.importTask == task }) {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    /// Lists the dropped files (headers only; nothing is copied) and runs the scripted import and backup for the
    /// photos and videos among them.
    public func startFileImport(urls: [URL]) async throws -> String {
        let found = DroppedFiles.collect(urls)
        guard !found.files.isEmpty else {
            if found.unreadable > 0 { throw EngineError.unreadableDrop(found.unreadable) }
            throw EngineError.noSupportedFiles(found.unsupported)
        }
        let id = "files-" + UUID().uuidString.lowercased()
        let items = found.files.map { file in
            ReviewItem(
                id: id + "/" + file.relativePath, fileName: file.url.lastPathComponent, kind: file.kind,
                captureDate: file.captureDate, byteSize: file.byteSize, alreadyBackedUp: false)
        }
        try state.withLock { state in
            guard state.importTask == nil else { throw PreviewEngineError.importInProgress }
            state.fileImportIDs.insert(id)
            state.keptPending = Set(items.map(\.id))
            state.keptVerified = []
            state.copiedCount = 0
            state.status.health = .backingUp
            state.status.pendingUploads = items.count * 2
            state.runningImportID = id
            state.cancelRequested = false
            let status = state.status
            state.importTask = Task { [weak self] in
                self?.emit(.statusChanged(status))
                await self?.runScript(cardID: id, items: items)
            }
        }
        return id
    }
}

// MARK: - Recovery

/// A scripted recovery: every key opens the same sample library, and its photos come back within 20 seconds.
extension PreviewEngine {
    private static let recoveredPhotos = 412

    public func findLibrary(key: RecoveryKey) async throws -> FoundLibrary {
        try Self.check(key)
        try await answerLater(after: 4)
        let now = Date()
        func copy(_ id: String, daysAgo: Double, photos: Int, note: String?, isSuggested: Bool) -> LibraryCopy {
            LibraryCopy(
                id: id, date: now.addingTimeInterval(-daysAgo * 86_400 - 3_600), macName: "MacBook Pro", photos: photos,
                videos: 12, collections: 3, edits: 13, people: 5, addedLater: isSuggested ? 2 : 0, isSuggested: isSuggested,
                note: note)
        }
        if state.withLock({ $0.answers.hasNoCopy }) {
            return FoundLibrary(id: "preview", macName: "MacBook Pro", copies: [
                LibraryCopy(
                    id: LibraryCopy.detailsOnlyID, date: now, macName: nil, photos: 0, videos: 0, collections: 0, edits: 0, people: 0,
                    addedLater: Self.recoveredPhotos, isSuggested: true, note: LibraryFinder.detailsOnlyNote),
            ], needsBothKeys: false)
        }
        let late = "Photos that you deleted for good after this day can come back."
        return FoundLibrary(id: "preview", macName: "MacBook Pro", copies: [
            copy("newest", daysAgo: 0, photos: 398, note: nil, isSuggested: true),
            copy("before", daysAgo: 1, photos: 396, note: late, isSuggested: false),
            copy("older", daysAgo: 4, photos: 350, note: late, isSuggested: false),
        ], needsBothKeys: false)
    }

    public func recoverLibrary(foundID: String, copyID: String) async throws {
        guard foundID == "preview" else { throw EngineError.findAgain }
        try await answerLater(after: 8)
        state.withLock { state in
            state.recoveredAt = Date()
            state.hasKeys = true
            if state.status.health != .backingUp { state.status.health = .safe }
        }
        emit(.assetsChanged)
        emit(.recoveryChanged)
    }

    public func recoveryStatus() async -> RecoveryStatus {
        if let status = state.withLock({ $0.answers.status }) { return status }
        guard let start = state.withLock({ $0.recoveredAt }) else { return .idle }
        let done = Int(Double(Self.recoveredPhotos) * min(1, Date().timeIntervalSince(start) / 20))
        let waiting = [
            WaitingPhoto(assetID: 1, name: "P1055415.RW2", date: start.addingTimeInterval(-86_400), reason: .neverUploaded),
        ]
        guard done < Self.recoveredPhotos else { return RecoveryStatus(phase: .idle, waiting: waiting) }
        return RecoveryStatus(phase: .fillingIn(done: done, total: Self.recoveredPhotos), waiting: waiting)
    }

    public func testRecovery(key: RecoveryKey) async throws -> RecoveryTestResult {
        try Self.check(key)
        try await answerLater(after: 8)
        let kind: RecoveryKeyKind = switch key {
        case .passphrase: .passphrase
        case .paperKey: .paperKey
        case .both: .both
        }
        let isOld = kind == .paperKey ? nil : state.withLock { $0.answers.isOldPassphrase }
        let result = RecoveryTestResult(
            ok: true, date: Date(), photosInCatalog: Self.recoveredPhotos,
            photosFound: ["hot": Self.recoveredPhotos, "cold": Self.recoveredPhotos], filesChecked: 6, keyKind: kind, problems: [],
            usedOldPassphrase: isOld)
        if isOld != true { state.withLock { ($0.keys.lastTest, $0.keys.testReason) = (result, nil) } }
        emit(.recoveryChanged)
        return result
    }

    public func keysStatus() async -> KeysStatus { state.withLock { $0.keys } }

    public func changePassphrase(_ new: String) async throws {
        try Self.check(.passphrase(new))
        state.withLock {
            $0.keys.passphraseInBackup = $0.answers.savesPassphrase
            if $0.answers.savesPassphrase { $0.keys.passphraseSetAt = Date() }
            $0.keys.newPassphraseSince = $0.answers.savesPassphrase ? nil : Date()
            let opens = $0.answers.savesPassphrase ? nil : true
            ($0.keys.oldPassphraseInBackup, $0.keys.paperKeyInBackup) = (opens, opens)
            ($0.keys.placesWithoutPassphrase, $0.keys.keysOpenEveryPlace) = (nil, $0.answers.savesPassphrase)
            if $0.keys.lastTest?.ok == true { $0.keys.testReason = .passphraseChanged }
        }
        emit(.recoveryChanged)
    }

    /// Every text that looks like a paper key is right.
    public func checkPaperKey(_ text: String) async throws -> PaperKeyCheck {
        guard RecoveryKey.paperKey(in: text) != nil, state.withLock({ $0.answers.paperKeyIsRight }) else {
            return PaperKeyCheck(isRight: false)
        }
        if let failure = state.withLock({ $0.answers.failure }) { throw failure }
        let places = state.withLock { state in
            state.keys.paperKeyCheckedAt = Date()
            return state.destinations.values.map(\.placeName).sorted()
        }
        emit(.recoveryChanged)
        return PaperKeyCheck(isRight: true, places: places)
    }

    public func takeOverLibrary(withoutNewerWork: Bool) async throws {
        do {
            try await answerLater(after: 8)
        } catch EngineError.newerWorkOutOfReach where withoutNewerWork {}
        state.withLock { state in
            state.keys.activeMac = .init(isThisMac: true, name: "This Mac")
            (state.keys.activeSince, state.keys.movedFromAnotherMac, state.keys.otherMacHasNewerWork) = (nil, false, nil)
        }
        emit(.recoveryChanged)
    }

    public func backUpLibraryDataNow() async throws { try await Task.sleep(for: tickInterval * 4) }

    /// Other keys, another active Mac, or a recovery at some point, for pictures and tests.
    public func simulateRecovery(_ change: (inout PreviewRecovery) -> Void) {
        let status = state.withLock { state in
            var answers = state.answers
            (answers.keys, answers.hasKeys) = (state.keys, state.hasKeys)
            change(&answers)
            (state.keys, state.hasKeys, state.answers) = (answers.keys, answers.hasKeys, answers)
            return state.status
        }
        emit(.recoveryChanged, .statusChanged(status))
    }

    private func answerLater(after ticks: Int) async throws {
        let (waits, failure) = state.withLock { ($0.answers.waits, $0.answers.failure) }
        try await Task.sleep(for: waits ? .seconds(86_400) : tickInterval * ticks)
        if let failure { throw failure }
    }

    private static func check(_ key: RecoveryKey) throws {
        if case .passphrase(let text) = key, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw PreviewEngineError.emptyPassphrase
        }
    }
}

// MARK: - Sharing

extension PreviewEngine {
    /// Sets what the app shows about links (screenshots and tests).
    public func setSharing(
        storage: ShareStorageSettings?, shares: [ShareSummary], tooLarge: [String] = [], testProblem: String? = nil,
        hasOnlyTooLarge: Bool = false, isSilent: Bool = false
    ) {
        state.withLock {
            ($0.shareStorage, $0.shares, $0.tooLarge, $0.shareTestProblem) = (storage, shares, tooLarge, testProblem)
            ($0.hasOnlyTooLarge, $0.isSilentAboutShares) = (hasOnlyTooLarge, isSilent)
        }
        emit(.sharesChanged)
    }

    public func shares() async throws -> [ShareSummary] {
        try state.withLock { state in
            guard !state.isSilentAboutShares else { throw XPCEngineError.timedOut("shares") }
            return state.shares
        }
    }

    public func sharePreview(collection: String) async throws -> SharePlan {
        guard !state.withLock({ $0.isSilentAboutShares }) else { throw XPCEngineError.timedOut("sharePreview") }
        guard let album = try library?.catalog.albumForSharing(name: collection), !album.items.isEmpty
        else { throw EngineError.nothingToShare(collection) }
        var plan = await ShareContent.plan(album.name, album.items)
        let (tooLarge, isAll) = state.withLock { ($0.tooLarge, $0.hasOnlyTooLarge) }
        plan.leftOut += tooLarge
        if isAll { (plan.photos, plan.videos, plan.rawFiles, plan.bytes, plan.rawBytes) = (0, 0, 0, 0, 0) }
        return plan
    }

    public func createShare(collection: String, password: String?, allowsRAW: Bool) async throws -> ShareSummary {
        guard state.withLock({ $0.shareStorage?.isTested == true }) else { throw EngineError.shareStorageMissing }
        let plan = try await sharePreview(collection: collection)
        let share = Self.previewShare(
            collection, state: .preparing(done: 0, total: plan.photos + plan.videos), hasPassword: password != nil,
            allowsRAW: allowsRAW, leftOut: plan.leftOut, rawFiles: allowsRAW ? plan.rawFiles : 0)
        state.withLock { $0.shares.append(share) }
        runUpload(share.id, total: plan.photos + plan.videos)
        return share
    }

    public func updateShare(id: String) async throws {
        let share = state.withLock { state in state.shares.first { $0.id == id } }
        guard let share else { throw EngineError.unknownShare }
        let plan = try await sharePreview(collection: share.collection ?? "")
        change(id) { $0.changesSince = 0 }
        runUpload(id, total: plan.photos + plan.videos)
    }

    public func stopShare(id: String) async throws {
        change(id) { $0.state = .stopping }
        Task {
            try? await Task.sleep(for: tickInterval * 6)
            state.withLock { $0.shares.removeAll { $0.id == id } }
            emit(.sharesChanged)
        }
    }

    public func shareStorage() async -> ShareStorageSettings? { state.withLock { $0.shareStorage } }

    public func testShareStorage(_ settings: ShareStorageSettings, secret: String?) async throws -> DestinationTestResult {
        var settings = try SharePlace.checked(settings)
        settings.isTested = true
        try? await Task.sleep(for: tickInterval * 4)
        let problem = state.withLock { state in
            if state.shareTestProblem == nil { state.shareStorage = settings }
            return state.shareTestProblem
        }
        emit(.sharesChanged)
        return DestinationTestResult(ok: problem == nil, message: problem ?? "Sharing works.")
    }

    public func forgetShare(id: String) async throws {
        state.withLock { $0.shares.removeAll { $0.id == id } }
        emit(.sharesChanged)
    }

    public func retryShareVideos(id: String) async throws {
        let videos = state.withLock { state in state.shares.first { $0.id == id }?.interrupted?.count ?? 0 }
        guard videos > 0 else { return }
        change(id) { $0.interrupted = nil }
        runUpload(id, total: videos)
    }

    /// A link that opens nothing.
    public static func previewShare(
        _ collection: String, state: ShareSummary.State, hasPassword: Bool = false, allowsRAW: Bool = true,
        changesSince: Int = 0, leftOut: [String] = [], isOpen: Bool = false, problem: String? = nil,
        waits: ShareWait? = nil, rawFiles: Int? = nil, bucket: ShareBucket? = nil, mayBeOpen: Bool = false,
        interrupted: [String]? = nil
    ) -> ShareSummary {
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return ShareSummary(
            id: id, collection: collection, title: collection,
            url: URL(string: "https://photos.example.com/s/\(id)/index.html#preview")!, hasPassword: hasPassword,
            allowsRAW: allowsRAW, state: state, changesSince: changesSince, leftOut: leftOut, isOpen: isOpen, problem: problem,
            waits: waits, bucket: bucket, rawFiles: rawFiles, mayBeOpen: mayBeOpen, interrupted: interrupted)
    }

    private func change(_ id: String, _ body: (inout ShareSummary) -> Void) {
        state.withLock { state in
            guard let index = state.shares.firstIndex(where: { $0.id == id }) else { return }
            body(&state.shares[index])
        }
        emit(.sharesChanged)
    }

    private func runUpload(_ id: String, total: Int) {
        Task {
            for done in 0...max(0, total) {
                guard state.withLock({ state in state.shares.contains { $0.id == id && $0.state != .stopping } }) else { return }
                change(id) { $0.state = done < total ? .preparing(done: done, total: total) : .ready }
                try? await Task.sleep(for: tickInterval)
            }
            change(id) { $0.isOpen = true }
        }
    }
}

// MARK: - The places of a recovery

extension PreviewEngine {
    /// Every place works, and the preview trusts the key of every server.
    public func connectBackupPlace(_ d: DestinationSettings, secret: String?) async throws -> DestinationTestResult {
        var settings = d
        if d.kind == .sftp { settings.hostKey = d.hostKey ?? Self.previewHostKey }
        try await saveDestination(settings, secret: secret)
        return try await testDestination(id: d.id)
    }

    public func removeBackupPlace(id: String) async throws {
        let status = state.withLock { state in
            state.destinations[id] = nil
            state.status.destinations.removeAll { $0.id == id }
            return state.status
        }
        emit(.statusChanged(status))
    }
}

// MARK: - Recovery script

/// What the preview engine answers about the keys and a recovery (`PreviewEngine.simulateRecovery`).
public struct PreviewRecovery: Sendable {
    public var hasKeys = true
    public var keys = KeysStatus(activeMac: .init(isThisMac: true, name: nil))
    /// What the saved places hold of a backup's keys.
    public var existing = ExistingKeys(found: [], unreachable: [])
    /// Nil: the script says how far the recovery is.
    public var status: RecoveryStatus?
    /// What the search, the recovery, the test, the check of the right paper key and "Use this Mac again" throw.
    public var failure: EngineError?
    /// They never answer.
    public var waits = false
    /// What the check of a complete paper key says.
    public var paperKeyIsRight = true
    /// The library comes from the details files of its photos.
    public var hasNoCopy = false
    /// The passphrase of a test is the one from before the last change.
    public var isOldPassphrase = false
    /// A new passphrase is in the backup at once.
    public var savesPassphrase = true
}

// MARK: - Space

extension PreviewEngine {
    /// `ROLL_DEV_SPACE`: nothing keeps all originals, `limit` has a limit that works, `blocked` one that waits for the
    /// recovery test, `problems` has everything that can go wrong, and `full` keeps all originals on a disk without space.
    static func exampleSpace(_ name: String?) -> SpaceStatus {
        var space = SpaceStatus(
            usedBytes: 212_400_000_000, originalsHere: 8_412, editingCopiesReady: 7_903, editingCopiesTotal: 8_240,
            originalsWithoutCopy: 31, copiesBytes: 7_600_000_000)
        guard let name else { return space }
        guard name != "full" else {
            space.originalsOnlyInBackup = 1_240
            space.copiesWait = SpaceBlock.lowSpace(gigabytes: 20).message
            return space
        }
        space.usedBytes = 49_200_000_000
        space.limitBytes = 50_000_000_000
        space.originalsHere = 1_903
        space.originalsOnlyInBackup = 6_509
        space.editingCopiesReady = 8_240
        space.copiesBytes = 7_900_000_000
        if name == "blocked" || name == "problems" {
            space.usedBytes = 112_800_000_000
            space.originalsHere = 4_466
            space.originalsOnlyInBackup = 3_946
            space.blockedReason = RecoveryTestReason.neverTested.message
        }
        if name == "problems" {
            space.blockedReason = SpaceBlock.noAnswer(place: "Hetzner").message
            space.failedVideos = 2
            space.failedPhotos = 1
            space.damagedOriginals = ["P1055415.RW2"]
        }
        return space
    }

    /// "Keys" and "Space on this Mac" say the same about the recovery test.
    public func spaceStatus() async throws -> SpaceStatus {
        state.withLock { state in
            var space = state.space
            if space.blockedReason == RecoveryTestReason.neverTested.message, state.keys.lastTest != nil {
                space.blockedReason = state.keys.testReason?.message
            }
            return space
        }
    }

    public func previewOriginalsLimit(_ bytes: Int64) async throws -> SpacePreview {
        let space = try await spaceStatus(), reason = state.withLock { $0.keys.testReason }
        let over = max(0, space.usedBytes - bytes)
        let block: SpaceBlock? = space.blockedReason == nil ? nil : .recoveryTest(reason ?? .neverTested)
        guard over > 0, space.usedBytes > 0 else { return SpacePreview(block: block) }
        let leaving = Int(Double(space.originalsHere) * Double(over) / Double(space.usedBytes))
        // The videos have no small copy before there is a limit.
        let videos = space.limitBytes == nil ? leaving / 20 : 0, videoBytes = videos > 0 ? over / 5 : 0
        return SpacePreview(
            leaving: leaving - videos, leavingBytes: over - videoBytes, afterCopies: videos, afterCopiesBytes: videoBytes, block: block,
            copiesBlock: videos > 0 && space.copiesWait != nil ? .lowSpace(gigabytes: 20) : nil)
    }

    public func setOriginalsLimit(_ bytes: Int64?) async throws {
        state.withLock { $0.space.limitBytes = bytes }
        emit(.spaceChanged)
        guard let bytes else { return }
        // They leave over a few seconds.
        Task { [weak self, tickInterval] in
            for _ in 0..<8 {
                try? await Task.sleep(for: tickInterval * 2)
                guard let self, let preview = try? await previewOriginalsLimit(bytes), preview.all > 0,
                      state.withLock({ $0.space.limitBytes }) == bytes
                else { return }
                state.withLock { state in
                    let share = max(1, preview.all / 3)
                    state.space.originalsHere -= share
                    state.space.originalsOnlyInBackup += share
                    state.space.usedBytes -= max(1, preview.allBytes / 3)
                }
                emit(.spaceChanged)
            }
        }
    }

    public func editSourceURL(assetID: Int64) async throws -> EditSource {
        guard Self.away != nil, !state.withLock({ $0.broughtBack.contains(assetID) }), let original = Self.devOriginal(assetID) else {
            return .original(try await originalURL(assetID: assetID))
        }
        guard try library?.catalog.asset(id: assetID)?.kind != .video else { return .editingCopy(original) }
        let copy = FileManager.default.temporaryDirectory.appending(path: "RollPreview/copies/\(original.lastPathComponent).heic")
        if !FileManager.default.fileExists(atPath: copy.path) {
            try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await Task.detached {
                try EditingCopy.write(from: original, contentHash: try sha256Uncached(of: original).0, to: copy)
            }.value
        }
        return .editingCopy(copy)
    }

    public func noteUse(assetIDs: [Int64]) async {}

    public func retrySmallCopies() async throws {
        state.withLock { ($0.space.failedVideos, $0.space.failedPhotos) = (0, 0) }
        emit(.spaceChanged)
    }

    /// `ROLL_DEV_AWAY` (Debug): every original is only in the backup. `1` downloads one in three seconds, `slow` in ten
    /// minutes, and with `offline` no place answers.
    static var away: String? {
        #if DEBUG
        ProcessInfo.processInfo.environment["ROLL_DEV_AWAY"]
        #else
        nil
        #endif
    }

    private func bringBack(_ assetID: Int64) async throws {
        guard let away = Self.away, !state.withLock({ $0.broughtBack.contains(assetID) }) else { return }
        guard away != "offline" else { throw EngineError.originalOutOfReach }
        try await Task.sleep(for: away == "slow" ? .seconds(600) : .seconds(3))
        state.withLock { _ = $0.broughtBack.insert(assetID) }
        if let original = Self.devOriginal(assetID), let asset = try? library?.catalog.asset(id: assetID) {
            try? library?.catalog.originalCameBack(assetID: assetID, contentHash: asset.contentHash, path: original.path)
        }
        emit(.assetsChanged)
    }

    // MARK: - Empty card

    public func emptyCard(cardID: String, notInAlbum: Int, mark: Int) async throws -> CleanResult {
        guard let status = await importStatus(cardID: cardID), let only = status.notInAlbum else {
            throw PreviewEngineError.unknownCard(cardID)
        }
        let (result, card) = try state.withLock { state -> (CleanResult, CardSummary) in
            guard var card = state.card, card.id == cardID else { throw PreviewEngineError.unknownCard(cardID) }
            guard state.importTask == nil else { throw PreviewEngineError.importInProgress }
            guard only <= notInAlbum else { throw EngineError.moreFilesOnlyOnCard(only) }
            guard only == notInAlbum, mark == status.notInAlbumMark else { throw EngineError.otherFilesOnlyOnCard }
            let stays = BackupRule.bothCopiesConfigured(Array(state.destinations.keys))
                ? state.keptPending : Set(state.items.filter(\.alreadyBackedUp).map(\.id)).union(state.keptPending)
            let before = state.items.count
            state.items.removeAll { !stays.contains($0.id) }
            state.keptVerified = []
            state.skipped = []
            (card.newCount, card.newBytes) = (0, 0)
            card.alreadyBackedUpCount = state.items.count
            state.card = card
            return (
                CleanResult(
                    deleted: before - state.items.count, refused: state.items.count, skippedNotKept: 0, deletedNotInAlbum: only),
                card)
        }
        emit(.cardInserted(card))
        return result
    }
}

// MARK: - Presets

extension PreviewEngine {
    public func savePresets(_ presets: [Preset]) async throws {
        try library?.catalog.savePresets(presets)
        emit(.assetsChanged)
    }

    public func deletePresets(ids: [UUID]) async throws {
        try library?.catalog.deletePresets(ids: ids)
        emit(.assetsChanged)
    }
}

// MARK: - Groups, location and many edits

extension PreviewEngine {
    public func groupPhotos(ids: [Int64]) async throws {
        try library?.catalog.groupPhotos(ids: ids)
        emit(.assetsChanged)
    }

    public func takeOutOfGroup(ids: [Int64]) async throws {
        try library?.catalog.takeOutOfGroup(ids: ids)
        emit(.assetsChanged)
    }

    public func putOnTop(assetID: Int64) async throws {
        try library?.catalog.putOnTop(assetID: assetID)
        emit(.assetsChanged)
    }

    public func setLocation(assetIDs: [Int64], place: String?) async throws {
        try library?.catalog.setLocation(assetIDs: assetIDs, place: place)
        emit(.assetsChanged)
    }

    public func saveEdits(_ edits: [SavedEdit]) async throws {
        for edit in edits { try await saveEdit(assetID: edit.assetID, recipe: edit.recipe) }
    }
}
