import RollCore
import RollEngine
import SwiftUI

/// The first run, over the whole window, when keys or a backup place are missing (`StartFlow`): five pages about the app, the place,
/// the passphrase and the paper key. "I already have a library" on the first page goes to the pages of `RecoveryView`.
struct FirstRunView: View {
    var environment: AppEnvironment

    @State private var flow: StartFlow
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    init(environment: AppEnvironment) {
        self.environment = environment
        _flow = State(initialValue: StartFlow(engine: environment.engine, setup: environment.setup, keys: environment.keysSetup))
    }

    private var keys: KeysSetupModel { environment.keysSetup }

    /// Only a Mac without keys can have its library somewhere else.
    static func welcomes(setup: SetupState?, keys: KeysSetupModel) -> Bool {
        !keys.holdsUnconfirmedKey && SetupCheck.keysMissing(setup: setup, keysState: keys.keysState)
    }

    var body: some View {
        StartPage(
            head: head, gap: flow.step.isTour ? 21 : 49, page: page, dots: dots, leading: leading, leadingIsBack: flow.step != .library,
            later: later, primary: primary
        ) { space in
            ZStack(alignment: .top) {
                content(space)
                    .id(flow.step.isTour ? AnyHashable("tour") : page)
                    .transition(transition)
            }
        }
        .task { await DevLaunchOptions.applyFirstRun(to: flow, environment: environment) }
        .onDisappear { flow.leave() }
    }

    /// A page of the first run, or a part of one that looks like another page.
    private struct Page: Hashable {
        var step: StartFlow.Step
        var form: PlaceChoice?
        var isOwn: Bool
    }

    private var page: AnyHashable {
        AnyHashable(Page(
            step: flow.step, form: flow.step == .place ? flow.choice : nil, isOwn: flow.step == .passphrase && keys.usesOwn))
    }

    /// The frame of the pages about the app gets a little bigger and is gone when the setup starts.
    private var transition: AnyTransition {
        let leaves: AnyTransition = reducesMotion || !flow.step.isTour ? .opacity : .opacity.combined(with: .scale(scale: 1.08))
        return .asymmetric(
            insertion: .opacity.animation(Motion.appear.animation), removal: leaves.animation(Motion.appear.animation))
    }

    // MARK: What is on the page

    private var head: StartHead {
        switch flow.step {
        case .library:
            StartHead(title: "Welcome to \(AppName.full)", line: [
                .text("Your photos by month, on your own Mac. The files stay in your Pictures folder."),
            ])
        case .card:
            StartHead(title: "Put in a camera card", line: [.text("Album shows what’s new on it. Keep the good ones, skip the rest.")])
        case .search:
            StartHead(title: "Type what you remember", line: [
                .text("A dog, a place, a name, a month. The looking happens on this Mac."),
            ])
        case .edit:
            StartHead(title: "Edit as much as you like", line: [
                .text("Light, colour, crop and masks, for RAW files too. The original stays as it was."),
            ])
        case .backup:
            StartHead(title: "Two copies, somewhere else", line: [
                .text("Album encrypts every file here first. Whoever stores the copies sees only noise."),
            ])
        case .place:
            StartHead(title: "Where does the first copy go?", line: [
                .text("One place is enough for today. You can add the second one in Settings."),
            ])
        case .passphrase: .ofWords(keys)
        case .paper: PaperKeyPage.head { keys.printPaperKey() }
        }
    }

    @ViewBuilder private func content(_ space: CGSize) -> some View {
        switch flow.step {
        case .library, .card, .search, .edit, .backup: TourFrame(step: flow.step, space: space)
        case .place: place
        case .passphrase:
            VStack(spacing: 18) {
                PassphraseEditor(model: keys, submit: goOn)
                // Keys were made before, and their paper key was not confirmed.
                if SetupCheck.keysPending(environment.setup) || keys.keysState == .unconfirmed {
                    WarningNote(text: KeysSetupModel.pendingWarning).frame(maxWidth: 560)
                }
                if keys.working { ProgressView().controlSize(.small) }
            }
        case .paper:
            if case .recovery(let kit) = keys.step { PaperKeyPage(model: keys, kit: kit, submit: goOn) }
        }
    }

    // MARK: The place

    @ViewBuilder private var place: some View {
        if flow.choice == nil {
            PlaceCards(chosen: flow.picked, alignment: .center) { flow.picked = $0 }
        } else {
            VStack(alignment: .leading, spacing: 20) {
                // The form can become the one of the other place.
                ConnectPlaceView(form: flow.form, environment: environment, choice: $flow.choice).id(flow.form.id)
                placeNote
            }
            .frame(maxWidth: 560, alignment: .leading)
        }
    }

    /// What the page waits for, or why the place cannot be used now.
    @ViewBuilder private var placeNote: some View {
        if let problem = flow.problem {
            WarningNote(text: problem)
        } else {
            HStack(spacing: 8) {
                if flow.isLooking { ProgressView().controlSize(.small) }
                Text(flow.isLooking ? "Looking for an existing backup…" : ConnectPage([flow.form]).hint ?? Self.placesLine(placesSaved))
            }
            .font(.system(size: 12.5))
            .foregroundStyle(Color.rollMuted)
        }
    }

    private var placesSaved: Int { flow.form.isSaved ? max(1, SetupCheck.placesSaved(environment.setup) ?? 1) : 0 }

    static func placesLine(_ saved: Int) -> String {
        switch saved {
        case 0: "Save a backup place to continue."
        case 1: "\(BackupTexts.onePlace). \(BackupTexts.addSecondPlace)"
        default: "Both backup places are saved."
        }
    }

    // MARK: The footer

    private var dots: StartDots? {
        guard flow.steps.count > 1 else { return nil }
        return StartDots(dots: flow.steps.map { step in
            StartDots.Dot(
                id: step.rawValue, name: step.name, startsPart: step == .place, open: flow.canGo(to: step) ? { flow.go(to: step) } : nil)
        }, current: flow.step.rawValue)
    }

    private var leading: StartButton? {
        switch flow.step {
        case .library:
            StartButton(title: "I already have a library", help: "Bring a library back from its backup") { environment.recovery.begin() }
        case .paper: keys.asksForTheEnd ? PaperKeyPage.showAgain(keys) : nil
        default: flow.canGoBack || flow.step != flow.steps.first ? StartButton(title: "Back", isOn: flow.canGoBack) { flow.back() } : nil
        }
    }

    /// No way out while the only copy of the paper key is on the screen.
    private var later: StartButton? {
        guard flow.step != .paper else { return nil }
        return StartButton(
            title: "Set up later",
            help: "Imports to this Mac work without setup. Uploads wait until the keys and a backup place are set up.",
            isOn: flow.canSetUpLater, action: close)
    }

    private var primary: StartButton {
        let title = flow.step == .paper ? (keys.asksForTheEnd ? "Open Album" : PaperKeyPage.isWritten) : "Continue"
        return StartButton(title: title, isOn: flow.canContinue, takesReturn: flow.takesReturn, action: goOn)
    }

    /// The black button, and Return in a field. The flow takes only the first of two at the same moment.
    private func goOn() {
        Task {
            switch await flow.forward() {
            case .stays: break
            case .bringBack: environment.recovery.begin(at: .unlock)
            case .finished:
                environment.refreshSetup()
                close()
            }
        }
    }

    private func close() {
        guard keys.leave(acknowledgingLoss: false) else { return }
        flow.leave()
        environment.firstRunPostponed = true
        environment.showsFirstRun = false
        if case .settings = environment.route {} else { environment.route = .library(SearchQuery()) }
    }
}

private extension StartFlow.Step {
    var name: String {
        switch self {
        case .library: "Library"
        case .card: "Import"
        case .search: "Search"
        case .edit: "Edit"
        case .backup: "Backup"
        case .place: "Backup place"
        case .passphrase: "Passphrase"
        case .paper: "Paper key"
        }
    }
}
