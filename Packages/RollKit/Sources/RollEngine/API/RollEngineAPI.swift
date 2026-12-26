import Foundation
import RollCore

/// The contract between the app and the engine.
///
/// The engine can run in-process, behind XPC in `RollHelper`, or as the in-memory
/// `PreviewEngine`. The UI only talks to this protocol. The UI reads the catalog
/// directly, read-only, from `catalogPath` (through `Catalog.openReadOnly`).
public protocol RollEngineAPI: AnyObject, Sendable {
    /// A new stream of engine events. Each call returns an independent stream.
    func events() -> AsyncStream<EngineEvent>

    func status() async -> EngineStatus

    /// Camera cards that are mounted now.
    func cards() async -> [CardSummary]

    /// The files on a card, for the import review.
    func reviewItems(cardID: String) async throws -> [ReviewItem]

    /// Encoded image data (JPEG or PNG) for a card item, at most `maxPixel` on the long side.
    func reviewThumbnail(cardID: String, itemID: String, maxPixel: Int) async throws -> Data?

    /// Starts the import of the kept items. Progress arrives as events.
    func startImport(cardID: String, decisions: [ReviewDecision]) async throws

    func backupProgress() async -> BackupProgress

    /// Deletes card files whose backups are all verified.
    func cleanCard(cardID: String, includeOlderBackedUp: Bool) async throws -> CleanResult

    func ejectCard(cardID: String) async throws

    func addToCollection(assetIDs: [Int64], name: String) async throws

    /// Takes photos out of a collection; they stay in the library. `deletingIfEmpty` also deletes a collection that
    /// holds nothing afterwards (the undo of an add that made it).
    func removeFromCollection(assetIDs: [Int64], name: String, deletingIfEmpty: Bool) async throws

    /// Names a person. A name another person already has (ignoring case) merges this person into that one.
    func renamePerson(id: Int64, name: String) async throws

    /// The local file of an original, downloading it first if it is not on this Mac.
    func originalURL(assetID: Int64) async throws -> URL

    /// Creates the daily and recovery keys as pending keys. The recovery identity is returned once, for
    /// printing. Nothing uses the keys until `confirmRecoveryKey`; pending keys can be made again.
    func setupKeys(passphrase: String) async throws -> RecoveryKit

    /// Commits the pending keys after the user confirmed their recovery key (`RecoveryKit.recoveryRecipient`).
    func confirmRecoveryKey(recoveryRecipient: String) async throws

    /// Saves a destination. `secret` is the password or secret access key; `nil` keeps the stored one.
    ///
    /// Refuses with `EngineError.originalsOnlyThere` while originals are only in the place that another one would replace.
    /// `anyway`: the user knows that they are lost then (a place that is gone for good).
    func saveDestination(_ d: DestinationSettings, secret: String?, anyway: Bool) async throws

    func testDestination(id: String) async throws -> DestinationTestResult

    /// Whether keys exist, and the saved destinations (no secrets). The first run and the settings
    /// forms use this, not guesses from the status.
    func setupState() async -> SetupState

    /// The import state of a mounted card's kept files; nil when the engine does not know the card. For the id of
    /// an import of dropped files, the state of its files (nothing on it is ever deletable: there is no card).
    /// The backup screen's "safe" counts and the clean-card sheet come only from this. When it
    /// changes, the engine sends `.importProgress`, `.backupProgress` or `.statusChanged`.
    func importStatus(cardID: String) async -> CardImportStatus?

    /// The SQLite catalog that the UI opens read-only.
    var catalogPath: URL { get }

    // MARK: - Key guard

    /// Lists `keys/` on every saved destination. A destination that cannot be listed is skipped and named in
    /// `unreachable`. Key setup uses this first: a backup that has keys is restored, never keyed again.
    func existingBackupKeys() async -> ExistingKeys

    /// Restores the keys of an existing backup: downloads a wrapped daily key, opens it with `passphrase`,
    /// checks both keys against an existing encrypted file, then saves them. `recoveryIdentity` is the paper key
    /// (`AGE-SECRET-KEY-1…`); the engine holds it for the call only. A backup with no encrypted file cannot
    /// check the recovery key: the call throws `EngineError.recoveryKeyCannotBeChecked`, unless
    /// `allowUnverifiedRecovery` is true (the user confirmed the key). A listing or download that fails
    /// throws `EngineError.backupCheckFailed` in every case, and a backup whose files are all damaged `.keyNotChecked`.
    func restoreKeys(passphrase: String, recoveryIdentity: String, allowUnverifiedRecovery: Bool) async throws

    // MARK: - Edits

    /// The saved edit recipe of a photo; nil when it has none.
    func edit(assetID: Int64) async throws -> EditRecipe?

    /// Saves a photo's edit recipe (an identity recipe deletes it), makes its thumbnails again from
    /// the recipe and sends `.assetsChanged`. The original never changes.
    func saveEdit(assetID: Int64, recipe: EditRecipe) async throws

    /// Deletes the photo's edit recipe and makes its unedited thumbnails again.
    func revertEdit(assetID: Int64) async throws

    // MARK: - Edits in the import review

    /// The edit recipe of a card photo in the import review; nil when it has none. `itemID` is `ReviewItem.id`
    /// (the path on the card). The card session holds these recipes in memory only: the import of the file saves
    /// the recipe as the new asset's edit; a skipped file, a cancelled import and a removed card drop it.
    func reviewRecipe(cardID: String, itemID: String) async throws -> EditRecipe?

    /// Keeps the recipe of a card photo (an identity recipe removes it). Keep and skip do not change.
    /// `reviewThumbnail` shows the edited photo from then on. The card is never written.
    func saveReviewRecipe(cardID: String, itemID: String, recipe: EditRecipe) async throws

    /// Opens the original of a card photo for `renderReviewItem` and says what the edit panel needs to know.
    func reviewEditSource(cardID: String, itemID: String) async throws -> EditSourceInfo

    /// The card photo rendered from its original with `recipe` (which is not saved), as encoded image data, at
    /// most `maxPixel` on the long edge. `wholeFrame`: crop mode, the turned photo without the crop.
    func renderReviewItem(
        cardID: String, itemID: String, recipe: EditRecipe, maxPixel: Int, wholeFrame: Bool
    ) async throws -> Data

    // MARK: - Pause and delete

    /// "Pause uploads" / "Resume uploads". Kept across restarts; copies to the Mac go on while paused.
    func setUploadsPaused(_ paused: Bool) async throws

    /// Moves assets to Recently Deleted: hidden from the library, their pending uploads stop. Restorable for 30 days.
    func deleteAssets(ids: [Int64]) async throws

    /// Brings assets back from Recently Deleted; their uploads wait again.
    func restoreAssets(ids: [Int64]) async throws

    /// Moves Mac originals to the Trash and deletes the hot copy. `nil`: every asset in Recently Deleted for
    /// more than 30 days; ids: "Delete now" for those (only assets that are in Recently Deleted).
    func purgeDeleted(ids: [Int64]?) async throws -> PurgeResult

    /// Files of purged assets still on the OVH copy: ready (past their lock) and waiting.
    func ovhRemovalStatus() async -> OVHRemovalStatus

    /// Deletes every version of the ready files from OVH with a key the user pastes. The key is used for this
    /// call only and never stored.
    func removeFromOVH(accessKeyID: String, secret: String) async throws -> OVHRemovalResult

    // MARK: - Faces

    /// How far the face scan is (the People tab shows it while photos are left to scan).
    func faceScanProgress() async -> FaceScanProgress

    /// Moves the faces and photos of `ids` to `target` and removes those people.
    func mergePeople(_ ids: [Int64], into target: Int64) async throws

    /// Hides a person (their faces still match them, so they do not come back as someone new).
    func setPersonHidden(id: Int64, hidden: Bool) async throws

    /// A 256 px JPEG of a face (`thumbs/faces/`), made on first use.
    func faceCropURL(faceID: Int64) async throws -> URL

    // MARK: - Import cancel and drag-in

    /// "Cancel import": stops the running import `importID` (a card id, or the id `startFileImport` returned) and
    /// returns when it has stopped. The file being copied to this Mac is abandoned and its partial file removed.
    /// Every file that already became an asset stays, and its backup goes on as normal. Every file not imported yet
    /// gets no asset and no backup; on a card it stays new. Does nothing when that import is not running.
    func cancelImport(importID: String) async throws

    /// Imports dropped photo and video files and folders (searched to any depth) without a review, then backs them
    /// up like a card import. Files of other types are skipped and counted (`ImportProgress.unsupported`); files
    /// whose content is already in Roll are skipped (`ImportProgress.duplicates`). No camera model filter applies.
    /// Returns the import's id: progress arrives as `.importProgress` events with this id as `cardID`, and
    /// `importStatus(cardID:)` answers for it. Throws `EngineError.noSupportedFiles` when nothing can be imported,
    /// and `EngineError.importInProgress` while another import runs.
    func startFileImport(urls: [URL]) async throws -> String

    // MARK: - Favourites and AI edits

    /// Marks photos and videos as favourites, or takes the mark away.
    func setFavourite(assetIDs: [Int64], isFavourite: Bool) async throws

    /// Puts a picture that AI made from the photo `sourceID` in the library, as a photo of its own next to its original,
    /// and returns its id. `sourceID` can be an AI edit too: the new one then belongs to the same first original.
    /// `imageFile` is a JPEG file; the engine copies it, and the caller removes it. The backup waits for `releaseAIEdits`.
    func addAIEdit(sourceID: Int64, imageFile: URL, prompt: String) async throws -> Int64

    /// The backup of these AI edits starts (the user left the AI screen). Ids that are not held are ignored. The engine
    /// does this on its own at its start, and for an AI edit that nobody released after an hour.
    func releaseAIEdits(ids: [Int64]) async throws

    // MARK: - Recovery

    /// Opens the backup in the connected cloud copies with `key` and looks for the library in it. It writes nothing. The
    /// engine keeps what it found, with the opened keys, in memory for 30 minutes. Throws `EngineError.bothKeysNeeded` for a
    /// backup that no version with recovery has updated, `.newerAlbumNeeded`, `.onlyColdArchive` and `.nothingToRecover`. A damaged
    /// file never makes a key wrong: `.keyNotChecked`.
    func findLibrary(key: RecoveryKey) async throws -> FoundLibrary

    /// Brings the library of `copyID` to this Mac: all of it or, after an error, nothing. Returns when the library is here;
    /// its pictures and originals then come back in the background (`recoveryStatus`). Throws `EngineError.findAgain` when
    /// `foundID` is not the last search or is too old.
    func recoverLibrary(foundID: String, copyID: String) async throws

    /// How far a recovery is, and the photos that wait for their file. `.recoveryChanged` says when to ask again.
    func recoveryStatus() async -> RecoveryStatus

    /// Goes through a whole recovery in a temporary folder, without a change on this Mac or in a cloud, and says whether
    /// the library can come back with `key`. The result is also in `keysStatus`.
    func testRecovery(key: RecoveryKey) async throws -> RecoveryTestResult

    /// What Settings shows about the keys, and which Mac the library is used on.
    func keysStatus() async -> KeysStatus

    /// Changes the passphrase. The app asks for Touch ID or the login password of the Mac before this call: the old
    /// passphrase is not needed. It works without a network; the new copy of the key is uploaded later.
    func changePassphrase(_ new: String) async throws

    /// Right when `text` is the paper key of this library and opens a copy of the daily key in every configured place. Throws
    /// `paperKeyNotChecked` with the place when it is the right key but one of them did not answer or has no copy that opens.
    /// It asks the clouds, so it can take a while. The engine forgets the key.
    func checkPaperKey(_ text: String) async throws -> PaperKeyCheck

    /// "Use this Mac again" and "Use this Mac": this Mac becomes the active one, with the newest state of the library. A
    /// catalog that came from another Mac needs `findLibrary` first (`KeysStatus.movedFromAnotherMac`).
    ///
    /// Throws `EngineError.newerWorkOutOfReach` before it changes anything when this Mac knows of a newer state that no place gives
    /// now. `withoutNewerWork` is the user's yes to the newest one that can be read.
    func takeOverLibrary(withoutNewerWork: Bool) async throws

    /// "Back up now": makes a copy of the library data and returns when it is in a cloud. Throws
    /// `EngineError.libraryDataNotUploaded` when that takes longer than two minutes.
    func backUpLibraryDataNow() async throws

    // MARK: - Sharing

    /// Every link, also those that are being stopped. Changes come with `.sharesChanged`. A link that is not in the
    /// answer is gone, so an engine that cannot say throws: never "no links" for "no answer".
    func shares() async throws -> [ShareSummary]

    /// What a link to this album would hold now.
    func sharePreview(collection: String) async throws -> SharePlan

    /// Makes the link of an album. It answers at once; the files go up afterwards. `password` nil makes a link that opens
    /// for everybody who has it. The password is not saved anywhere: nobody can show it again.
    func createShare(collection: String, password: String?, allowsRAW: Bool) async throws -> ShareSummary

    /// "Update link": the link gets the photos and videos that are in its album now.
    func updateShare(id: String) async throws

    /// "Stop sharing": deletes every file of the link. The link is gone from `shares()` when the storage has none of them.
    func stopShare(id: String) async throws

    /// The storage for sharing, without its secret key; nil when there is none.
    func shareStorage() async throws -> ShareStorageSettings?

    /// "Test sharing": puts a small page in this storage, opens it as a visitor, and deletes it again. The settings and
    /// the key are saved only when all of that worked; a failed test leaves everything as it was. `secret` nil takes the
    /// saved key. A backup place is refused.
    func testShareStorage(_ settings: ShareStorageSettings, secret: String?) async throws -> DestinationTestResult

    /// Forgets a link whose files Album cannot delete, because its storage is gone for good. Only for a link whose stop
    /// failed. When the storage still exists, people with the link can still open it.
    func forgetShare(id: String) async throws

    /// "Try again" for the videos of a link that Album left out because it or the Mac stopped while they were made
    /// (`ShareSummary.interrupted`).
    func retryShareVideos(id: String) async throws

    // MARK: - The places of a recovery

    /// Tests a place that should have a backup, and saves it only when the test worked. Unlike `saveDestination` and
    /// `testDestination` it only reads there: it makes no folder and stores no file. The full test follows by itself when
    /// the library is back. A server whose key is not trusted yet answers with its key (`needsTrust`), and gets no password.
    func connectBackupPlace(_ d: DestinationSettings, secret: String?) async throws -> DestinationTestResult

    /// Forgets a saved place: its settings and its password on this Mac. Nothing in the place changes. Throws when this Mac
    /// has a library: that one uses its places.
    func removeBackupPlace(id: String) async throws

    // MARK: - Space

    /// "Space on this Mac" in the settings. `.spaceChanged` says when to ask again. It throws only when nobody answers.
    func spaceStatus() async throws -> SpaceStatus

    /// The most that the originals on this Mac may need; nil keeps all of them. The app asks `previewOriginalsLimit` first and
    /// tells the user how many originals leave this Mac.
    func setOriginalsLimit(_ bytes: Int64?) async throws

    /// What a limit would do now. It changes nothing.
    func previewOriginalsLimit(_ bytes: Int64) async throws -> SpacePreview

    /// What shows a photo or video at once: its original when it is on this Mac, else its small copy. It downloads (the small
    /// copy first) only when neither is here. It counts as a use.
    func editSourceURL(assetID: Int64) async throws -> EditSource

    /// The user looks at these photos or videos: their originals are the last ones to leave this Mac. The app says it again
    /// every few minutes while one stays open.
    func noteUse(assetIDs: [Int64]) async

    /// Tries the small copies again that did not work.
    func retrySmallCopies() async throws

    // MARK: - Presets

    /// Keeps the user's own and imported presets, all or none. A preset with an id that is there takes its place. The app reads
    /// them from the catalog (`Catalog.presets`).
    func savePresets(_ presets: [Preset]) async throws

    /// Deletes presets. A photo that uses one keeps its look: the edit has a copy. Ids that are not there are ignored.
    func deletePresets(ids: [UUID]) async throws

    // MARK: - Groups

    /// Makes one group of these photos, with the groups that they are in. Videos and AI edits stay out. The engine finds groups
    /// by itself too (`Catalog.groups`), and never changes what these three calls did.
    func groupPhotos(ids: [Int64]) async throws

    /// These photos stand alone from now on.
    func takeOutOfGroup(ids: [Int64]) async throws

    /// This photo stands for its group in the library.
    func putOnTop(assetID: Int64) async throws

    // MARK: - Location

    /// Where the photos and videos were taken, as the user says it; nil or an empty text takes it away. The search finds it. It
    /// stays in Album: no exported file and no link has it.
    func setLocation(assetIDs: [Int64], place: String?) async throws

    // MARK: - Many edits

    /// Saves the edits of many photos at once: all of them, or none when one is a video or not there. The call does not wait for
    /// the thumbnails; `.thumbnailsChanged` says when each one is ready.
    func saveEdits(_ edits: [SavedEdit]) async throws

    // MARK: - Empty card

    /// "Delete all from the card": every photo and video on it, also those that are not in Album. They are gone for ever.
    ///
    /// `notInAlbum` and `mark` are what the user saw (`CardImportStatus.notInAlbum` and `notInAlbumMark`). The engine counts
    /// again on the card and throws `EngineError.moreFilesOnlyOnCard` when there are more, and `.otherFilesOnlyOnCard` when
    /// there are fewer or others. A file that is in Album goes only when `cleanCard` would delete it too. Files that Album
    /// does not know stay. It throws only before the first file is deleted.
    func emptyCard(cardID: String, notInAlbum: Int, mark: Int) async throws -> CleanResult
}

extension RollEngineAPI {
    public func restoreKeys(passphrase: String, recoveryIdentity: String) async throws {
        try await restoreKeys(passphrase: passphrase, recoveryIdentity: recoveryIdentity, allowUnverifiedRecovery: false)
    }

    public func saveDestination(_ d: DestinationSettings, secret: String?) async throws {
        try await saveDestination(d, secret: secret, anyway: false)
    }
}

/// An engine whose reads that cannot throw may answer with a stand-in (the XPC client while the helper does not
/// answer: an "attention" status, "nothing set up"). These calls throw instead, so the app can tell a real answer
/// from a stand-in (the first-run gate opens only on a real one).
public protocol EngineAnswerChecking: Sendable {
    func checkedStatus() async throws -> EngineStatus
    func checkedSetupState() async throws -> SetupState
    func checkedRecoveryStatus() async throws -> RecoveryStatus
    func checkedKeysStatus() async throws -> KeysStatus
}

extension RollEngineAPI {
    public func takeOverLibrary() async throws { try await takeOverLibrary(withoutNewerWork: false) }
}
