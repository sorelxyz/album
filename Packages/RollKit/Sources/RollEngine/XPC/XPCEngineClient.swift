import Foundation
import RollCore
import Synchronization

/// `RollEngineAPI` over XPC to the engine in `RollHelper` (Mach service `app.roll.Roll.Helper`).
///
/// Calls that cannot throw (`status`, `cards`, `backupProgress`) answer with an "attention" status, no
/// cards or idle progress when the helper is not reachable. After the helper restarts the client
/// subscribes to events again.
///
/// Short reads (`shortReads`) give up after `shortReadTimeout` (15 s) with `XPCEngineError.timedOut`: a message
/// to a helper that launchd cannot start, or that hangs, never answers. Calls that change data or may take long
/// (imports, deletes, edits, key setup, downloads, connection tests) have no time limit. `checkedStatus` and
/// `checkedSetupState` (`EngineAnswerChecking`) throw instead of answering with a stand-in.
public final class XPCEngineClient: RollEngineAPI, @unchecked Sendable {
    // @unchecked: `current`, `subscribed` and `lastSetup` are guarded by `lock`.
    public let catalogPath: URL
    private let hub = EventHub()
    private let sink: EventSink
    private let makeConnection: @Sendable () -> NSXPCConnection
    private let lock = NSLock()
    private var current: NSXPCConnection?
    private var subscribed = false
    /// The last setup state the helper sent, for answers while it is not reachable.
    private var lastSetup: SetupState?
    /// How long a short read waits for the helper.
    let shortReadTimeout: Duration

    /// The requests (by `EngineRequest.method`) that give up after `shortReadTimeout`.
    static let shortReads: Set<String> = [
        "status", "setupState", "cards", "backupProgress", "importStatus", "faceScanProgress", "ovhRemovalStatus",
        "edit", "existingBackupKeys", "catalogPath", "reviewItems", "reviewThumbnail",
        "reviewRecipe", "recoveryStatus", "keysStatus", "spaceStatus", "previewOriginalsLimit",
        "shares", "shareStorage",
    ]

    /// Longer work that has an end of its own in the helper. A helper that is gone must not hold the settings forever.
    static let limits: [String: Duration] = ["testShareStorage": .seconds(240)]

    /// Connects to the helper. With `helperRequirement` (see `RollXPC.helperRequirement`), the client
    /// talks only to a helper signed by the same team.
    public convenience init(
        machServiceName: String = RollXPC.machServiceName, catalogPath: URL = EngineConfig.defaultCatalogPath,
        helperRequirement: String? = nil
    ) {
        self.init(catalogPath: catalogPath) {
            let connection = NSXPCConnection(machServiceName: machServiceName, options: [])
            if let helperRequirement { connection.setCodeSigningRequirement(helperRequirement) }
            return connection
        }
    }

    /// Connects to an anonymous listener (tests).
    convenience init(endpoint: NSXPCListenerEndpoint, catalogPath: URL, shortReadTimeout: Duration = .seconds(15)) {
        let endpoint = UncheckedBox(endpoint)
        self.init(catalogPath: catalogPath, shortReadTimeout: shortReadTimeout) {
            NSXPCConnection(listenerEndpoint: endpoint.value)
        }
    }

    private init(
        catalogPath: URL, shortReadTimeout: Duration = .seconds(15),
        makeConnection: @escaping @Sendable () -> NSXPCConnection
    ) {
        self.catalogPath = catalogPath
        self.shortReadTimeout = shortReadTimeout
        self.makeConnection = makeConnection
        self.sink = EventSink(hub: hub)
    }

    deinit {
        invalidate()
    }

    /// Closes the connection. A later call opens a new one.
    public func invalidate() {
        let connection = lock.withLock { () -> NSXPCConnection? in
            defer { current = nil; subscribed = false }
            return current
        }
        connection?.invalidate()
    }

    private func connection() -> NSXPCConnection {
        lock.withLock {
            if let connection = current { return connection }
            let connection = makeConnection()
            connection.remoteObjectInterface = RollXPC.serverInterface()
            connection.exportedInterface = RollXPC.clientInterface()
            connection.exportedObject = sink
            connection.interruptionHandler = { [weak self] in
                // The helper restarted: launchd starts it again on the next message; subscribe again.
                self?.markUnsubscribed()
                self?.subscribeIfNeeded()
            }
            let id = ObjectIdentifier(connection)
            connection.invalidationHandler = { [weak self] in
                self?.forget(id)
            }
            connection.resume()
            current = connection
            return connection
        }
    }

    private func markUnsubscribed() {
        lock.withLock { subscribed = false }
    }

    private func forget(_ id: ObjectIdentifier) {
        lock.withLock {
            if let connection = current, ObjectIdentifier(connection) == id {
                current = nil
                subscribed = false
            }
        }
    }

    private func subscribeIfNeeded() {
        let connection = connection()
        let needed = lock.withLock { () -> Bool in
            defer { subscribed = true }
            return !subscribed
        }
        guard needed else { return }
        let proxy = connection.remoteObjectProxyWithErrorHandler { [weak self] _ in
            self?.markUnsubscribed()
        } as? RollXPCProtocol
        proxy?.subscribe(sink)
    }

    /// Sends the request. A short read (`shortReads`) fails with `XPCEngineError.timedOut` after
    /// `shortReadTimeout`; every other request waits for its answer.
    private func send(_ request: EngineRequest) async throws -> EngineResponse {
        let data = try JSONEncoder().encode(request)
        let method = request.method
        let timeout: Duration? = Self.shortReads.contains(method) ? shortReadTimeout : Self.limits[method]
        let connection = connection()
        let response: Data = try await withCheckedThrowingContinuation { continuation in
            let once = Mutex(false)
            let resume: @Sendable (Result<Data, any Error>) -> Void = { result in
                let first = once.withLock { done -> Bool in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(with: result) }
            }
            if let timeout {
                let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
                DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
                    resume(.failure(XPCEngineError.timedOut(method)))
                }
            }
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                resume(.failure(XPCEngineError.connection(error.localizedDescription)))
            } as? RollXPCProtocol
            guard let proxy else {
                return resume(.failure(XPCEngineError.connection("No remote object.")))
            }
            proxy.call(data) { data, message in
                if let data {
                    resume(.success(data))
                } else {
                    resume(.failure(XPCErrorWire.decode(message ?? "Unknown error.")))
                }
            }
        }
        return try JSONDecoder().decode(EngineResponse.self, from: response)
    }

    /// A download: when the caller is cancelled it returns at once, and the helper hears that nobody waits for the file.
    private func sendCancellable(_ request: EngineRequest) async throws -> EngineResponse {
        struct State {
            var continuation: CheckedContinuation<Data, any Error>?
            var isSent = false
            var isCancelled = false
        }
        let id = UUID().uuidString
        let data = try CancellableCall.data(request, id: id), cancel = try JSONEncoder().encode(CancellableCall(cancel: id))
        let connection = UncheckedBox(connection())
        let state = Mutex(State())
        let resume: @Sendable (Result<Data, any Error>) -> Void = { result in
            let waiting = state.withLock { state in
                defer { state.continuation = nil }
                return state.continuation
            }
            waiting?.resume(with: result)
        }
        let takeBack: @Sendable () -> Void = {
            (connection.value.remoteObjectProxyWithErrorHandler { _ in } as? RollXPCProtocol)?
                .call(cancel) { _, _ in }
        }
        let response: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let isCancelled = state.withLock { state in
                    if !state.isCancelled { state.continuation = continuation }
                    return state.isCancelled
                }
                guard !isCancelled else { return continuation.resume(throwing: CancellationError()) }
                let proxy = connection.value.remoteObjectProxyWithErrorHandler { error in
                    resume(.failure(XPCEngineError.connection(error.localizedDescription)))
                } as? RollXPCProtocol
                guard let proxy else { return resume(.failure(XPCEngineError.connection("No remote object."))) }
                proxy.call(data) { data, message in
                    resume(data.map { .success($0) } ?? .failure(XPCErrorWire.decode(message ?? "Unknown error.")))
                }
                // A cancel that came before the call was out must follow it.
                let cameEarly = state.withLock { state in
                    state.isSent = true
                    return state.isCancelled
                }
                if cameEarly { takeBack() }
            }
        } onCancel: {
            let isSent = state.withLock { state in
                state.isCancelled = true
                return state.isSent
            }
            if isSent { takeBack() }
            resume(.failure(CancellationError()))
        }
        return try JSONDecoder().decode(EngineResponse.self, from: response)
    }

    // MARK: - RollEngineAPI

    public func events() -> AsyncStream<EngineEvent> {
        let stream = hub.stream()
        subscribeIfNeeded()
        return stream
    }

    public func status() async -> EngineStatus {
        do {
            return try await checkedStatus()
        } catch {
            return EngineStatus(
                health: .attention(error.localizedDescription), pendingUploads: 0, lastSnapshotAt: nil, destinations: [])
        }
    }

    public func cards() async -> [CardSummary] {
        guard case .cards(let cards)? = try? await send(.cards) else { return [] }
        return cards
    }

    public func reviewItems(cardID: String) async throws -> [ReviewItem] {
        guard case .reviewItems(let items) = try await send(.reviewItems(cardID: cardID)) else {
            throw XPCEngineError.unexpectedResponse("reviewItems")
        }
        return items
    }

    public func reviewThumbnail(cardID: String, itemID: String, maxPixel: Int) async throws -> Data? {
        guard case .thumbnail(let data) = try await send(
            .reviewThumbnail(cardID: cardID, itemID: itemID, maxPixel: maxPixel))
        else { throw XPCEngineError.unexpectedResponse("reviewThumbnail") }
        return data
    }

    public func startImport(cardID: String, decisions: [ReviewDecision]) async throws {
        try await expectVoid(.startImport(cardID: cardID, decisions: decisions))
    }

    public func backupProgress() async -> BackupProgress {
        guard case .backupProgress(let progress)? = try? await send(.backupProgress) else { return .idle }
        return progress
    }

    public func cleanCard(cardID: String, includeOlderBackedUp: Bool) async throws -> CleanResult {
        guard case .cleanResult(let result) = try await send(
            .cleanCard(cardID: cardID, includeOlderBackedUp: includeOlderBackedUp))
        else { throw XPCEngineError.unexpectedResponse("cleanCard") }
        return result
    }

    public func ejectCard(cardID: String) async throws {
        try await expectVoid(.ejectCard(cardID: cardID))
    }

    public func removeFromCollection(assetIDs: [Int64], name: String, deletingIfEmpty: Bool) async throws {
        try await expectVoid(.removeFromCollection(assetIDs: assetIDs, name: name, deletingIfEmpty: deletingIfEmpty))
    }

    public func addToCollection(assetIDs: [Int64], name: String) async throws {
        try await expectVoid(.addToCollection(assetIDs: assetIDs, name: name))
    }

    public func renamePerson(id: Int64, name: String) async throws {
        try await expectVoid(.renamePerson(id: id, name: name))
    }

    public func originalURL(assetID: Int64) async throws -> URL {
        guard case .url(let url) = try await sendCancellable(.originalURL(assetID: assetID)) else {
            throw XPCEngineError.unexpectedResponse("originalURL")
        }
        return url
    }

    public func setupKeys(passphrase: String) async throws -> RecoveryKit {
        guard case .recoveryKit(let kit) = try await send(.setupKeys(passphrase: passphrase)) else {
            throw XPCEngineError.unexpectedResponse("setupKeys")
        }
        return kit
    }

    public func confirmRecoveryKey(recoveryRecipient: String) async throws {
        try await expectVoid(.confirmRecoveryKey(recoveryRecipient: recoveryRecipient))
    }

    public func saveDestination(_ d: DestinationSettings, secret: String?, anyway: Bool) async throws {
        try await expectVoid(.saveDestination(d, secret: secret, anyway: anyway ? true : nil))
    }

    public func testDestination(id: String) async throws -> DestinationTestResult {
        guard case .destinationTest(let result) = try await send(.testDestination(id: id)) else {
            throw XPCEngineError.unexpectedResponse("testDestination")
        }
        return result
    }

    /// While the helper is not reachable: the last known state, or "nothing set up" before the first answer.
    public func setupState() async -> SetupState {
        if let state = try? await checkedSetupState() { return state }
        return lock.withLock { lastSetup } ?? SetupState(hasKeys: false, destinations: [])
    }

    /// Nil while the helper is not reachable: nothing counts as safe without its answer.
    public func importStatus(cardID: String) async -> CardImportStatus? {
        guard case .importStatus(let status)? = try? await send(.importStatus(cardID: cardID)) else { return nil }
        return status
    }

    // MARK: - Edits

    /// Nil when the photo has no edit. Throws when the helper does not answer (in time): a stand-in "no edit"
    /// would let the next slider move overwrite the saved edit.
    public func edit(assetID: Int64) async throws -> EditRecipe? {
        guard case .editRecipe(let recipe) = try await send(.edit(assetID: assetID)) else {
            throw XPCEngineError.unexpectedResponse("edit")
        }
        return recipe
    }

    public func saveEdit(assetID: Int64, recipe: EditRecipe) async throws {
        try await expectVoid(.saveEdit(assetID: assetID, recipe: recipe))
    }

    public func revertEdit(assetID: Int64) async throws {
        try await expectVoid(.revertEdit(assetID: assetID))
    }

    // MARK: - Edits in the import review

    public func reviewRecipe(cardID: String, itemID: String) async throws -> EditRecipe? {
        guard case .editRecipe(let recipe) = try await send(.reviewRecipe(cardID: cardID, itemID: itemID)) else {
            throw XPCEngineError.unexpectedResponse("reviewRecipe")
        }
        return recipe
    }

    public func saveReviewRecipe(cardID: String, itemID: String, recipe: EditRecipe) async throws {
        try await expectVoid(.saveReviewRecipe(cardID: cardID, itemID: itemID, recipe: recipe))
    }

    public func reviewEditSource(cardID: String, itemID: String) async throws -> EditSourceInfo {
        guard case .editSource(let info) = try await send(.reviewEditSource(cardID: cardID, itemID: itemID)) else {
            throw XPCEngineError.unexpectedResponse("reviewEditSource")
        }
        return info
    }

    public func renderReviewItem(
        cardID: String, itemID: String, recipe: EditRecipe, maxPixel: Int, wholeFrame: Bool
    ) async throws -> Data {
        guard case .renderedImage(let data) = try await send(.renderReviewItem(
            cardID: cardID, itemID: itemID, recipe: recipe, maxPixel: maxPixel, wholeFrame: wholeFrame))
        else { throw XPCEngineError.unexpectedResponse("renderReviewItem") }
        return data
    }

    // MARK: - Pause and delete

    public func setUploadsPaused(_ paused: Bool) async throws {
        try await expectVoid(.setUploadsPaused(paused))
    }

    public func deleteAssets(ids: [Int64]) async throws {
        try await expectVoid(.deleteAssets(ids: ids))
    }

    public func restoreAssets(ids: [Int64]) async throws {
        try await expectVoid(.restoreAssets(ids: ids))
    }

    public func purgeDeleted(ids: [Int64]?) async throws -> PurgeResult {
        guard case .purgeResult(let result) = try await send(.purgeDeleted(ids: ids)) else {
            throw XPCEngineError.unexpectedResponse("purgeDeleted")
        }
        return result
    }

    /// Nothing to show while the helper is not reachable.
    public func ovhRemovalStatus() async -> OVHRemovalStatus {
        guard case .ovhRemovalStatus(let status)? = try? await send(.ovhRemovalStatus) else { return .none }
        return status
    }

    /// The key travels to the helper in this one request and is not kept here.
    public func removeFromOVH(accessKeyID: String, secret: String) async throws -> OVHRemovalResult {
        guard case .ovhRemovalResult(let result) = try await send(.removeFromOVH(accessKeyID: accessKeyID, secret: secret))
        else { throw XPCEngineError.unexpectedResponse("removeFromOVH") }
        return result
    }

    // MARK: - Faces

    /// While the helper is not reachable: nothing scanned, model not ready.
    public func faceScanProgress() async -> FaceScanProgress {
        guard case .faceScanProgress(let progress)? = try? await send(.faceScanProgress) else {
            return FaceScanProgress(done: 0, total: 0, modelReady: false, message: nil)
        }
        return progress
    }

    public func mergePeople(_ ids: [Int64], into target: Int64) async throws {
        try await expectVoid(.mergePeople(ids: ids, into: target))
    }

    public func setPersonHidden(id: Int64, hidden: Bool) async throws {
        try await expectVoid(.setPersonHidden(id: id, hidden: hidden))
    }

    public func faceCropURL(faceID: Int64) async throws -> URL {
        guard case .url(let url) = try await send(.faceCropURL(faceID: faceID)) else {
            throw XPCEngineError.unexpectedResponse("faceCropURL")
        }
        return url
    }

    // MARK: - Import cancel and drag-in

    /// Waits for the helper: the import stops at its next block. No time limit, like `startImport`.
    public func cancelImport(importID: String) async throws {
        try await expectVoid(.cancelImport(importID: importID))
    }

    /// The paths travel to the helper, which reads the files (it is not sandboxed).
    public func startFileImport(urls: [URL]) async throws -> String {
        guard case .importID(let id) = try await send(.startFileImport(urls: urls)) else {
            throw XPCEngineError.unexpectedResponse("startFileImport")
        }
        return id
    }

    private func expectVoid(_ request: EngineRequest) async throws {
        guard case .void = try await send(request) else { throw XPCEngineError.unexpectedResponse(request.method) }
    }

    /// Receives events from the helper.
    final class EventSink: NSObject, RollXPCClientProtocol, @unchecked Sendable {
        private let hub: EventHub
        init(hub: EventHub) { self.hub = hub }

        func event(_ data: Data) {
            guard let event = try? JSONDecoder().decode(EngineEvent.self, from: data) else { return }
            hub.emit(event)
        }
    }
}

// MARK: - Real answers

extension XPCEngineClient: EngineAnswerChecking {
    public func checkedStatus() async throws -> EngineStatus {
        guard case .status(let status) = try await send(.status) else { throw XPCEngineError.unexpectedResponse("status") }
        return status
    }

    public func checkedSetupState() async throws -> SetupState {
        guard case .setupState(let state) = try await send(.setupState) else {
            throw XPCEngineError.unexpectedResponse("setupState")
        }
        lock.withLock { lastSetup = state }
        return state
    }

    public func checkedRecoveryStatus() async throws -> RecoveryStatus {
        guard case .recoveryStatus(let status) = try await send(.recoveryStatus) else {
            throw XPCEngineError.unexpectedResponse("recoveryStatus")
        }
        return status
    }

    public func checkedKeysStatus() async throws -> KeysStatus {
        guard case .keysStatus(let status) = try await send(.keysStatus) else {
            throw XPCEngineError.unexpectedResponse("keysStatus")
        }
        return status
    }
}

// MARK: - Key guard

extension XPCEngineClient {
    /// While the helper is not reachable every saved destination counts as unreachable: nothing is known.
    public func existingBackupKeys() async -> ExistingKeys {
        if case .existingKeys(let keys)? = try? await send(.existingBackupKeys) { return keys }
        return ExistingKeys(found: [], unreachable: await setupState().destinations.map(\.id))
    }

    public func restoreKeys(passphrase: String, recoveryIdentity: String, allowUnverifiedRecovery: Bool) async throws {
        try await expectVoid(.restoreKeys(
            passphrase: passphrase, recoveryIdentity: recoveryIdentity, allowUnverifiedRecovery: allowUnverifiedRecovery))
    }
}

// MARK: - Favourites and AI edits

extension XPCEngineClient {
    public func setFavourite(assetIDs: [Int64], isFavourite: Bool) async throws {
        try await expectVoid(.setFavourite(assetIDs: assetIDs, isFavourite: isFavourite))
    }

    public func addAIEdit(sourceID: Int64, imageFile: URL, prompt: String) async throws -> Int64 {
        guard case .assetID(let id) = try await send(.addAIEdit(sourceID: sourceID, imageFile: imageFile, prompt: prompt)) else {
            throw XPCEngineError.unexpectedResponse("addAIEdit")
        }
        return id
    }

    public func releaseAIEdits(ids: [Int64]) async throws {
        try await expectVoid(.releaseAIEdits(ids: ids))
    }
}

// MARK: - Recovery

/// `recoveryStatus` and `keysStatus` are short reads. The others read a whole backup, or wait for an upload: they have no
/// time limit here, and the engine limits every single call to a cloud.
extension XPCEngineClient {
    public func findLibrary(key: RecoveryKey) async throws -> FoundLibrary {
        guard case .foundLibrary(let found) = try await send(.findLibrary(key: key)) else {
            throw XPCEngineError.unexpectedResponse("findLibrary")
        }
        return found
    }

    public func recoverLibrary(foundID: String, copyID: String) async throws {
        try await expectVoid(.recoverLibrary(foundID: foundID, copyID: copyID))
    }

    public func recoveryStatus() async -> RecoveryStatus { (try? await checkedRecoveryStatus()) ?? .idle }

    public func testRecovery(key: RecoveryKey) async throws -> RecoveryTestResult {
        guard case .recoveryTest(let result) = try await send(.testRecovery(key: key)) else {
            throw XPCEngineError.unexpectedResponse("testRecovery")
        }
        return result
    }

    /// While the helper is not reachable: nothing is known, also not that another Mac is the active one.
    public func keysStatus() async -> KeysStatus {
        (try? await checkedKeysStatus()) ?? KeysStatus(activeMac: .init(isThisMac: true, name: nil))
    }

    public func changePassphrase(_ new: String) async throws {
        try await expectVoid(.changePassphrase(new))
    }

    public func checkPaperKey(_ text: String) async throws -> PaperKeyCheck {
        guard case .isRight(let isRight, let places) = try await send(.checkPaperKey(text)) else {
            throw XPCEngineError.unexpectedResponse("checkPaperKey")
        }
        return PaperKeyCheck(isRight: isRight, places: places)
    }

    public func takeOverLibrary(withoutNewerWork: Bool) async throws {
        try await expectVoid(withoutNewerWork ? .takeOverLibraryWithoutNewerWork : .takeOverLibrary)
    }

    public func backUpLibraryDataNow() async throws { try await expectVoid(.backUpLibraryDataNow) }
}

// MARK: - Sharing

extension XPCEngineClient {
    /// Throws while the helper is not reachable: an empty list would say that every link is gone.
    public func shares() async throws -> [ShareSummary] {
        guard case .shares(let shares) = try await send(.shares) else { throw XPCEngineError.unexpectedResponse("shares") }
        return shares
    }

    public func sharePreview(collection: String) async throws -> SharePlan {
        guard case .sharePlan(let plan) = try await send(.sharePreview(collection: collection))
        else { throw XPCEngineError.unexpectedResponse("sharePreview") }
        return plan
    }

    /// The password travels to the helper in this one request and is not kept here.
    public func createShare(collection: String, password: String?, allowsRAW: Bool) async throws -> ShareSummary {
        guard case .share(let share) = try await send(
            .createShare(collection: collection, password: password, allowsRAW: allowsRAW))
        else { throw XPCEngineError.unexpectedResponse("createShare") }
        return share
    }

    public func updateShare(id: String) async throws { try await expectVoid(.updateShare(id: id)) }
    public func stopShare(id: String) async throws { try await expectVoid(.stopShare(id: id)) }

    public func shareStorage() async throws -> ShareStorageSettings? {
        guard case .shareStorage(let settings) = try await send(.shareStorage)
        else { throw XPCEngineError.unexpectedResponse("shareStorage") }
        return settings
    }

    public func testShareStorage(_ settings: ShareStorageSettings, secret: String?) async throws -> DestinationTestResult {
        guard case .destinationTest(let result) = try await send(.testShareStorage(settings, secret: secret))
        else { throw XPCEngineError.unexpectedResponse("testShareStorage") }
        return result
    }

    public func forgetShare(id: String) async throws { try await expectVoid(.forgetShare(id: id)) }

    public func retryShareVideos(id: String) async throws { try await expectVoid(.retryShareVideos(id: id)) }
}

// MARK: - The places of a recovery

extension XPCEngineClient {
    public func connectBackupPlace(_ d: DestinationSettings, secret: String?) async throws -> DestinationTestResult {
        guard case .destinationTest(let result) = try await send(.connectBackupPlace(d, secret: secret))
        else { throw XPCEngineError.unexpectedResponse("connectBackupPlace") }
        return result
    }

    public func removeBackupPlace(id: String) async throws { try await expectVoid(.removeBackupPlace(id: id)) }
}

// MARK: - Space

extension XPCEngineClient {
    public func spaceStatus() async throws -> SpaceStatus {
        guard case .spaceStatus(let status) = try await send(.spaceStatus) else {
            throw XPCEngineError.unexpectedResponse("spaceStatus")
        }
        return status
    }

    public func setOriginalsLimit(_ bytes: Int64?) async throws { try await expectVoid(.setOriginalsLimit(bytes)) }

    public func previewOriginalsLimit(_ bytes: Int64) async throws -> SpacePreview {
        guard case .spacePreview(let preview) = try await send(.previewOriginalsLimit(bytes)) else {
            throw XPCEngineError.unexpectedResponse("previewOriginalsLimit")
        }
        return preview
    }

    /// No time limit: a download can be part of it.
    public func editSourceURL(assetID: Int64) async throws -> EditSource {
        guard case .shownFile(let source) = try await sendCancellable(.editSourceURL(assetID: assetID)) else {
            throw XPCEngineError.unexpectedResponse("editSourceURL")
        }
        return source
    }

    public func noteUse(assetIDs: [Int64]) async { try? await expectVoid(.noteUse(assetIDs: assetIDs)) }

    public func retrySmallCopies() async throws { try await expectVoid(.retrySmallCopies) }

    // MARK: - Empty card

    public func emptyCard(cardID: String, notInAlbum: Int, mark: Int) async throws -> CleanResult {
        guard case .cleanResult(let result) = try await send(.emptyCard(cardID: cardID, notInAlbum: notInAlbum, mark: mark))
        else { throw XPCEngineError.unexpectedResponse("emptyCard") }
        return result
    }
}

// MARK: - Presets

extension XPCEngineClient {
    public func savePresets(_ presets: [Preset]) async throws { try await expectVoid(.savePresets(presets)) }
    public func deletePresets(ids: [UUID]) async throws { try await expectVoid(.deletePresets(ids: ids)) }
}

// MARK: - Groups, location and many edits

extension XPCEngineClient {
    public func groupPhotos(ids: [Int64]) async throws { try await expectVoid(.groupPhotos(ids: ids)) }
    public func takeOutOfGroup(ids: [Int64]) async throws { try await expectVoid(.takeOutOfGroup(ids: ids)) }
    public func putOnTop(assetID: Int64) async throws { try await expectVoid(.putOnTop(assetID: assetID)) }

    public func setLocation(assetIDs: [Int64], place: String?) async throws {
        try await expectVoid(.setLocation(assetIDs: assetIDs, place: place))
    }

    public func saveEdits(_ edits: [SavedEdit]) async throws { try await expectVoid(.saveEdits(edits)) }
}

// MARK: - Helper probe

extension XPCEngineClient {
    /// True when the helper answers a small request (`setupState`) within `timeout`. A message to a launch agent
    /// that launchd cannot start waits with no answer and no error, so the app needs this time limit to see that
    /// the helper did not start.
    public func answers(within timeout: Duration) async -> Bool {
        guard let data = try? JSONEncoder().encode(EngineRequest.setupState) else { return false }
        let connection = connection()
        return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let once = Mutex(false)
            let finish: @Sendable (Bool) -> Void = { value in
                let first = once.withLock { done -> Bool in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: value) }
            }
            let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { finish(false) }
            let proxy = connection.remoteObjectProxyWithErrorHandler { _ in finish(false) } as? RollXPCProtocol
            guard let proxy else { return finish(false) }
            proxy.call(data) { data, _ in finish(data != nil) }
        }
    }

    /// Drops the connection and subscribes to events again on a new one (after the helper's registration
    /// changed). The streams from `events()` go on.
    public func reconnect() {
        invalidate()
        subscribeIfNeeded()
    }
}
