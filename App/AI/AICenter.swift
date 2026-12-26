import AppKit
import RollAI
import RollCore
import RollEngine

/// The AI edits of the whole app: the key, the image model, and the sessions, also the one whose answer is still on its
/// way when its photo is closed. The black screen and the settings use it.
@MainActor
final class AICenter {
    typealias MakeModel = @Sendable (OpenRouterKey) -> any AIImageModel

    private unowned let environment: AppEnvironment
    let keys: any OpenRouterKeyStoring
    private let model: MakeModel
    /// Asks OpenRouter about a new key.
    let checkKey: AIKeyModel.Check
    /// By the id of the original. Only those that still have work.
    private var sessions: [Int64: AISession] = [:]
    /// The last edit of the photo is being saved: a question waits for it.
    private var saving: Task<Void, Never>?

    init(
        environment: AppEnvironment, keys: any OpenRouterKeyStoring, model: @escaping MakeModel,
        checkKey: @escaping AIKeyModel.Check = { try await OpenRouterKey.check($0) }
    ) {
        self.environment = environment
        self.keys = keys
        self.model = model
        self.checkKey = checkKey
    }

    /// The real image model with the key of the keychain. The preview engine has neither: it works without a network and
    /// costs nothing. Tests give their own, and an engine that nobody knows gets no key.
    convenience init(environment: AppEnvironment) {
        #if DEBUG
        if environment.engine is PreviewEngine {
            let made = DevLaunchOptions.previewAI()
            self.init(environment: environment, keys: made.keys, model: made.model) { _ in OpenRouterKeyInfo() }
            return
        }
        #endif
        let isReal = environment.engineMode == .helper || environment.engine is Engine
        self.init(
            environment: environment, keys: isReal ? OpenRouterKeyStore() : InMemoryKeyStore(),
            model: { OpenRouterImageModel(key: $0) })
    }

    // MARK: Sessions

    /// The session of a photo or of one of its AI edits; nil when the photo is not in the library. One whose answer is on
    /// its way goes on. `editIsSaved`: the edit that the user still sees change.
    func open(assetID: Int64, editIsSaved: Task<Void, Never>? = nil) -> AISession? {
        guard let family = try? Self.family(of: assetID, in: environment.catalog),
              family.pictures.contains(where: { $0.id == assetID })
        else { return nil }
        saving = editIsSaved
        if let session = sessions[family.originalID] {
            session.reopen(with: family, shownID: assetID)
            return session
        }
        let session = AISession(family: family, shownID: assetID, work: work()) { [weak self] session, news in
            self?.tell(session, news)
        }
        sessions[family.originalID] = session
        return session
    }

    /// The user left the black screen. The session stays until its last answer is saved.
    func close(_ session: AISession) {
        session.close()
        Task { [weak self] in
            await session.settle()
            guard let self, session.isDone, sessions[session.originalID] === session else { return }
            sessions[session.originalID] = nil
        }
    }

    /// The original first, then its AI edits.
    nonisolated static func family(of id: Int64, in catalog: Catalog) throws -> AISession.Family {
        let assets = try catalog.family(of: id), originalID = try catalog.original(of: id).id ?? id
        let edited = try catalog.editedAspectRatios()
        return AISession.Family(originalID: originalID, pictures: assets.compactMap { asset in
            asset.id.map {
                FamilyRow.Picture(
                    id: $0, contentHash: asset.contentHash, aspect: LibraryContent.aspect(asset, edited: edited),
                    prompt: asset.aiPrompt)
            }
        })
    }

    // MARK: The end of the app

    var holdsEdits: Bool { sessions.values.contains { !$0.held.isEmpty } }

    /// Starts every backup that waits. What the engine does not hear now, it does by itself after an hour or at its next
    /// start.
    func releaseAll() async {
        for session in sessions.values { await session.release() }
    }

    // MARK: Work

    private func work() -> AISession.Work {
        let engine = environment.engine, keys = keys, model = model
        let catalog: @Sendable () async -> Catalog? = { [weak environment] in await environment?.catalog }
        let saved: @Sendable () async -> Void = { [weak self] in await self?.saving?.value }
        return AISession.Work(
            family: { id in
                guard let catalog = await catalog() else { throw CancellationError() }
                return try Self.family(of: id, in: catalog)
            },
            hasKey: { await Self.hasKey(keys) },
            make: { attempt in
                let key = try await Self.key(keys)
                await saved()
                guard let catalog = await catalog(), let asset = try catalog.asset(id: attempt.sourceID)
                else { throw AIEditError.unreadablePicture }
                let url = try await engine.originalURL(assetID: attempt.sourceID)
                let recipe = try await engine.edit(assetID: attempt.sourceID) ?? EditRecipe()
                return try await Self.make(attempt, of: asset, url: url, recipe: recipe, model: model(key))
            },
            add: { try await engine.addAIEdit(sourceID: $0, imageFile: $1, prompt: $2) },
            release: { try await engine.releaseAIEdits(ids: $0) },
            delete: { try await engine.deleteAssets(ids: $0) },
            restore: { try await engine.restoreAssets(ids: $0) })
    }

    /// Whether there is a key. It never shows the keychain's question.
    @concurrent
    nonisolated static func hasKey(_ keys: any OpenRouterKeyStoring) async -> Bool {
        do { return try keys.lastFour() != nil } catch { return error as? OpenRouterKeyStoreError == .needsPermission }
    }

    /// The key itself, only for a question to the AI. macOS may ask the user.
    @concurrent
    private nonisolated static func key(_ keys: any OpenRouterKeyStoring) async throws -> OpenRouterKey {
        guard let key = try keys.read(mayAsk: true) else { throw AIEditError.noKey }
        return key
    }

    /// The long edge of the painted part that goes to the AI. Its edge is soft anyway.
    private nonisolated static let maskEdge = 2048

    @concurrent
    private nonisolated static func make(
        _ attempt: AISession.Attempt, of asset: Asset, url: URL, recipe: EditRecipe, model: any AIImageModel
    ) async throws -> URL {
        let picture = try await AIStartPicture.load(url: url, recipe: recipe)
        let result = try await AIEditor(model: model).run(AIEditRequest(
            image: picture, mask: attempt.mask?.image(longEdge: maskEdge), instruction: attempt.prompt))
        let file = FileManager.default.temporaryDirectory.appending(path: "Album-AI-\(UUID().uuidString).jpg")
        try AIEditFile.write(
            result, to: file, captureDate: asset.captureDate, timeZoneOffsetSeconds: asset.timeZoneOffsetSeconds,
            cameraModel: asset.cameraModel)
        return file
    }

    // MARK: Messages

    private func tell(_ session: AISession, _ news: AISession.News) {
        let toasts = environment.toasts
        switch news {
        case .ready(let id):
            toasts.show("The AI edit is ready", action: ToastCenter.Action(title: "Show") { [weak environment] in
                guard let environment else { return }
                let context = if case .photo(_, let context) = environment.route { context } else { SearchQuery() }
                environment.openPhoto(id, context: context)
            })
        case .failedAlone(let message): toasts.show("The AI edit did not work. \(message)")
        case .deleted(let undo): toasts.show("AI edit deleted", undo: undo)
        case .text(let text): toasts.show(text)
        }
    }
}
