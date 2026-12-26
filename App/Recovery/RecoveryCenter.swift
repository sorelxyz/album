import Foundation
import Observation
import RollEngine

/// What the app knows about its keys, the active Mac and a library that comes back. The window, the settings and the
/// backup page read it. It asks the engine at the start and each time the engine says that something changed.
@MainActor
@Observable
final class RecoveryCenter {
    /// How far a recovery is, and the photos that wait for their files.
    private(set) var status = RecoveryStatus.idle
    /// Nil before the first answer: then nobody says that another Mac is the active one.
    private(set) var keys: KeysStatus?
    /// The pages that bring a library back; nil: they are closed.
    private(set) var flow: RecoveryFlow?
    /// The question before "Use this Mac again"; nil: it is closed.
    private(set) var takeOver: TakeOver?
    /// By photo: why its file is not here. For the grid.
    private(set) var waitingReasons: [Int64: WaitingPhoto.Reason] = [:]

    let settings: KeysModel

    struct TakeOver: Equatable {
        var isWorking = false
        var problem: String?
        /// No place gives the newer work of the other Mac now. The question is then whether to go on without it.
        var missing: MissingWork?
    }

    struct MissingWork: Equatable {
        var mac: String?
        /// The places that had it, in words.
        var places: String
    }

    @ObservationIgnored private unowned let environment: AppEnvironment
    @ObservationIgnored private let refreshes = Coalescer()

    init(environment: AppEnvironment, owner: (any OwnerChecking)? = nil) {
        self.environment = environment
        let keysSetup = environment.keysSetup
        hiddenNews = keysSetup.defaults.string(forKey: Self.hiddenNewsKey)
        settings = KeysModel(
            engine: environment.engine, owner: owner ?? (environment.engine is PreviewEngine ? PreviewOwnerCheck() : OwnerCheck())
        ) { keysSetup.keysWork(withPaperKey: true) }
        settings.askAgain = { [weak self] in await self?.askNow() ?? false }
    }

    /// Asks the engine again (coalesced).
    func refresh() {
        let engine = environment.engine
        refreshes.run { [weak self] in
            // Without a real answer the last one still counts.
            guard let answer = await RecoveryAnswer.ask(engine) else { return }
            self?.take(answer.status, keys: answer.keys, hasKeys: answer.hasKeys)
        }
    }

    /// Asks at once, for a page that says next what changed. False without a real answer.
    private func askNow() async -> Bool {
        guard let answer = await RecoveryAnswer.ask(environment.engine) else { return false }
        take(answer.status, keys: answer.keys, hasKeys: answer.hasKeys)
        return true
    }

    func take(_ new: RecoveryStatus, keys newKeys: KeysStatus, hasKeys: Bool) {
        if status != new {
            status = new
            waitingReasons = Dictionary(new.waiting.map { ($0.assetID, $0.reason) }) { first, _ in first }
        }
        let hadLibrary = keys?.activeMac.isThisMac == true
        if keys != newKeys { keys = newKeys }
        // A backup place answered, maybe days later: another Mac has newer work. The last page of a recovery says it itself.
        if hadLibrary, flow == nil, newKeys.otherMacHasNewerWork == true, let why = RecoveryTexts.onlyShows(newKeys) {
            environment.toasts.show(why)
        }
        if let flow {
            flow.follow(RecoveryAnswer(status: new, keys: newKeys, hasKeys: hasKeys))
        } else if new.phase == .loading, !hasKeys {
            // The app was closed while the helper puts the library together.
            flow = makeFlow(.newMac, page: .loading)
        }
    }

    // MARK: Pages

    /// "I already have a library".
    func begin(_ purpose: RecoveryFlow.Purpose = .newMac, at page: RecoveryFlow.Page? = nil) {
        guard flow == nil else { return }
        flow = makeFlow(purpose, page: page)
    }

    private func makeFlow(_ purpose: RecoveryFlow.Purpose, page: RecoveryFlow.Page?) -> RecoveryFlow {
        RecoveryFlow(engine: environment.engine, purpose: purpose, page: page) { [weak environment] kind in
            guard let environment else { return }
            // On a new Mac the app knows only from this whether the user has the paper key.
            if kind != .passphrase || purpose == .newMac { environment.keysSetup.keysWork(withPaperKey: kind != .passphrase) }
            environment.showsFirstRun = false
            environment.refreshSetup()
            environment.recovery.refresh()
        }
    }

    /// The user goes back from the first page, or is done.
    func endFlow() {
        guard let flow, flow.page != .loading else { return }
        flow.close()
        let isDone = flow.page == .done
        self.flow = nil
        if isDone { environment.route = .library(.init()) }
    }

    // MARK: News after the recovery

    private static let hiddenNewsKey = "recoveryNewsHidden"
    private var hiddenNews: String?

    /// What the engine found out when the pages were closed: a backup place that was away answers and has newer work. While photos
    /// come back, the headline of the backup page has the message. What the bar of an inactive Mac says is not said twice.
    var news: String? {
        guard status.phase == .idle, let message = status.message, message != hiddenNews, message != RecoveryTexts.onlyShows(keys)
        else { return nil }
        return message
    }

    /// The user read it. Other words show again.
    func hideNews() {
        hiddenNews = status.message
        environment.keysSetup.defaults.set(hiddenNews, forKey: Self.hiddenNewsKey)
    }

    // MARK: The active Mac

    /// This Mac only shows the library.
    var isInactive: Bool { keys?.activeMac.isThisMac == false }

    /// The button of the bar: a question first, or the key when the library came with a copied disk.
    func useThisMac() {
        guard let keys, isInactive else { return }
        if keys.movedFromAnotherMac { begin(.copiedDisk) } else { takeOver = TakeOver() }
    }

    func closeTakeOver() {
        guard takeOver?.isWorking != true else { return }
        takeOver = nil
    }

    /// The question was answered with "Use this Mac again". The engine refuses while photos of this Mac are on their way, and while no
    /// place gives the newer work of the other Mac: `withoutNewerWork` is the yes to the question that says so.
    func confirmTakeOver(withoutNewerWork: Bool = false) async {
        guard let asked = takeOver, !asked.isWorking, !withoutNewerWork || asked.missing != nil else { return }
        takeOver?.isWorking = true
        var problem: String?
        do {
            try await environment.engine.takeOverLibrary(withoutNewerWork: withoutNewerWork)
        } catch {
            // The connection can end after the engine was done.
            let answer = await RecoveryAnswer.atTheEnd(environment.engine, every: environment.helperRecheckInterval)
            if answer?.keys.activeMac.isThisMac != true {
                if case .newerWorkOutOfReach(let mac, let places)? = error as? EngineError {
                    takeOver = TakeOver(missing: MissingWork(mac: mac, places: places))
                    return refresh()
                }
                problem = error as? EngineError == .uploadsNotFinished
                    ? RecoveryTexts.uploadsNotFinished(environment.status)
                    : RecoveryTexts.problem(error, otherwise: RecoveryTexts.stopped(.copiedDisk))
            }
        }
        takeOver = problem.map { TakeOver(problem: $0, missing: asked.missing) }
        if problem == nil {
            // Another Mac can have newer work: then this Mac gave the library up at once.
            let answer = await RecoveryAnswer.ask(environment.engine)
            environment.toasts.show(RecoveryTexts.tookOver(answer?.keys))
        }
        refresh()
    }

    // MARK: Back up now

    private(set) var isBackingUp = false
    private(set) var backUpProblem: String?

    /// Albums, edits and people go to the backup by themselves; before another Mac takes the library, the user wants them
    /// there now.
    func backUpNow() async {
        guard !isBackingUp else { return }
        isBackingUp = true
        backUpProblem = nil
        do {
            try await environment.engine.backUpLibraryDataNow()
            environment.toasts.show("Your library is backed up")
        } catch {
            backUpProblem = RecoveryTexts.problem(error)
        }
        isBackingUp = false
    }
}
