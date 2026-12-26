import Observation
import RollEngine

/// The first run: five pages about the app, then the backup place, the passphrase and the paper key. It says which page is open and
/// which way is free; the passphrase and the paper key themselves are in `KeysSetupModel`, the place in its form.
///
/// Two rules hold on every page. New keys are made only after every saved place said that it has no library (the lost-key guard).
/// And while an unconfirmed paper key exists, its page is the open one, wherever the person was.
@MainActor
@Observable
final class StartFlow {
    enum Step: Int, CaseIterable {
        case library, card, search, edit, backup
        case place, passphrase, paper

        var isTour: Bool { self < .place }
        static let setup = allCases.filter { !$0.isTour }
    }

    enum Outcome {
        case stays
        /// The setup is complete.
        case finished
        /// A place already has a library. That one comes back; no keys are made.
        case bringBack
    }

    let keys: KeysSetupModel
    private(set) var form: DestinationForm
    /// The card that is black.
    var picked: PlaceChoice?
    /// The form of this kind of place is open; nil: the three cards.
    var choice: PlaceChoice?
    /// The app asks the place whether it has a library.
    private(set) var isLooking = false
    /// Why the place cannot be used now.
    private(set) var problem: String?

    private var page: Step
    /// False: this Mac has its keys, and only a place is missing.
    @ObservationIgnored private let makesKeys: Bool
    @ObservationIgnored private let engine: any RollEngineAPI
    @ObservationIgnored private let guardModel = RestoreKeysModel()
    /// Goes up when the person leaves a page: the answer to an earlier question then comes too late.
    @ObservationIgnored private var visit = 0

    init(engine: any RollEngineAPI, setup: SetupState?, keys: KeysSetupModel) {
        self.engine = engine
        self.keys = keys
        makesKeys = keys.holdsUnconfirmedKey || SetupCheck.keysMissing(setup: setup, keysState: keys.keysState)
        page = makesKeys ? .library : .place
        // The place that is there already, also when only the second one was made.
        let hot = SetupCheck.settings("hot", in: setup), cold = SetupCheck.settings("cold", in: setup)
        form = hot == nil && cold != nil ? .cold(cold) : .hot(hot)
        picked = (hot ?? cold).map { Self.choice(for: $0.kind) }
    }

    private static func choice(for kind: DestinationKind) -> PlaceChoice {
        switch kind {
        case .local: .drive
        case .s3: .storage
        case .sftp: .server
        }
    }

    static func kind(of choice: PlaceChoice) -> DestinationKind {
        switch choice {
        case .drive: .local
        case .storage: .s3
        case .server: .sftp
        }
    }

    // MARK: Where the person is

    var steps: [Step] { makesKeys ? Step.allCases : [.place] }

    var step: Step {
        if keys.holdsUnconfirmedKey { return .paper }
        // The paper key is gone (the person left it at Quit, and stayed): new keys.
        return page == .paper && keys.step != .done ? .passphrase : page
    }

    /// The app is busy with something that the open page must see to its end.
    private var isBusy: Bool { keys.working || form.phase == .working }

    /// The place is saved as the form shows it, and nothing about it waits for the person.
    private var placeIsReady: Bool {
        switch form.phase {
        case .idle, .connected: !form.isChanged && form.question == nil && !ConnectPage.places([form]).isEmpty
        case .working, .needsTrust, .failed: false
        }
    }

    var canContinue: Bool {
        switch step {
        case .library, .card, .search, .edit, .backup: true
        case .place: choice == nil ? picked != nil : placeIsReady && !isLooking
        case .passphrase: keys.problem == nil && !keys.working
        case .paper: !keys.working && (!keys.asksForTheEnd || keys.endIsRight)
        }
    }

    /// Return presses the black button. Not on the tiles: one press too many on the page before would make keys with words that nobody
    /// read, and nothing shows them again.
    var takesReturn: Bool { step != .passphrase || keys.usesOwn }

    var canGoBack: Bool {
        switch step {
        case .paper: false
        case .place where choice != nil: !isBusy
        default: step != steps.first && !isBusy
        }
    }

    /// Imports to this Mac work without the setup. Not while the only copy of the paper key is on the screen or on its way.
    var canSetUpLater: Bool { step != .paper && !keys.working }

    // MARK: Ways

    @discardableResult
    func forward() async -> Outcome {
        guard canContinue else { return .stays }
        switch step {
        case .library, .card, .search, .edit, .backup:
            open(Step(rawValue: step.rawValue + 1) ?? .place)
        case .place:
            guard choice != nil else {
                openForm()
                return .stays
            }
            return await leaveThePlace()
        case .passphrase:
            await keys.createKeys(engine: engine)
            if keys.holdsUnconfirmedKey { open(.paper) }
        case .paper:
            guard keys.asksForTheEnd else {
                keys.askForTheEnd()
                return .stays
            }
            await keys.confirmKeys(engine: engine)
            return keys.step == .done ? .finished : .stays
        }
        return .stays
    }

    func back() {
        if step == .paper { return keys.showTheEnd() }
        guard canGoBack else { return }
        if step == .place, choice != nil {
            leavePage()
            choice = nil
        } else {
            open(Step(rawValue: step.rawValue - 1) ?? .library)
        }
    }

    /// A dot. It goes to the pages about the app and to the place, and never past a question of the setup.
    func go(to target: Step) {
        guard canGo(to: target) else { return }
        open(target)
    }

    func canGo(to target: Step) -> Bool {
        steps.contains(target) && target != step && target <= .place && step != .paper && !isBusy
    }

    /// The first run closes: an answer that is still on its way changes nothing, and an own passphrase does not wait in the settings.
    func leave() {
        leavePage()
        keys.forgetOwn()
    }

    private func open(_ next: Step) {
        leavePage()
        page = next
        if next == .passphrase { keys.showWords() }
    }

    private func leavePage() {
        visit += 1
        (isLooking, problem) = (false, nil)
    }

    private func openForm() {
        guard let picked else { return }
        form.choose(Self.kind(of: picked))
        choice = picked
    }

    /// Both places can be saved, and the open form is of one. The form of a place that does not answer is the one that helps.
    private func repair(_ silent: [DestinationSettings]) {
        guard let place = silent.first, !silent.contains(where: { $0.id == form.id }) else { return }
        form = DestinationForm(id: place.id, kind: place.kind, saved: place)
        picked = Self.choice(for: place.kind)
        choice = picked
    }

    /// The lost-key guard: a place with the keys of a library brings that library back, and a place that does not answer holds
    /// the way. The person can try again, go back and choose another one, or set up later.
    private func leaveThePlace() async -> Outcome {
        guard makesKeys else { return .finished }
        leavePage()
        let visit = visit
        isLooking = true
        await guardModel.check(engine: engine)
        guard self.visit == visit else { return .stays }
        isLooking = false
        switch guardModel.state {
        case .none: open(.passphrase)
        case .found: return .bringBack
        case .unreachable(let why):
            problem = why
            repair(guardModel.silentPlaces)
        case .checking: break
        }
        return .stays
    }
}

extension StartFlow.Step: Comparable {
    static func < (one: Self, other: Self) -> Bool { one.rawValue < other.rawValue }
}
