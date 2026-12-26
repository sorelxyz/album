import Foundation
import RollCore
import Security

/// The helper's side of the XPC connection. Requests and responses are JSON `EngineRequest` and
/// `EngineResponse`; the reply carries either data or an error message.
@objc public protocol RollXPCProtocol {
    func call(_ request: Data, reply: @escaping (Data?, String?) -> Void)
    /// Sends every engine event to `client` as JSON `EngineEvent`, until the connection closes.
    func subscribe(_ client: RollXPCClientProtocol)
}

/// The app's side: receives engine events.
@objc public protocol RollXPCClientProtocol {
    func event(_ data: Data)
}

// `RollXPC` (Mach service name, bundle ids, code signing requirements, own team id) lives in RollXPCShared, so
// that the Finder extension can use it without linking the engine.
extension RollXPC {
    /// The interface of the helper, with the `subscribe` argument passed as a proxy (not copied).
    static func serverInterface() -> NSXPCInterface {
        let interface = NSXPCInterface(with: RollXPCProtocol.self)
        interface.setInterface(
            clientInterface(), for: #selector(RollXPCProtocol.subscribe(_:)), argumentIndex: 0, ofReply: false)
        return interface
    }

    static func clientInterface() -> NSXPCInterface {
        NSXPCInterface(with: RollXPCClientProtocol.self)
    }
}

/// A request that the app can take back (a download): it has an `id` beside the request, and `cancel` in a call of its own
/// ends it. Both go through `RollXPCProtocol.call`. After an update the old helper can answer for a moment: it does not see
/// the id, and it answers the cancel with an error. A new method would end its connection.
struct CancellableCall: Codable {
    var id: String?
    var cancel: String?

    private struct Tagged: Encodable {
        var request: EngineRequest
        var tag: CancellableCall

        func encode(to encoder: any Encoder) throws {
            try request.encode(to: encoder)
            try tag.encode(to: encoder)
        }
    }

    static func data(_ request: EngineRequest, id: String) throws -> Data {
        try JSONEncoder().encode(Tagged(request: request, tag: CancellableCall(id: id)))
    }
}

/// One `RollEngineAPI` call.
public enum EngineRequest: Codable, Hashable, Sendable {
    case status
    case cards
    case reviewItems(cardID: String)
    case reviewThumbnail(cardID: String, itemID: String, maxPixel: Int)
    case startImport(cardID: String, decisions: [ReviewDecision])
    case backupProgress
    case cleanCard(cardID: String, includeOlderBackedUp: Bool)
    case ejectCard(cardID: String)
    case addToCollection(assetIDs: [Int64], name: String)
    case removeFromCollection(assetIDs: [Int64], name: String, deletingIfEmpty: Bool)
    case renamePerson(id: Int64, name: String)
    case originalURL(assetID: Int64)
    case setupKeys(passphrase: String)
    case confirmRecoveryKey(recoveryRecipient: String)
    /// `anyway` is there only when it is true: every other call is the one that an older helper knows.
    case saveDestination(DestinationSettings, secret: String?, anyway: Bool? = nil)
    case testDestination(id: String)
    case catalogPath
    case setupState
    case importStatus(cardID: String)
    // MARK: - Key guard
    case existingBackupKeys
    case restoreKeys(passphrase: String, recoveryIdentity: String, allowUnverifiedRecovery: Bool)
    // MARK: - Edits
    case edit(assetID: Int64)
    case saveEdit(assetID: Int64, recipe: EditRecipe)
    case revertEdit(assetID: Int64)
    // MARK: - Edits in the import review
    case reviewRecipe(cardID: String, itemID: String)
    case saveReviewRecipe(cardID: String, itemID: String, recipe: EditRecipe)
    case reviewEditSource(cardID: String, itemID: String)
    case renderReviewItem(cardID: String, itemID: String, recipe: EditRecipe, maxPixel: Int, wholeFrame: Bool)
    // MARK: - Pause and delete
    case setUploadsPaused(Bool)
    case deleteAssets(ids: [Int64])
    case restoreAssets(ids: [Int64])
    case purgeDeleted(ids: [Int64]?)
    case ovhRemovalStatus
    case removeFromOVH(accessKeyID: String, secret: String)
    // MARK: - Faces
    case faceScanProgress
    case mergePeople(ids: [Int64], into: Int64)
    case setPersonHidden(id: Int64, hidden: Bool)
    case faceCropURL(faceID: Int64)
    // MARK: - Import cancel and drag-in
    case cancelImport(importID: String)
    /// The dropped files and folders. RollHelper is not sandboxed and reads them at these paths.
    case startFileImport(urls: [URL])
    // MARK: - Favourites and AI edits
    case setFavourite(assetIDs: [Int64], isFavourite: Bool)
    /// RollHelper reads the picture at this path.
    case addAIEdit(sourceID: Int64, imageFile: URL, prompt: String)
    case releaseAIEdits(ids: [Int64])
    // MARK: - Recovery
    case findLibrary(key: RecoveryKey)
    case recoverLibrary(foundID: String, copyID: String)
    case recoveryStatus
    case testRecovery(key: RecoveryKey)
    case keysStatus
    case changePassphrase(String)
    case checkPaperKey(String)
    case takeOverLibrary
    /// `takeOverLibrary(withoutNewerWork: true)`. A case of its own: a helper from before knows the plain one.
    case takeOverLibraryWithoutNewerWork
    case backUpLibraryDataNow
    // MARK: - Sharing
    case shares
    case sharePreview(collection: String)
    case createShare(collection: String, password: String?, allowsRAW: Bool)
    case updateShare(id: String)
    case stopShare(id: String)
    case shareStorage
    case testShareStorage(ShareStorageSettings, secret: String?)
    case forgetShare(id: String)
    case retryShareVideos(id: String)
    // MARK: - The places of a recovery
    case connectBackupPlace(DestinationSettings, secret: String?)
    case removeBackupPlace(id: String)
    // MARK: - Space
    case spaceStatus
    case setOriginalsLimit(Int64?)
    case previewOriginalsLimit(Int64)
    case editSourceURL(assetID: Int64)
    case noteUse(assetIDs: [Int64])
    case retrySmallCopies
    // MARK: - Presets
    case savePresets([Preset])
    case deletePresets(ids: [UUID])

    // MARK: - Groups
    case groupPhotos(ids: [Int64])
    case takeOutOfGroup(ids: [Int64])
    case putOnTop(assetID: Int64)

    // MARK: - Location
    case setLocation(assetIDs: [Int64], place: String?)

    // MARK: - Many edits
    case saveEdits([SavedEdit])

    // MARK: - Empty card
    case emptyCard(cardID: String, notInAlbum: Int, mark: Int)

    /// The API method name, for logs (never the arguments: they can hold secrets).
    public var method: String {
        switch self {
        case .status: "status"
        case .cards: "cards"
        case .reviewItems: "reviewItems"
        case .reviewThumbnail: "reviewThumbnail"
        case .startImport: "startImport"
        case .backupProgress: "backupProgress"
        case .cleanCard: "cleanCard"
        case .ejectCard: "ejectCard"
        case .addToCollection: "addToCollection"
        case .removeFromCollection: "removeFromCollection"
        case .renamePerson: "renamePerson"
        case .originalURL: "originalURL"
        case .setupKeys: "setupKeys"
        case .confirmRecoveryKey: "confirmRecoveryKey"
        case .saveDestination: "saveDestination"
        case .testDestination: "testDestination"
        case .catalogPath: "catalogPath"
        case .setupState: "setupState"
        case .importStatus: "importStatus"
        case .existingBackupKeys: "existingBackupKeys"
        case .restoreKeys: "restoreKeys"
        case .edit: "edit"
        case .saveEdit: "saveEdit"
        case .revertEdit: "revertEdit"
        case .reviewRecipe: "reviewRecipe"
        case .saveReviewRecipe: "saveReviewRecipe"
        case .reviewEditSource: "reviewEditSource"
        case .renderReviewItem: "renderReviewItem"
        // MARK: - Pause and delete
        case .setUploadsPaused: "setUploadsPaused"
        case .deleteAssets: "deleteAssets"
        case .restoreAssets: "restoreAssets"
        case .purgeDeleted: "purgeDeleted"
        case .ovhRemovalStatus: "ovhRemovalStatus"
        case .removeFromOVH: "removeFromOVH"
        case .faceScanProgress: "faceScanProgress"
        case .mergePeople: "mergePeople"
        case .setPersonHidden: "setPersonHidden"
        case .faceCropURL: "faceCropURL"
        // MARK: - Import cancel and drag-in
        case .cancelImport: "cancelImport"
        case .startFileImport: "startFileImport"
        // MARK: - Favourites and AI edits
        case .setFavourite: "setFavourite"
        case .addAIEdit: "addAIEdit"
        case .releaseAIEdits: "releaseAIEdits"
        // MARK: - Recovery
        case .findLibrary: "findLibrary"
        case .recoverLibrary: "recoverLibrary"
        case .recoveryStatus: "recoveryStatus"
        case .testRecovery: "testRecovery"
        case .keysStatus: "keysStatus"
        case .changePassphrase: "changePassphrase"
        case .checkPaperKey: "checkPaperKey"
        case .takeOverLibrary: "takeOverLibrary"
        case .takeOverLibraryWithoutNewerWork: "takeOverLibraryWithoutNewerWork"
        case .backUpLibraryDataNow: "backUpLibraryDataNow"
        // MARK: - Sharing
        case .shares: "shares"
        case .sharePreview: "sharePreview"
        case .createShare: "createShare"
        case .updateShare: "updateShare"
        case .stopShare: "stopShare"
        case .shareStorage: "shareStorage"
        case .testShareStorage: "testShareStorage"
        case .forgetShare: "forgetShare"
        case .retryShareVideos: "retryShareVideos"
        // MARK: - The places of a recovery
        case .connectBackupPlace: "connectBackupPlace"
        case .removeBackupPlace: "removeBackupPlace"
        // MARK: - Space
        case .spaceStatus: "spaceStatus"
        case .setOriginalsLimit: "setOriginalsLimit"
        case .previewOriginalsLimit: "previewOriginalsLimit"
        case .editSourceURL: "editSourceURL"
        case .noteUse: "noteUse"
        case .retrySmallCopies: "retrySmallCopies"
        // MARK: - Presets
        case .savePresets: "savePresets"
        case .deletePresets: "deletePresets"
        // MARK: - Groups
        case .groupPhotos: "groupPhotos"
        case .takeOutOfGroup: "takeOutOfGroup"
        case .putOnTop: "putOnTop"
        // MARK: - Location
        case .setLocation: "setLocation"
        // MARK: - Many edits
        case .saveEdits: "saveEdits"
        // MARK: - Empty card
        case .emptyCard: "emptyCard"
        }
    }
}

/// The result of one `EngineRequest`.
public enum EngineResponse: Codable, Hashable, Sendable {
    case void
    case status(EngineStatus)
    case cards([CardSummary])
    case reviewItems([ReviewItem])
    case thumbnail(Data?)
    case backupProgress(BackupProgress)
    case cleanResult(CleanResult)
    case url(URL)
    case recoveryKit(RecoveryKit)
    case destinationTest(DestinationTestResult)
    case setupState(SetupState)
    case importStatus(CardImportStatus?)
    // MARK: - Key guard
    case existingKeys(ExistingKeys)
    // MARK: - Edits
    case editRecipe(EditRecipe?)
    case editSource(EditSourceInfo)
    case renderedImage(Data)
    // MARK: - Pause and delete
    case purgeResult(PurgeResult)
    case ovhRemovalStatus(OVHRemovalStatus)
    case ovhRemovalResult(OVHRemovalResult)
    // MARK: - Faces
    case faceScanProgress(FaceScanProgress)
    // MARK: - Import cancel and drag-in
    /// The id of an import (`startFileImport`).
    case importID(String)
    // MARK: - Favourites and AI edits
    /// The id of a new asset (`addAIEdit`).
    case assetID(Int64)
    // MARK: - Recovery
    case foundLibrary(FoundLibrary)
    case recoveryStatus(RecoveryStatus)
    case recoveryTest(RecoveryTestResult)
    case keysStatus(KeysStatus)
    /// `checkPaperKey`.
    case isRight(Bool, places: [String]?)
    // MARK: - Sharing
    case shares([ShareSummary])
    case sharePlan(SharePlan)
    case share(ShareSummary)
    case shareStorage(ShareStorageSettings?)
    // MARK: - Space
    case spaceStatus(SpaceStatus)
    case spacePreview(SpacePreview)
    /// What shows a photo or video (`editSourceURL`).
    case shownFile(EditSource)
}

public enum XPCEngineError: Error, Equatable, Sendable, LocalizedError {
    /// The helper ran the call and it failed with this message.
    case remote(String)
    /// The helper could not be reached.
    case connection(String)
    /// The helper answered with a response of another type.
    case unexpectedResponse(String)
    /// The helper did not answer this request (its method) in time.
    case timedOut(String)

    public var errorDescription: String? {
        switch self {
        case .remote(let message): message
        case .connection(let message): "The backup helper is not reachable: \(message)"
        case .unexpectedResponse(let method): "The backup helper sent an unexpected answer to \(method)."
        case .timedOut: "The backup helper did not answer in time."
        }
    }
}

extension EngineRequest {
    /// Runs the request on `engine`.
    func perform(on engine: any RollEngineAPI) async throws -> EngineResponse {
        switch self {
        case .status: return .status(await engine.status())
        case .cards: return .cards(await engine.cards())
        case .reviewItems(let cardID): return .reviewItems(try await engine.reviewItems(cardID: cardID))
        case .reviewThumbnail(let cardID, let itemID, let maxPixel):
            return .thumbnail(try await engine.reviewThumbnail(cardID: cardID, itemID: itemID, maxPixel: maxPixel))
        case .startImport(let cardID, let decisions):
            try await engine.startImport(cardID: cardID, decisions: decisions)
            return .void
        case .backupProgress: return .backupProgress(await engine.backupProgress())
        case .cleanCard(let cardID, let includeOlder):
            return .cleanResult(try await engine.cleanCard(cardID: cardID, includeOlderBackedUp: includeOlder))
        case .ejectCard(let cardID):
            try await engine.ejectCard(cardID: cardID)
            return .void
        case .addToCollection(let ids, let name):
            try await engine.addToCollection(assetIDs: ids, name: name)
            return .void
        case .removeFromCollection(let ids, let name, let deletingIfEmpty):
            try await engine.removeFromCollection(assetIDs: ids, name: name, deletingIfEmpty: deletingIfEmpty)
            return .void
        case .renamePerson(let id, let name):
            try await engine.renamePerson(id: id, name: name)
            return .void
        case .originalURL(let assetID): return .url(try await engine.originalURL(assetID: assetID))
        case .setupKeys(let passphrase): return .recoveryKit(try await engine.setupKeys(passphrase: passphrase))
        case .confirmRecoveryKey(let recipient):
            try await engine.confirmRecoveryKey(recoveryRecipient: recipient)
            return .void
        case .saveDestination(let settings, let secret, let anyway):
            try await engine.saveDestination(settings, secret: secret, anyway: anyway ?? false)
            return .void
        case .testDestination(let id): return .destinationTest(try await engine.testDestination(id: id))
        case .catalogPath: return .url(engine.catalogPath)
        case .setupState: return .setupState(await engine.setupState())
        case .importStatus(let cardID): return .importStatus(await engine.importStatus(cardID: cardID))
        case .existingBackupKeys: return .existingKeys(await engine.existingBackupKeys())
        case .restoreKeys(let passphrase, let recoveryIdentity, let allow):
            try await engine.restoreKeys(
                passphrase: passphrase, recoveryIdentity: recoveryIdentity, allowUnverifiedRecovery: allow)
            return .void
        case .edit(let assetID): return .editRecipe(try await engine.edit(assetID: assetID))
        case .saveEdit(let assetID, let recipe):
            try await engine.saveEdit(assetID: assetID, recipe: recipe)
            return .void
        case .revertEdit(let assetID):
            try await engine.revertEdit(assetID: assetID)
            return .void
        // MARK: - Edits in the import review
        case .reviewRecipe(let cardID, let itemID):
            return .editRecipe(try await engine.reviewRecipe(cardID: cardID, itemID: itemID))
        case .saveReviewRecipe(let cardID, let itemID, let recipe):
            try await engine.saveReviewRecipe(cardID: cardID, itemID: itemID, recipe: recipe)
            return .void
        case .reviewEditSource(let cardID, let itemID):
            return .editSource(try await engine.reviewEditSource(cardID: cardID, itemID: itemID))
        case .renderReviewItem(let cardID, let itemID, let recipe, let maxPixel, let wholeFrame):
            return .renderedImage(try await engine.renderReviewItem(
                cardID: cardID, itemID: itemID, recipe: recipe, maxPixel: maxPixel, wholeFrame: wholeFrame))
        // MARK: - Pause and delete
        case .setUploadsPaused(let paused):
            try await engine.setUploadsPaused(paused)
            return .void
        case .deleteAssets(let ids):
            try await engine.deleteAssets(ids: ids)
            return .void
        case .restoreAssets(let ids):
            try await engine.restoreAssets(ids: ids)
            return .void
        case .purgeDeleted(let ids): return .purgeResult(try await engine.purgeDeleted(ids: ids))
        case .ovhRemovalStatus: return .ovhRemovalStatus(await engine.ovhRemovalStatus())
        case .removeFromOVH(let accessKeyID, let secret):
            return .ovhRemovalResult(try await engine.removeFromOVH(accessKeyID: accessKeyID, secret: secret))
        case .faceScanProgress: return .faceScanProgress(await engine.faceScanProgress())
        case .mergePeople(let ids, let target):
            try await engine.mergePeople(ids, into: target)
            return .void
        case .setPersonHidden(let id, let hidden):
            try await engine.setPersonHidden(id: id, hidden: hidden)
            return .void
        case .faceCropURL(let faceID): return .url(try await engine.faceCropURL(faceID: faceID))
        // MARK: - Import cancel and drag-in
        case .cancelImport(let importID):
            try await engine.cancelImport(importID: importID)
            return .void
        case .startFileImport(let urls): return .importID(try await engine.startFileImport(urls: urls))
        // MARK: - Favourites and AI edits
        case .setFavourite(let ids, let isFavourite):
            try await engine.setFavourite(assetIDs: ids, isFavourite: isFavourite)
            return .void
        case .addAIEdit(let sourceID, let imageFile, let prompt):
            return .assetID(try await engine.addAIEdit(sourceID: sourceID, imageFile: imageFile, prompt: prompt))
        case .releaseAIEdits(let ids):
            try await engine.releaseAIEdits(ids: ids)
            return .void
        // MARK: - Recovery
        case .findLibrary(let key): return .foundLibrary(try await engine.findLibrary(key: key))
        case .recoverLibrary(let foundID, let copyID):
            try await engine.recoverLibrary(foundID: foundID, copyID: copyID)
            return .void
        case .recoveryStatus: return .recoveryStatus(await engine.recoveryStatus())
        case .testRecovery(let key): return .recoveryTest(try await engine.testRecovery(key: key))
        case .keysStatus: return .keysStatus(await engine.keysStatus())
        case .changePassphrase(let new):
            try await engine.changePassphrase(new)
            return .void
        case .checkPaperKey(let text):
            let check = try await engine.checkPaperKey(text)
            return .isRight(check.isRight, places: check.places)
        case .takeOverLibrary:
            try await engine.takeOverLibrary(withoutNewerWork: false)
            return .void
        case .takeOverLibraryWithoutNewerWork:
            try await engine.takeOverLibrary(withoutNewerWork: true)
            return .void
        case .backUpLibraryDataNow:
            try await engine.backUpLibraryDataNow()
            return .void
        // MARK: - Sharing
        case .shares: return .shares(try await engine.shares())
        case .sharePreview(let collection): return .sharePlan(try await engine.sharePreview(collection: collection))
        case .createShare(let collection, let password, let allowsRAW):
            return .share(try await engine.createShare(collection: collection, password: password, allowsRAW: allowsRAW))
        case .updateShare(let id):
            try await engine.updateShare(id: id)
            return .void
        case .stopShare(let id):
            try await engine.stopShare(id: id)
            return .void
        case .shareStorage: return .shareStorage(try await engine.shareStorage())
        case .testShareStorage(let settings, let secret):
            return .destinationTest(try await engine.testShareStorage(settings, secret: secret))
        case .forgetShare(let id):
            try await engine.forgetShare(id: id)
            return .void
        case .retryShareVideos(let id):
            try await engine.retryShareVideos(id: id)
            return .void
        // MARK: - The places of a recovery
        case .connectBackupPlace(let settings, let secret):
            return .destinationTest(try await engine.connectBackupPlace(settings, secret: secret))
        case .removeBackupPlace(let id):
            try await engine.removeBackupPlace(id: id)
            return .void
        // MARK: - Space
        case .spaceStatus: return .spaceStatus(try await engine.spaceStatus())
        case .setOriginalsLimit(let bytes):
            try await engine.setOriginalsLimit(bytes)
            return .void
        case .previewOriginalsLimit(let bytes): return .spacePreview(try await engine.previewOriginalsLimit(bytes))
        case .editSourceURL(let assetID): return .shownFile(try await engine.editSourceURL(assetID: assetID))
        case .noteUse(let assetIDs):
            await engine.noteUse(assetIDs: assetIDs)
            return .void
        case .retrySmallCopies:
            try await engine.retrySmallCopies()
            return .void
        // MARK: - Presets
        case .savePresets(let presets):
            try await engine.savePresets(presets)
            return .void
        case .deletePresets(let ids):
            try await engine.deletePresets(ids: ids)
            return .void
        // MARK: - Groups
        case .groupPhotos(let ids):
            try await engine.groupPhotos(ids: ids)
            return .void
        case .takeOutOfGroup(let ids):
            try await engine.takeOutOfGroup(ids: ids)
            return .void
        case .putOnTop(let assetID):
            try await engine.putOnTop(assetID: assetID)
            return .void
        // MARK: - Location
        case .setLocation(let assetIDs, let place):
            try await engine.setLocation(assetIDs: assetIDs, place: place)
            return .void
        // MARK: - Many edits
        case .saveEdits(let edits):
            try await engine.saveEdits(edits)
            return .void
        // MARK: - Empty card
        case .emptyCard(let cardID, let notInAlbum, let mark):
            return .cleanResult(try await engine.emptyCard(cardID: cardID, notInAlbum: notInAlbum, mark: mark))
        }
    }
}
