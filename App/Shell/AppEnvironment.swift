import Foundation
import Observation
import os
import RollCore
import RollEngine
import RollIngest

/// Shared state of the app window: the engine, the read-only catalog, the route and the
/// latest engine status.
///
/// `EngineSelection.make()` chooses the engine (preview, XPC helper, or in-process engine) before
/// this is made. The catalog and thumbnails come from the engine's `catalogPath`, or from
/// `ROLL_DEV_CATALOG` / `ROLL_DEV_THUMBS` when they are set in a Debug build (see `scripts/seed-dev-library.sh`).
/// Without a catalog file the library is empty.
///
/// Safety texts ("safe", "in both backups") come only from the engine: `importStatus` (per
/// card) and `FileBackupState.fullyBackedUp` (per file). The setup screens use `setup`.
@MainActor
@Observable
final class AppEnvironment {
    let engine: any RollEngineAPI
    /// How the app reaches the engine (logged at launch).
    let engineMode: EngineSelection.Mode
    /// Debug only: the in-process engine runs on this `ROLL_APP_SUPPORT` folder.
    let devDataFolder: URL?
    /// The helper waits for the user to allow it in System Settings → Login Items.
    var helperNeedsApproval: Bool
    /// The helper did not start, also after the app registered it again (`HelperRepair`), or it stopped
    /// answering; nil otherwise. Set through `helperDidNotAnswer`, cleared by the next real answer.
    private(set) var helperProblem: String?
    /// How often the app asks again while `helperProblem` is shown.
    @ObservationIgnored var helperRecheckInterval: Duration = .seconds(15)
    /// The app restarted a helper that ran another build, once per launch (`HelperLaunchCheck`).
    @ObservationIgnored var restartedStaleHelper = false
    /// Why the engine could not start (`UnavailableEngine`); nil when it runs.
    var engineFailure: String? { (engine as? UnavailableEngine)?.reason }
    /// The first run may open by itself only when the engine can answer: not while the helper
    /// waits for approval, and not when the engine could not start.
    /// In helper mode, not before the helper answered (`HelperRepair`): an unreachable helper's
    /// `setupState` is "nothing set up", which is not the truth.
    var mayShowFirstRun: Bool { !helperNeedsApproval && engineFailure == nil && helperProblem == nil && helperAnswered }
    /// False in helper mode until the launch check saw the helper answer; true in the other modes.
    var helperAnswered: Bool
    /// What the engine has set up (keys, destinations); nil until the first answer.
    private(set) var setup: SetupState?
    /// The engine's import status of the card that `importSession` follows; nil before the
    /// first answer, without a session, or when the engine does not know the card.
    private(set) var importStatus: CardImportStatus?
    /// The catalog, opened read-only. An empty in-memory catalog until the file exists.
    private(set) var catalog: Catalog
    /// False while `catalog` is the empty stand-in (no catalog file yet, or it failed to open).
    private(set) var hasCatalogFile: Bool
    /// Why the catalog file exists but could not be opened; nil when it opened or is missing.
    /// The library shows this text instead of the "no photos yet" state.
    private(set) var catalogError: String?
    /// The engine did not open the catalog file yet, or did not migrate it from the last version of the app yet.
    /// `catalog` is the empty stand-in for this moment: the pages say that the library gets ready, never that it is empty.
    /// The app looks again on its own (`waitForCatalog`).
    private(set) var catalogWaits = false
    var route: Route
    let paths: LibraryPaths
    let thumbnails: ThumbnailLoader

    private(set) var status: EngineStatus?
    private(set) var backupProgress: BackupProgress = .idle
    /// Mounted camera cards, in the order they arrived.
    private(set) var cards: [CardSummary] = []
    /// Goes up by one on every `.assetsChanged`. Views that show catalog data re-query on it,
    /// because a read-only catalog sees no change notifications from the engine's process.
    private(set) var libraryRevision = 0
    /// Goes up by one when the user asks for the search field (⌘K).
    private(set) var searchFocusRequest = 0
    /// Where Esc goes from the photo view.
    private(set) var photoReturnRoute: Route?
    /// The sidebar, the top bar and the message at the bottom of the window.
    let shell = ShellState()
    let toasts = ToastCenter()
    /// The edit that ⌘C took (`App/Photo`).
    let editClipboard = EditClipboard()
    /// The pastes of the library that ⌘Z takes back.
    let pastes: PasteHistory
    /// The edits that are not saved yet, of the photo view and of the importer (`App/Photo`).
    let unsavedEdits = UnsavedEdits()
    /// The presets of the edit panel, in the photo view and in the importer.
    @ObservationIgnored lazy var presets = DevLaunchOptions.presets(PresetsModel(
        store: LibraryPresetStore(catalog: { [weak self] in self?.catalog }, engine: engine), toasts: toasts,
        defaults: DevLaunchOptions.remembersEdit ? .standard : nil))
    /// The AI edits (`App/AI`).
    @ObservationIgnored lazy var ai = AICenter(environment: self)
    /// The links to albums (`App/Sharing`).
    @ObservationIgnored lazy var sharing = ShareCenter(engine: engine, toasts: toasts)
    /// The keys, the active Mac, and a library that comes back (`App/Recovery`).
    @ObservationIgnored lazy var recovery = RecoveryCenter(environment: self)
    /// The albums, newest photo first, with the picture of each (`refreshAlbums`).
    private(set) var albums: [Album] = []
    /// The add-to-album list is open for these photos; empty ids make a new album.
    var albumPrompt: AlbumPrompt?
    /// "Save as JPG" is open for these photos of the library (`exportPhotos`); empty: it is closed.
    var photosToExport: [Int64] = []
    /// The photos that are dragged now, from the start of the drag to its end. A drop on an album in the sidebar
    /// adds them.
    var draggedAssets: [Int64] = [] {
        didSet { if draggedAssets.isEmpty != oldValue.isEmpty { shell.opensForDrag = !draggedAssets.isEmpty } }
    }
    /// The target row height of library grids (pinch, − and + change it), kept between launches.
    var libraryRowHeight: Double = LibraryZoom.load()

    // MARK: Task 8 state (import, backup, first run)

    /// The latest import progress (the copy to this Mac before the backup stages start).
    private(set) var importProgress: ImportProgress?
    /// The import that the backup screen follows; nil before the first "Back up".
    var importSession: ImportSession?
    /// True while the first-run panes cover the window.
    var showsFirstRun = false
    /// The user chose "Set up later": do not show the first run again in this session.
    var firstRunPostponed = false

    /// The first run goes, and does not open again by itself: after a recovery the last answer of the engine can still be "no keys".
    func endFirstRun() {
        firstRunPostponed = true
        showsFirstRun = false
    }

    /// The key setup of the first run and the settings. One model, so an unconfirmed
    /// recovery key survives a change of screen; the window blocks the rail while it shows one.
    let keysSetup: KeysSetupModel
    /// One model, so a choice also ends what an earlier one still waits for when the user left the settings between them.
    let space: SpaceModel

    // MARK: Finder folder state

    /// The Finder folder (File Provider domain "Roll") was added at this launch; only then the app signals it.
    private(set) var finderFolderAdded = false
    /// Why the Finder folder could not be added or opened; nil when it works.
    private(set) var finderProblem: String?

    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var helperRecheckTask: Task<Void, Never>?
    @ObservationIgnored private var catalogTask: Task<Void, Never>?
    @ObservationIgnored private let helperRecheck = Coalescer()
    @ObservationIgnored private let finderSignal = Coalescer()
    @ObservationIgnored private let setupRefresh = Coalescer()
    @ObservationIgnored private let statusRefresh = Coalescer()
    @ObservationIgnored private let albumRefresh = Coalescer()

    init(
        engine: any RollEngineAPI = PreviewEngine(),
        route: Route = .library(SearchQuery()),
        paths: LibraryPaths? = nil,
        mode: EngineSelection.Mode? = nil,
        helperNeedsApproval: Bool = false,
        devDataFolder: URL? = nil
    ) {
        self.engine = engine
        engineMode = mode ?? (engine is PreviewEngine ? .preview : .inProcess)
        helperAnswered = engineMode != .helper
        self.helperNeedsApproval = helperNeedsApproval
        self.devDataFolder = devDataFolder
        self.route = route
        let paths = paths ?? LibraryPaths.resolve(
            engineCatalog: engine.catalogPath, engineHasCopy: (engine as? PreviewEngine)?.library != nil)
        self.paths = paths
        keysSetup = KeysSetupModel(defaults: Self.keysDefaults(for: engine, devData: devDataFolder != nil))
        space = SpaceModel(engine: engine)
        pastes = PasteHistory(engine: engine, toasts: toasts)
        thumbnails = ThumbnailLoader(directory: paths.thumbnails)
        switch Self.openCatalog(at: paths.catalog, for: engine) {
        case .opened(let opened):
            catalog = opened
            hasCatalogFile = true
            catalogError = nil
        case .missing:
            catalog = Self.emptyCatalog()
            hasCatalogFile = false
            catalogError = nil
        case .waiting:
            catalog = Self.emptyCatalog()
            hasCatalogFile = false
            catalogError = nil
            catalogWaits = true
            Self.log.notice("The catalog waits for the engine")
        case .failed(let message):
            catalog = Self.emptyCatalog()
            hasCatalogFile = false
            catalogError = message
            Self.log.error("Cannot open the catalog at \(paths.catalog.path, privacy: .public): \(message, privacy: .public)")
        }
    }

    private static let log = Logger(subsystem: "app.roll.Roll", category: "catalog")

    /// Subscribes to engine events and loads the first status. Call once.
    func start() {
        guard eventsTask == nil else { return }
        refreshAlbums()
        sharing.refresh()
        waitForCatalog()
        let engine = engine
        eventsTask = Task { [weak self] in
            async let status = Self.realStatus(engine)
            async let cards = engine.cards()
            async let progress = engine.backupProgress()
            let (initialStatus, initialCards, initialProgress) = await (status, cards, progress)
            // Without an answer the launch check asks again (`reloadEngineState`).
            if let initialStatus { self?.status = initialStatus }
            self?.cards = initialCards
            self?.backupProgress = initialProgress
            self?.refreshSetup()
            self?.recovery.refresh()
            for await event in engine.events() {
                guard let self else { return }
                self.handle(event)
            }
        }
    }

    func stop() {
        eventsTask?.cancel()
        eventsTask = nil
        catalogTask?.cancel()
        catalogTask = nil
    }

    // MARK: Navigation

    func openPhoto(_ assetID: Int64, context: SearchQuery) {
        if case .photo = route {} else { photoReturnRoute = route }
        route = .photo(assetID, context: context)
    }

    func closePhoto() {
        guard case .photo(_, let context) = route else { return }
        route = photoReturnRoute ?? .library(context)
        photoReturnRoute = nil
    }

    func focusSearch() {
        searchFocusRequest += 1
    }

    /// Starts following an import: clears the progress of an earlier import, so the backup
    /// screen does not see it as finished.
    func beginImport(_ session: ImportSession) {
        importSession = session
        if !session.cleanOnly { leftReviews[session.cardID] = nil }
        // A new flow of a card replaces that card's parked session.
        if session.source == .card, parkedCardSession?.cardID == session.cardID { parkedCardSession = nil }
        // Progress of this import may have arrived before the engine's call returned: keep it. A finished progress of
        // a card is from an earlier import of that card; a drop's id is new for each drop.
        if let progress = importProgress, progress.cardID == session.cardID,
           !progress.finished || session.source == .files {
            followImport(progress, before: nil)
        } else {
            importProgress = nil
        }
        // "Clean card" imports nothing: a backup that runs goes on, with its numbers.
        if !session.cleanOnly { backupProgress = .idle }
        importStatus = nil
        refreshImportStatus()
    }

    // MARK: Engine truth

    /// Asks the engine for status, cards, progress and setup again, and returns when they are here (after the
    /// launch check of the helper: answers from before it may be "not reachable" fallbacks).
    ///
    /// Returns true only for a real answer. An engine that can answer with stand-ins (`EngineAnswerChecking`: the
    /// helper, which may not answer in time) is asked with the calls that throw instead; without its answer nothing
    /// changes and the result is false, so the first-run gate never opens on "nothing set up" that nobody said.
    /// A real answer also clears `helperProblem`.
    @discardableResult
    func reloadEngineState() async -> Bool {
        let engine = engine
        async let cards = engine.cards()
        async let progress = engine.backupProgress()
        async let answer = Self.realAnswer(engine)
        let (newCards, newProgress, real) = await (cards, progress, answer)
        guard let real else { return false }
        status = real.status
        self.cards = newCards
        backupProgress = newProgress
        setup = real.setup
        // The first answer about the links can be the stand-in of a helper that was not there yet.
        sharing.refresh()
        recovery.refresh()
        helperAnswerArrived()
        return true
    }

    /// The engine's status and setup, or nil when it did not really answer.
    nonisolated private static func realAnswer(
        _ engine: any RollEngineAPI
    ) async -> (status: EngineStatus, setup: SetupState)? {
        if let checking = engine as? any EngineAnswerChecking {
            do {
                async let status = checking.checkedStatus()
                async let setup = checking.checkedSetupState()
                return try await (status, setup)
            } catch {
                return nil
            }
        }
        async let status = engine.status()
        async let setup = engine.setupState()
        return await (status, setup)
    }

    nonisolated private static func realStatus(_ engine: any RollEngineAPI) async -> EngineStatus? {
        guard let checking = engine as? any EngineAnswerChecking else { return await engine.status() }
        return try? await checking.checkedStatus()
    }

    // MARK: Helper answers

    /// The helper did not answer: the window shows `message`, and the app asks again every
    /// `helperRecheckInterval` (and at the next engine event) until a real answer clears it.
    func helperDidNotAnswer(_ message: String) {
        helperProblem = message
        guard helperRecheckTask == nil else { return }
        helperRecheckTask = Task { [weak self] in
            while let interval = self?.helperRecheckInterval, self?.helperProblem != nil {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                self?.recheckHelper()
            }
        }
    }

    /// Asks the helper again (coalesced) while `helperProblem` is shown.
    private func recheckHelper() {
        guard helperProblem != nil else { return }
        helperRecheck.run { [weak self] in
            _ = await self?.reloadEngineState()
        }
    }

    /// A real answer: the problem banner goes, and in helper mode the first-run gate may open (unless macOS still
    /// waits for the approval in Login Items).
    private func helperAnswerArrived() {
        guard helperProblem != nil else { return }
        helperProblem = nil
        helperRecheckTask?.cancel()
        helperRecheckTask = nil
        if !helperNeedsApproval { helperAnswered = true }
    }

    /// Asks the engine for `setup` again (coalesced: one request at a time, one more if asked meanwhile). Without a real answer
    /// the last one stays: "nothing set up" is also the stand-in of a helper that is silent.
    func refreshSetup() {
        let engine = engine
        setupRefresh.run { [weak self] in
            if let state = try? await engine.realSetupState() { self?.setup = state }
        }
    }

    /// Asks the engine for the import status of the session's card again (coalesced).
    func refreshImportStatus() {
        let engine = engine
        statusRefresh.run { [weak self] in
            guard let cardID = self?.importSession?.cardID else {
                self?.importStatus = nil
                return
            }
            let status = await engine.importStatus(cardID: cardID)
            // The session may have moved on to another card meanwhile.
            guard let self, importSession?.cardID == cardID else { return }
            defer { sayCardNews() }
            // While the card is out, keep the last answer: its files are no less safe because the
            // card left (an engine may stop knowing a removed card).
            if status == nil, importStatus != nil, !sessionCardIsMounted { return }
            importStatus = status
            if importSession?.question != EmptyCardChoice(status) { closeEmptyCardQuestion() }
        }
    }

    /// The question is about the files on one card: with other numbers, other files or after the card was out, the user reads
    /// the new numbers first. While the files go, the numbers change, and the page stays.
    private func closeEmptyCardQuestion() {
        guard importSession?.question != nil, importSession?.clean != .cleaning else { return }
        importSession?.question = nil
    }

    /// Says once per import that the card can go, or how many photos did not come in.
    private func sayCardNews() {
        guard let session = importSession, !session.saidCardNews,
              let news = BackupTexts.cardNews(session: session, progress: importProgress, status: importStatus)
        else { return }
        importSession?.saidCardNews = true
        toasts.show(news)
    }

    /// True when the card of the session is mounted now.
    var sessionCardIsMounted: Bool {
        guard let cardID = importSession?.cardID else { return false }
        return cards.contains { $0.id == cardID }
    }

    // MARK: Events

    private func handle(_ event: EngineEvent) {
        // Events come from the engine itself: a helper that sends them answers again.
        if helperProblem != nil { recheckHelper() }
        switch event {
        case .cardInserted(let card):
            // Sent again with the same id when the counts change: replace the summary.
            if let index = cards.firstIndex(where: { $0.id == card.id }) {
                cards[index] = card
            } else {
                cards.append(card)
            }
            refreshImportStatus()
        case .cardRemoved(let id):
            cards.removeAll { $0.id == id }
            leftReviews[id] = nil
            if importSession?.cardID == id { closeEmptyCardQuestion() }
            if case .importReview(let cardID) = route, cardID == id {
                route = .library(SearchQuery())
            }
            refreshImportStatus()
        case .importProgress(let progress):
            followImport(progress, before: importProgress)
            importProgress = progress
            refreshImportStatus()
        case .backupProgress(let progress):
            backupProgress = progress
            refreshImportStatus()
        case .statusChanged(let status):
            self.status = status
            // Sent after keys are made and destinations are saved or tested.
            refreshSetup()
            refreshImportStatus()
        case .assetsChanged:
            reopenCatalogIfNeeded()
            libraryRevision += 1
            refreshAlbums()
            sharing.refresh()
            signalFinderFolder()
        case .thumbnailsChanged(let hashes):
            // The engine wrote these thumbnail files again (an edit, or stale thumbnails made later): drop the
            // decoded copies; the `.assetsChanged` that follows loads them again.
            for hash in hashes { thumbnails.invalidate(hash: hash) }
        case .recoveryChanged:
            // After a recovery the engine has keys, and another Mac can have become the active one.
            recovery.refresh()
            refreshSetup()
        case .sharesChanged:
            sharing.refresh()
        case .spaceChanged:
            // The settings page asks the engine itself.
            break
        }
    }

    /// The engine changed the library: open the catalog file if it was missing or failed.
    /// A failure that repeats is kept, and logged only when its text changes.
    private func reopenCatalogIfNeeded() {
        guard !hasCatalogFile else { return }
        switch Self.openCatalog(at: paths.catalog, for: engine) {
        case .opened(let opened):
            catalog = opened
            hasCatalogFile = true
            catalogError = nil
            catalogWaits = false
        case .missing:
            catalogError = nil
            catalogWaits = false
        case .waiting:
            catalogError = nil
            catalogWaits = true
            waitForCatalog()
        case .failed(let message):
            catalogWaits = false
            if message != catalogError {
                Self.log.error("Cannot open the catalog at \(self.paths.catalog.path, privacy: .public): \(message, privacy: .public)")
            }
            catalogError = message
        }
    }

    /// Looks at a waiting catalog again until the engine migrated it: soon at first, then every few seconds (the helper can
    /// need the user's approval before it starts). The library then shows.
    private func waitForCatalog() {
        guard catalogWaits, catalogTask == nil else { return }
        catalogTask = Task { [weak self] in
            var pause = Duration.milliseconds(250)
            while self?.catalogWaits == true {
                try? await Task.sleep(for: pause)
                guard !Task.isCancelled else { return }
                pause = min(pause * 1.5, .seconds(3))
                self?.lookAtWaitingCatalog()
            }
            self?.catalogTask = nil
        }
    }

    private func lookAtWaitingCatalog() {
        // An event of the engine can have opened it meanwhile.
        guard catalogWaits else { return }
        reopenCatalogIfNeeded()
        guard !catalogWaits else { return }
        libraryRevision += 1
        refreshAlbums()
    }

    /// Handles one engine event (tests drive this directly).
    func handleForTesting(_ event: EngineEvent) { handle(event) }

    // MARK: - Import cancel and drag-in

    /// Keeps the session's counts with the engine's progress: a drop learns its file count from it, and the last
    /// event of a cancelled import says what stayed.
    private func followImport(_ progress: ImportProgress, before: ImportProgress?) {
        guard var session = importSession, session.cardID == progress.cardID else { return }
        if progress.finished, progress.cancelled, session.cancelOutcome == nil {
            let previous = before.flatMap { $0.cardID == progress.cardID ? $0 : nil }
            session.cancelOutcome = BackupTexts.cancelOutcome(final: progress, before: previous)
            session.keptCount = BackupTexts.filesInRoll(progress)
            session.keptBytes = progress.bytesTotal
            if session.keptCount == 0 {
                // Nothing is in Roll: no backup to follow and nothing to clean. The flow ends, and the card goes back
                // to its review.
                session.clean = .closed
                if route == .backup {
                    let mounted = session.source == .card && cards.contains { $0.id == session.cardID }
                    route = mounted ? .importReview(cardID: session.cardID) : .library(SearchQuery())
                }
            }
        } else if session.source == .files, session.cancelOutcome == nil {
            session.keptCount = max(0, progress.total - progress.duplicates)
            session.keptBytes = progress.bytesTotal
        }
        if session != importSession { importSession = session }
    }

    /// "Cancel import": the engine stops the copy of the session's import and returns when it stopped.
    func cancelImport() async throws {
        guard let importID = importSession?.cardID else { return }
        try await engine.cancelImport(importID: importID)
    }

    /// True when a drop of files on the window starts an import: on the library, people and collections screens,
    /// while nothing covers the window and the engine runs.
    var acceptsFileDrops: Bool {
        guard !showsFirstRun, recovery.flow == nil, engineFailure == nil, !keysSetup.holdsUnconfirmedKey else { return false }
        switch route {
        case .library, .collection, .person, .collections, .people: return true
        default: return false
        }
    }

    /// A card's session that a drop replaced after its copy ended (its backup or clean-card step goes on).
    private(set) var parkedCardSession: ImportSession?

    /// The card tab of `cardID`: brings back its parked session, so the backup screen and the clean-card sheet
    /// follow that card again. True when the card tab shows the backup screen. While a drop is still copied, the
    /// card stays parked and the backup screen shows the drop (it can still be cancelled).
    func resumeCardSession(for cardID: String) -> Bool {
        // A drop is refused while a card is copied, so the copy of a parked session ended.
        guard let parked = parkedCardSession,
              BackupTexts.cardTabShowsBackup(parked, cardID: cardID, card: cards.first { $0.id == cardID }, copied: true)
        else { return false }
        if let current = importSession, current.source == .files, BackupTexts.isCopying(importProgress, session: current) {
            return true
        }
        parkedCardSession = nil
        beginImport(parked)
        return true
    }

    /// True when the card tab of `cardID` shows the backup screen and not the review.
    func cardShowsBackup(_ cardID: String) -> Bool {
        let copied = importProgress.map { $0.cardID == cardID && $0.finished } ?? false
        return BackupTexts.cardTabShowsBackup(
            importSession, cardID: cardID, card: cards.first { $0.id == cardID }, copied: copied)
            || resumeCardSession(for: cardID)
    }

    /// The reviews that the user left before the import, by card: the piles and the albums are there when the review
    /// opens again. One goes when its import starts or its card leaves (a formatted card can use the same names again).
    @ObservationIgnored private var leftReviews: [String: ImportSelection] = [:]

    func keepReview(_ selection: ImportSelection, cardID: String) { leftReviews[cardID] = selection }
    func leftReview(cardID: String) -> ImportSelection? { leftReviews[cardID] }

    /// True while the app and the engine look for the photos and videos in a drop (the window says so).
    private(set) var lookingForDroppedFiles = false

    /// Imports dropped files and folders without the review and opens the backup screen. Returns why the import
    /// did not start, or nil when it started or the user declined it.
    ///
    /// Refused while a card import is active (its session would be lost). A drop of more than `askAbove` photos and
    /// videos (counted by name) asks `confirm` first.
    func importDroppedFiles(
        _ urls: [URL], askAbove: Int = BackupTexts.largeDropThreshold,
        confirm: @MainActor (Int) async -> Bool = { _ in true }
    ) async -> String? {
        // Only while the card's files are still copied to this Mac: the engine runs one import at a time.
        if let session = importSession, session.source == .card, BackupTexts.isCopying(importProgress, session: session) {
            return BackupTexts.cardImportActive
        }
        lookingForDroppedFiles = true
        defer { lookingForDroppedFiles = false }
        let count = await Task.detached(priority: .userInitiated) { DroppedFiles.count(urls) }.value
        if count > askAbove {
            lookingForDroppedFiles = false
            guard await confirm(count) else { return nil }
            lookingForDroppedFiles = true
        }
        do {
            let importID = try await engine.startFileImport(urls: urls)
            // A card session that still backs up or waits for its clean-card step is kept for the card tab.
            if let session = importSession, session.source == .card, session.isActive, session.cancelOutcome == nil {
                parkedCardSession = session
            }
            beginImport(.files(importID: importID))
            route = .backup
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// The circle in the sidebar and the words next to it.
    var backupWords: BackupWords {
        BackupWords.make(
            // Without the library nobody knows what "all" is.
            status: catalogWaits ? nil : status, progress: backupProgress, importProgress: importProgress,
            libraryCount: libraryCount, recovery: recovery.status)
    }

    /// Photos and videos in the library, without Recently Deleted.
    private(set) var libraryCount = 0

    // MARK: - Albums

    /// Reads the albums again after a library change (coalesced, off the main thread).
    func refreshAlbums() {
        albumRefresh.run { [weak self] in
            guard let catalog = self?.catalog else { return }
            let (loaded, count) = await Task.detached(priority: .userInitiated) {
                (Album.load(from: catalog), (try? catalog.assetCount()) ?? 0)
            }.value
            guard let self, self.catalog === catalog else { return }
            if loaded != albums { albums = loaded }
            if count != libraryCount { libraryCount = count }
        }
    }

    /// Adds photos to an album (a name without an album makes one) and shows what happened, with Undo. Undo takes
    /// out only the photos that were not in the album before.
    func addToAlbum(_ ids: [Int64], name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !ids.isEmpty else { return }
        let engine = engine, catalog = catalog
        Task {
            let before = await Task.detached(priority: .userInitiated) { () -> (isNew: Bool, inside: Set<Int64>) in
                let isNew = !((try? catalog.collections()) ?? []).contains { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                let assets = (try? catalog.search(SearchQuery(tokens: [.collection(name)]))) ?? []
                return (isNew, Set(assets.compactMap(\.id)))
            }.value
            let added = ids.filter { !before.inside.contains($0) }
            guard !added.isEmpty else {
                toasts.show("Already in \(name)")
                return
            }
            do {
                try await engine.addToCollection(assetIDs: added, name: name)
            } catch {
                toasts.show(error.localizedDescription)
                return
            }
            toasts.show("\(Formats.count(added.count, "photo")) added to \(name)") { [weak self] in
                self?.takeOut(added, of: name, deletingIfEmpty: before.isNew)
            }
        }
    }

    private func takeOut(_ ids: [Int64], of name: String, deletingIfEmpty: Bool) {
        let engine = engine
        Task {
            do {
                try await engine.removeFromCollection(assetIDs: ids, name: name, deletingIfEmpty: deletingIfEmpty)
            } catch {
                toasts.show(error.localizedDescription)
            }
        }
    }

    /// Makes an empty album and opens it.
    func makeAlbum(named name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let engine = engine
        Task {
            do {
                try await engine.addToCollection(assetIDs: [], name: name)
                route = .collection(name)
            } catch {
                toasts.show(error.localizedDescription)
            }
        }
    }

    // MARK: - Edits

    /// An edit was saved or reverted and the engine wrote the photo's thumbnails again: drop the
    /// decoded copies, then let every view load them again.
    func thumbnailsChanged(contentHash: String) {
        thumbnails.invalidate(hash: contentHash)
        libraryRevision += 1
    }

    // MARK: - Finder folder

    /// The Finder folder reads through RollHelper, so it exists in helper mode only.
    var finderFolderAvailable: Bool { engineMode == .helper }

    /// Adds the Finder folder at launch, in helper mode (`AppDelegate`; never in the app tests).
    func registerFinderFolder() {
        guard finderFolderAvailable else { return }
        Task { [weak self] in
            let problem = await FinderDomain.add()
            self?.finderProblem = problem
            self?.finderFolderAdded = problem == nil
            // Changes made while Roll was closed (the helper imports alone): list the folder again once.
            if problem == nil, let disabled = await FinderDomain.signalChanges() {
                self?.finderProblem = disabled
                self?.finderFolderAdded = false
            }
        }
    }

    /// Opens the Finder folder in Finder (the link in the settings).
    func openFinderFolder() {
        guard finderFolderAvailable else { return }
        Task { [weak self] in
            if let self, !finderFolderAdded {
                // The launch's add failed or has not finished: try once more first.
                finderProblem = await FinderDomain.add()
                finderFolderAdded = finderProblem == nil
                guard finderFolderAdded else { return }
                if let disabled = await FinderDomain.signalChanges() {
                    finderProblem = disabled
                    finderFolderAdded = false
                    return
                }
            }
            let problem = await FinderDomain.open()
            self?.finderProblem = problem
        }
    }

    /// The library changed: the extension lists the folder again (coalesced).
    private func signalFinderFolder() {
        guard finderFolderAdded else { return }
        finderSignal.run { await FinderDomain.signalChanges() }
    }

    /// The preview engine's keys are fake: keep their state apart from the real one, and
    /// forget it at each launch. Keys of dev data (`ROLL_APP_SUPPORT`) are kept apart too.
    private static func keysDefaults(for engine: any RollEngineAPI, devData: Bool) -> UserDefaults {
        if devData, let defaults = UserDefaults(suiteName: "app.roll.Roll.dev") { return defaults }
        guard engine is PreviewEngine else { return .standard }
        let suite = "app.roll.Roll.preview"
        guard let defaults = UserDefaults(suiteName: suite) else { return .standard }
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    /// The result of opening the catalog file.
    enum CatalogOpening {
        case opened(Catalog)
        /// No file at the path yet (a new library): the library is empty.
        case missing
        /// The engine must open the file first: nobody has it open, or it is from an older version.
        case waiting
        /// The file exists but cannot be opened (damaged, no permission, …).
        case failed(String)
    }

    /// Opens the catalog read-only. Only a missing file counts as an empty library; any
    /// other failure is reported.
    static func openCatalog(at url: URL) -> CatalogOpening {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        // Asked before and after: the engine can open or close the file at any moment.
        let atRest = Catalog.isAtRest(path: url)
        do {
            let catalog = try Catalog.openReadOnly(path: url)
            // Its tables do not have what this version reads.
            guard try catalog.isUpToDate() else { return .waiting }
            // Opening is lazy: read once so a damaged file fails here, not in a view.
            _ = try catalog.search(SearchQuery(), limit: 1)
            return .opened(catalog)
        } catch {
            if atRest || Catalog.isAtRest(path: url) { return .waiting }
            return .failed(String(describing: error))
        }
    }

    /// The same, for an engine: one that cannot start never opens a waiting file, so its reason is what the user reads.
    private static func openCatalog(at url: URL, for engine: any RollEngineAPI) -> CatalogOpening {
        let opening = openCatalog(at: url)
        if case .waiting = opening, let failed = engine as? UnavailableEngine { return .failed(failed.reason) }
        return opening
    }

    /// The stand-in while there is no readable catalog file. The in-memory catalog only
    /// fails to open when SQLite itself is broken.
    private static func emptyCatalog() -> Catalog {
        try! Catalog.inMemory()
    }
}

/// Where the catalog and its thumbnails are.
struct LibraryPaths: Sendable, Equatable {
    var catalog: URL
    /// The `thumbs/` folder: `thumbs/<hash[0..2]>/<hash>-<tier>.jpg`.
    var thumbnails: URL

    /// `ROLL_DEV_CATALOG` and `ROLL_DEV_THUMBS` win when set, in Debug builds only. Otherwise the catalog is the
    /// engine's and `thumbs/` is next to it (as in `~/Library/Application Support/Roll/`).
    /// `engineHasCopy`: the preview engine works on its own copy of `ROLL_DEV_CATALOG`, and the app shows that one.
    static func resolve(
        engineCatalog: URL,
        engineHasCopy: Bool = false,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isDebug: Bool = EngineSelection.isDebugBuild
    ) -> LibraryPaths {
        let environment = isDebug ? environment : [:]
        let sample = environment["ROLL_DEV_CATALOG"].map { URL(filePath: $0) }
        let catalog = sample ?? engineCatalog
        let thumbnails = environment["ROLL_DEV_THUMBS"].map { URL(filePath: $0, directoryHint: .isDirectory) }
            ?? catalog.deletingLastPathComponent().appending(path: "thumbs", directoryHint: .isDirectory)
        return LibraryPaths(catalog: engineHasCopy ? engineCatalog : catalog, thumbnails: thumbnails)
    }
}

/// Runs one async job at a time on the main actor. A request while a job runs makes the job run
/// once more after it ends (the newest answer wins), so a burst of events costs at most two calls.
@MainActor
final class Coalescer {
    private var running = false
    private var again = false

    func run(_ job: @escaping @MainActor () async -> Void) {
        guard !running else {
            again = true
            return
        }
        running = true
        Task { @MainActor in
            repeat {
                again = false
                await job()
            } while again
            running = false
        }
    }
}
