import RollCore
import RollEngine
import SwiftUI

/// The backup page: the words of the circle as the headline, one bar with three tones, the wall of photos that get their
/// colours when they are in both clouds, and Pause. What needs the user is under the headline; quiet lines are under the
/// button. When every file of a card is verified, the clean-card sheet opens over it.
struct BackupProgressView: View {
    var environment: AppEnvironment

    @State private var wall = BackupWall()
    @State private var pictures: WallPictures
    /// True while the "Cancel import?" sheet is open.
    @State private var asksToCancel = DevLaunchOptions.backupAsksToCancel
    @State private var busy = false
    /// The files with an upload error are shown in the place of the wall.
    @State private var showsStuck = DevLaunchOptions.backupShowsStuck
    /// The photos that wait for their files are shown in the place of the wall.
    @State private var showsWaiting = DevLaunchOptions.backupShowsWaiting
    /// The status of the mounted cards, for "Clean card".
    @State private var cardStatus: [String: CardImportStatus] = [:]
    @State private var deletedCount = 0

    init(environment: AppEnvironment) {
        self.environment = environment
        _pictures = State(initialValue: WallPictures(thumbnails: environment.thumbnails))
    }

    private var progress: BackupProgress { environment.backupProgress }
    private var session: ImportSession? { environment.importSession }
    private var recovery: RecoveryCenter { environment.recovery }

    /// The import progress of the session.
    private var copy: ImportProgress? {
        environment.importProgress.flatMap { $0.cardID == session?.cardID ? $0 : nil }
    }

    /// Files are still being copied to this Mac: "Cancel import" shows.
    private var copying: Bool { BackupTexts.isCopying(copy, session: session) }

    private var asksToClean: Bool {
        BackupTexts.asksToClean(status: environment.importStatus, cardMounted: environment.sessionCardIsMounted)
    }

    private var problem: BackupProblem? {
        .of(environment, copyFailed: copy.map { $0.finished && !$0.cancelled && $0.copied < $0.total } ?? false)
    }

    var body: some View {
        let words = environment.backupWords
        let stuck = BackupTexts.stuckFiles(progress.files)
        GeometryReader { proxy in
            let small = proxy.size.height < 560
            let width = min(860, max(0, proxy.size.width - 52))
            let rowHeight = min(44, max(26, proxy.size.height * 0.05)).rounded()
            VStack(spacing: 0) {
                headline(words, small: small)
                if let bar = BackupBar.make(
                    words: words, progress: progress, importProgress: environment.importProgress, library: wall.counts,
                    libraryCount: environment.libraryCount, recovery: recovery.status) {
                    BackupBarView(bar: bar, places: places)
                        .frame(width: width)
                        .padding(.top, small ? 18 : 30)
                }
                middle(stuck, width: width, rowHeight: rowHeight)
                    .frame(width: width)
                    .padding(.top, small ? 16 : 32)
                footer(words, stuck: stuck)
                    .padding(.top, small ? 14 : 24)
            }
            .padding(.top, small ? 0 : 8)
            .padding(.bottom, small ? 16 : 30)
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .overlay {
            if asksToCancel, let session {
                CancelImportSheet(environment: environment, session: session) { asksToCancel = false }
            } else if let session, showsSheet(session) {
                CleanCardSheet(environment: environment, session: session)
            }
        }
        .onChange(of: asksToClean, initial: true) { _, asks in
            // The card may be gone already (removed after the copy to this Mac): then no sheet.
            guard asks, var session = environment.importSession, session.clean == .waiting else { return }
            session.clean = .asking
            environment.importSession = session
        }
        .onChange(of: LibraryKey(environment), initial: true) { _, key in
            if let places = key.places { wall.read(environment.catalog, places: places) }
        }
        .onChange(of: UploadsKey(progress)) { wall.follow(environment.catalog) }
        .onChange(of: environment.route) { _, route in
            // Back from a photo: it can have an edit now.
            if route == .backup { wall.readPicturesAgain() }
        }
        .onChange(of: stuck.isEmpty) { _, none in if none { showsStuck = false } }
        .task(id: environment.libraryRevision) {
            let catalog = environment.catalog
            deletedCount = await Task.detached(priority: .utility) { (try? catalog.recentlyDeletedCount()) ?? 0 }.value
        }
        .task(id: CardsKey(environment)) { await readCards() }
    }

    private func showsSheet(_ session: ImportSession) -> Bool {
        switch session.clean {
        case .asking, .cleaning, .cleaned, .failed: true
        case .waiting, .closed: false
        }
    }

    // MARK: Headline

    private func headline(_ words: BackupWords, small: Bool) -> some View {
        VStack(spacing: 8) {
            Text(words.title)
                .font(.system(size: small ? 36 : 44, weight: .bold))
                .tracking(small ? -1.6 : -2)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .foregroundStyle(Color.rollInk)
                .accessibilityAddTraits(.isHeader)
            // A problem has its own text, and one thing to do.
            if let problem {
                Text(problem.text)
                    .rollText(16)
                    .foregroundStyle(Color.rollInk)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 560)
                if let action = problem.action {
                    Button(action.title) { solve(action) }
                        .buttonStyle(.roll(.primary))
                        .disabled(busy)
                        .padding(.top, 6)
                }
            } else if let line = words.line {
                Text(line)
                    .rollText(16)
                    .monospacedDigit()
                    .foregroundStyle(Color.rollMuted)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 560)
            }
        }
        .padding(.horizontal, 26)
    }

    private func solve(_ action: BackupProblem.Action) {
        switch action {
        case .setUpKeys:
            environment.firstRunPostponed = false
            environment.showsFirstRun = true
        case .openSettings:
            environment.shell.opensPlacesSettings = true
            environment.route = .settings
        case .tryAgain:
            // The engine first reads again each password that the keychain refused.
            let ids = environment.status?.destinations.map(\.id) ?? []
            run { engine in for id in ids { _ = try await engine.testDestination(id: id) } }
        case .showWaiting: showsWaiting = true
        case .typeKey: recovery.useThisMac()
        }
    }

    // MARK: Wall

    /// The wall is as high as its photos, up to the room that is left: the page stays in the middle with a few photos.
    @ViewBuilder private func middle(_ stuck: [FileBackupState], width: Double, rowHeight: Double) -> some View {
        if showsStuck, !stuck.isEmpty {
            ScrollView { stuckList(stuck) }
        } else if showsWaiting, !recovery.status.waiting.isEmpty {
            ScrollView {
                WaitingPhotosList(
                    photos: recovery.status.waiting, places: environment.setup?.destinations.count ?? 0, centred: true)
            }
        } else if wall.version > 0, !wall.photos.isEmpty {
            BackupWallView(wall: wall, pictures: pictures, rowHeight: rowHeight) { id in
                environment.openPhoto(id, context: SearchQuery())
            }
            .frame(maxHeight: wall.rows(width: width, rowHeight: rowHeight).height)
        }
    }

    /// Files whose upload failed, with the reason. The engine tries them again by itself.
    private func stuckList(_ stuck: [FileBackupState]) -> some View {
        VStack(spacing: 14) {
            ForEach(stuck, id: \.assetID) { file in
                VStack(spacing: 2) {
                    Text(file.fileName).foregroundStyle(Color.rollInk)
                    Text(file.note ?? "").foregroundStyle(Color.rollMuted).fixedSize(horizontal: false, vertical: true)
                }
                .multilineTextAlignment(.center)
                .accessibilityElement(children: .combine)
            }
        }
        .rollText()
        .frame(maxWidth: 560)
        .frame(maxWidth: .infinity)
    }

    // MARK: Footer

    private func footer(_ words: BackupWords, stuck: [FileBackupState]) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                if copying {
                    Button("Cancel import") { asksToCancel = true }.buttonStyle(.roll(.plain, large: true))
                }
                if let button = BackupWords.pauseButton(status: environment.status, copying: words.state == .copying, recovery: recovery.status) {
                    Button(button.title) { setPaused(button.pauses) }
                        // One black button on a page: the one of a problem comes first.
                        .buttonStyle(.roll(button.pauses || problem?.action != nil ? .secondary : .primary, large: true))
                        .disabled(busy)
                }
            }
            VStack(spacing: 5) {
                if !stuck.isEmpty {
                    quietLine(BackupTexts.stuckLine(stuck.count), showsStuck ? "Hide" : "Show") { showsStuck.toggle() }
                }
                ForEach(cleanableCards, id: \.card.id) { card, status in
                    quietLine(BackupTexts.cleanLine(status, cardName: CardTexts.name(card)), "Clean card") {
                        environment.beginImport(.cleanOnly(cardID: card.id, card: card))
                    }
                }
                ForEach(notes(words), id: \.self) {
                    Text($0).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                }
                if !recovery.status.waiting.isEmpty, showsWaiting || problem?.action != .showWaiting {
                    quietLine(RecoveryTexts.waitingLine(recovery.status.waiting.count), showsWaiting ? "Hide" : "Show") {
                        showsWaiting.toggle()
                    }
                }
                if let news = recovery.news { quietLine(news, "Hide") { recovery.hideNews() } }
                if offersBackUpNow(words) { backUpNow }
                if deletedCount > 0 {
                    quietLine(BackupTexts.deletedLine(deletedCount), "Show") { environment.route = .recentlyDeleted }
                }
            }
            .rollText()
            .monospacedDigit()
            .foregroundStyle(Color.rollMuted)
        }
        .padding(.horizontal, 26)
    }

    /// Before another Mac takes the library, the user wants its albums, edits and people in the backup now.
    private func offersBackUpNow(_ words: BackupWords) -> Bool {
        guard recovery.keys?.activeMac.isThisMac == true, recovery.status.phase == .idle, environment.libraryCount > 0,
              environment.setup?.hasKeys == true, (SetupCheck.placesSaved(environment.setup) ?? 0) > 0
        else { return false }
        return words.state != .copying && words.state != .unknown
    }

    @ViewBuilder private var backUpNow: some View {
        if recovery.isBackingUp {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Backing up your albums, edits and people. This can take some minutes.")
            }
        } else {
            quietLine(
                recovery.backUpProblem ?? BackupTexts.libraryDataLine(environment.status?.lastSnapshotAt),
                recovery.backUpProblem == nil ? "Back up now" : "Try again"
            ) { Task { await recovery.backUpNow() } }
        }
    }

    private func quietLine(_ text: String, _ button: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 8) {
            Text(text).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            Button(action: action) {
                Text(button).fontWeight(.medium).foregroundStyle(Color.rollInk).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func setPaused(_ paused: Bool) {
        run { try await $0.setUploadsPaused(paused) }
    }

    private func run(_ job: @escaping @Sendable (any RollEngineAPI) async throws -> Void) {
        let engine = environment.engine, toasts = environment.toasts
        busy = true
        Task {
            do { try await job(engine) } catch { toasts.show(error.localizedDescription) }
            busy = false
        }
    }

    /// Quiet lines: the card can go, what a cancel or a drop left out, a missing second place, and whether the app must
    /// stay open.
    private func notes(_ words: BackupWords) -> [String] {
        var notes: [String] = []
        if let session {
            if session.source == .card, session.isActive, BackupTexts.onMacOnly(status: environment.importStatus) {
                notes.append(BackupTexts.cardCanGoLine)
            }
            if let outcome = session.cancelOutcome {
                notes.append(BackupTexts.cancelledLine(outcome, source: session.source))
            }
            if session.source == .files, let copy, let skipped = BackupTexts.skippedLine(copy) { notes.append(skipped) }
        }
        // The problem says it when it stops the backup.
        if problem == nil, words.state != .onePlace, let line = BackupTexts.onePlaceLine(environment.setup) { notes.append(line) }
        if let line = BackupTexts.oneDiskLine(environment.status) { notes.append(line) }
        notes += environment.status?.destinations.compactMap(BackupTexts.riskyDiskLine) ?? []
        switch words.state {
        case .copying, .uploading: notes.append(BackupTexts.keepOpenLine(mode: environment.engineMode))
        case .bringingBack where words.fraction < 1:
            notes.append(BackupTexts.keepOpenLine(mode: environment.engineMode, bringingBack: true))
        case .bringingBack, .unknown, .paused, .safe, .onePlace, .attention: break
        }
        return notes
    }

    // MARK: Cards

    /// The mounted cards with files that the engine would delete now. Not the card of the session: its sheet opens by itself.
    private var cleanableCards: [(card: CardSummary, status: CardImportStatus)] {
        guard !copying else { return [] }
        return environment.cards.compactMap { card in
            if let session, session.cardID == card.id, session.isActive { return nil }
            guard let status = cardStatus[card.id], CleanTexts.offersClean(status) else { return nil }
            return (card, status)
        }
    }

    private func readCards() async {
        var status: [String: CardImportStatus] = [:]
        for card in environment.cards { status[card.id] = await environment.engine.importStatus(cardID: card.id) }
        if !Task.isCancelled { cardStatus = status }
    }

    // MARK: Places

    /// This Mac and the two backup places with their bytes: under the pointer on the bar.
    private var places: [(name: String, line: String)] {
        [(.mac, macStage), (.copy1, progress.hot), (.copy2, progress.cold)].map { place($0, $1) }
    }

    /// The copy to this Mac: the backup stage, or the import progress before it starts.
    private var macStage: StageProgress {
        if progress.local.total > 0 { return progress.local }
        guard let copy else { return .idle }
        return StageProgress(
            done: copy.copied, total: copy.total, bytesDone: copy.bytesCopied, bytesTotal: copy.bytesTotal, bytesPerSecond: 0)
    }

    /// The engine's progress window closes once it is idle, so a finished stage reads as empty again. The place is full
    /// when the engine says that every kept file, or the whole library, is safe.
    private func place(_ stage: BackupTexts.Stage, _ progress: StageProgress) -> (name: String, line: String) {
        // "Not set up" is only for the engine to say.
        guard stage == .mac || environment.setup != nil else { return (stage.title(nil), "Checking") }
        let saved = BackupTexts.isSaved(stage, setup: environment.setup)
        if saved, let line = BackupTexts.uncheckedLine(environment.status?.destinations.first { $0.id == stage.destinationID }) {
            return (stage.title(environment.setup), line)
        }
        let settled = BackupTexts.settled(
            progress, status: environment.importStatus, keptBytes: session?.keptBytes ?? 0, destinationSaved: saved)
        let resting = saved && BackupTexts.isResting(stage, settled, health: environment.status?.health, copying: copying)
        return (stage.title(environment.setup), resting ? BackupTexts.restingLine(stage) : BackupTexts.stageLine(settled, destinationSaved: saved))
    }
}

/// The wall reads the whole library when one of these changes.
private struct LibraryKey: Equatable {
    var catalog: ObjectIdentifier
    var revision: Int
    var isSafe: Bool
    /// Nil before the first status: then nothing is read yet.
    var places: [String]?

    @MainActor init(_ environment: AppEnvironment) {
        places = BackupWall.confirmed(environment.status)
        catalog = ObjectIdentifier(environment.catalog)
        revision = environment.libraryRevision
        isSafe = environment.status?.health == .safe
    }
}

/// An upload ended when one of these changes: the wall reads the photos that changed.
private struct UploadsKey: Equatable {
    var hot, cold, safe, total: Int

    init(_ progress: BackupProgress) {
        (hot, cold) = (progress.hot.done, progress.cold.done)
        (safe, total) = (progress.filesSafe, progress.filesTotal)
    }
}

/// The page asks the engine about the cards again when one of these changes.
private struct CardsKey: Equatable {
    var cards: [CardSummary]
    var isSafe: Bool
    var isActive: Bool

    @MainActor init(_ environment: AppEnvironment) {
        cards = environment.cards
        isSafe = environment.status?.health == .safe
        isActive = environment.importSession?.isActive == true
    }
}
