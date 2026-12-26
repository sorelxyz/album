import Foundation
import RollCore
import RollEngine

/// The engine when the real one cannot start (an unreadable config, a catalog that does not open,
/// a full disk, a helper that stays registered). It shows nothing as safe and does nothing: the
/// status is "attention" with the reason, there are no cards, no card status and no progress, and
/// every call that acts throws. It never shows fake data.
final class UnavailableEngine: RollEngineAPI {
    struct Failure: Error, LocalizedError {
        var reason: String
        var errorDescription: String? { reason }
    }

    let reason: String
    let catalogPath: URL

    init(reason: String, catalogPath: URL = EngineConfig.defaultCatalogPath) {
        self.reason = reason
        self.catalogPath = catalogPath
    }

    func events() -> AsyncStream<EngineEvent> { AsyncStream { _ in } }
    func status() async -> EngineStatus {
        EngineStatus(health: .attention(reason), pendingUploads: 0, lastSnapshotAt: nil, destinations: [])
    }
    func cards() async -> [CardSummary] { [] }
    func backupProgress() async -> BackupProgress { .idle }
    func importStatus(cardID: String) async -> CardImportStatus? { nil }
    /// Nothing is known: no keys, no destinations. The first run stays closed because the engine failed
    /// (`AppEnvironment.mayShowFirstRun`), and the settings show the reason instead of the forms.
    func setupState() async -> SetupState { SetupState(hasKeys: false, destinations: []) }

    func reviewItems(cardID: String) async throws -> [ReviewItem] { throw Failure(reason: reason) }
    func reviewThumbnail(cardID: String, itemID: String, maxPixel: Int) async throws -> Data? { throw Failure(reason: reason) }
    func startImport(cardID: String, decisions: [ReviewDecision]) async throws { throw Failure(reason: reason) }
    func cleanCard(cardID: String, includeOlderBackedUp: Bool) async throws -> CleanResult { throw Failure(reason: reason) }
    func ejectCard(cardID: String) async throws { throw Failure(reason: reason) }
    func addToCollection(assetIDs: [Int64], name: String) async throws { throw Failure(reason: reason) }
    func removeFromCollection(assetIDs: [Int64], name: String, deletingIfEmpty: Bool) async throws {
        throw Failure(reason: reason)
    }
    func renamePerson(id: Int64, name: String) async throws { throw Failure(reason: reason) }
    func originalURL(assetID: Int64) async throws -> URL { throw Failure(reason: reason) }
    func setupKeys(passphrase: String) async throws -> RecoveryKit { throw Failure(reason: reason) }
    func confirmRecoveryKey(recoveryRecipient: String) async throws { throw Failure(reason: reason) }
    func saveDestination(_ d: DestinationSettings, secret: String?, anyway: Bool) async throws { throw Failure(reason: reason) }
    func testDestination(id: String) async throws -> DestinationTestResult { throw Failure(reason: reason) }

    // MARK: - Key guard
    func existingBackupKeys() async -> ExistingKeys { ExistingKeys(found: [], unreachable: []) }
    func restoreKeys(passphrase: String, recoveryIdentity: String, allowUnverifiedRecovery: Bool) async throws { throw Failure(reason: reason) }
}

// MARK: - Edits

extension UnavailableEngine {
    func edit(assetID: Int64) async throws -> EditRecipe? { throw Failure(reason: reason) }
    func saveEdit(assetID: Int64, recipe: EditRecipe) async throws { throw Failure(reason: reason) }
    func revertEdit(assetID: Int64) async throws { throw Failure(reason: reason) }

    // MARK: - Edits in the import review
    func reviewRecipe(cardID: String, itemID: String) async throws -> EditRecipe? { throw Failure(reason: reason) }
    func saveReviewRecipe(cardID: String, itemID: String, recipe: EditRecipe) async throws { throw Failure(reason: reason) }
    func reviewEditSource(cardID: String, itemID: String) async throws -> EditSourceInfo { throw Failure(reason: reason) }
    func renderReviewItem(
        cardID: String, itemID: String, recipe: EditRecipe, maxPixel: Int, wholeFrame: Bool
    ) async throws -> Data { throw Failure(reason: reason) }

    // MARK: - Pause and delete
    func setUploadsPaused(_ paused: Bool) async throws { throw Failure(reason: reason) }
    func deleteAssets(ids: [Int64]) async throws { throw Failure(reason: reason) }
    func restoreAssets(ids: [Int64]) async throws { throw Failure(reason: reason) }
    func purgeDeleted(ids: [Int64]?) async throws -> PurgeResult { throw Failure(reason: reason) }
    func ovhRemovalStatus() async -> OVHRemovalStatus { .none }
    func removeFromOVH(accessKeyID: String, secret: String) async throws -> OVHRemovalResult { throw Failure(reason: reason) }
}

// MARK: - Faces

extension UnavailableEngine {
    func faceScanProgress() async -> FaceScanProgress {
        FaceScanProgress(done: 0, total: 0, modelReady: false, message: nil)
    }
    func mergePeople(_ ids: [Int64], into target: Int64) async throws { throw Failure(reason: reason) }
    func setPersonHidden(id: Int64, hidden: Bool) async throws { throw Failure(reason: reason) }
    func faceCropURL(faceID: Int64) async throws -> URL { throw Failure(reason: reason) }
}

// MARK: - Favourites and AI edits

extension UnavailableEngine {
    func setFavourite(assetIDs: [Int64], isFavourite: Bool) async throws { throw Failure(reason: reason) }
    func addAIEdit(sourceID: Int64, imageFile: URL, prompt: String) async throws -> Int64 { throw Failure(reason: reason) }
    func releaseAIEdits(ids: [Int64]) async throws { throw Failure(reason: reason) }
}

// MARK: - Recovery

extension UnavailableEngine {
    func findLibrary(key: RecoveryKey) async throws -> FoundLibrary { throw Failure(reason: reason) }
    func recoverLibrary(foundID: String, copyID: String) async throws { throw Failure(reason: reason) }
    func recoveryStatus() async -> RecoveryStatus { .idle }
    func testRecovery(key: RecoveryKey) async throws -> RecoveryTestResult { throw Failure(reason: reason) }
    func keysStatus() async -> KeysStatus { KeysStatus(activeMac: .init(isThisMac: true, name: nil)) }
    func changePassphrase(_ new: String) async throws { throw Failure(reason: reason) }
    func checkPaperKey(_ text: String) async throws -> PaperKeyCheck { throw Failure(reason: reason) }
    func takeOverLibrary(withoutNewerWork: Bool) async throws { throw Failure(reason: reason) }
    func backUpLibraryDataNow() async throws { throw Failure(reason: reason) }
}

// MARK: - Space

extension UnavailableEngine {
    func spaceStatus() async throws -> SpaceStatus { throw Failure(reason: reason) }
    func setOriginalsLimit(_ bytes: Int64?) async throws { throw Failure(reason: reason) }
    func previewOriginalsLimit(_ bytes: Int64) async throws -> SpacePreview { throw Failure(reason: reason) }
    func editSourceURL(assetID: Int64) async throws -> EditSource { throw Failure(reason: reason) }
    func noteUse(assetIDs: [Int64]) async {}
    func retrySmallCopies() async throws { throw Failure(reason: reason) }
}

// MARK: - Groups, location and many edits

extension UnavailableEngine {
    func groupPhotos(ids: [Int64]) async throws { throw Failure(reason: reason) }
    func takeOutOfGroup(ids: [Int64]) async throws { throw Failure(reason: reason) }
    func putOnTop(assetID: Int64) async throws { throw Failure(reason: reason) }
    func setLocation(assetIDs: [Int64], place: String?) async throws { throw Failure(reason: reason) }
    func saveEdits(_ edits: [SavedEdit]) async throws { throw Failure(reason: reason) }
}

// MARK: - Empty card

extension UnavailableEngine {
    func emptyCard(cardID: String, notInAlbum: Int, mark: Int) async throws -> CleanResult { throw Failure(reason: reason) }
}

// MARK: - Import cancel and drag-in

extension UnavailableEngine {
    func cancelImport(importID: String) async throws { throw Failure(reason: reason) }
    func startFileImport(urls: [URL]) async throws -> String { throw Failure(reason: reason) }
}

// MARK: - Sharing

extension UnavailableEngine {
    func shares() async throws -> [ShareSummary] { throw Failure(reason: reason) }
    func sharePreview(collection: String) async throws -> SharePlan { throw Failure(reason: reason) }
    func createShare(collection: String, password: String?, allowsRAW: Bool) async throws -> ShareSummary {
        throw Failure(reason: reason)
    }
    func updateShare(id: String) async throws { throw Failure(reason: reason) }
    func stopShare(id: String) async throws { throw Failure(reason: reason) }
    func shareStorage() async throws -> ShareStorageSettings? { throw Failure(reason: reason) }
    func testShareStorage(_ settings: ShareStorageSettings, secret: String?) async throws -> DestinationTestResult {
        throw Failure(reason: reason)
    }
    func forgetShare(id: String) async throws { throw Failure(reason: reason) }
    func retryShareVideos(id: String) async throws { throw Failure(reason: reason) }

    // MARK: - The places of a recovery
    func connectBackupPlace(_ d: DestinationSettings, secret: String?) async throws -> DestinationTestResult { throw Failure(reason: reason) }
    func removeBackupPlace(id: String) async throws { throw Failure(reason: reason) }
}

// MARK: - Presets

extension UnavailableEngine {
    func savePresets(_ presets: [Preset]) async throws { throw Failure(reason: reason) }
    func deletePresets(ids: [UUID]) async throws { throw Failure(reason: reason) }
}
