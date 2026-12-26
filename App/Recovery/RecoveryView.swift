import RollCore
import RollEngine
import SwiftUI

/// The pages that bring a library back, over the whole window (`RecoveryFlow`), in the skeleton of the first run. Every page before
/// "Bring it back" has a way back, and one black button.
struct RecoveryView: View {
    var environment: AppEnvironment
    @Bindable var flow: RecoveryFlow

    @State private var hot: DestinationForm
    @State private var cold: DestinationForm
    @State private var showsBothPlaces: Bool
    @State private var showsCopies = DevLaunchOptions.recoveryShowsCopies
    @State private var keysModel: RestoreKeysModel
    /// The black card, and the kind of place whose form is open. Only while no place is saved.
    @State private var picked: PlaceChoice?
    @State private var choice: PlaceChoice?

    init(environment: AppEnvironment, flow: RecoveryFlow) {
        self.environment = environment
        self.flow = flow
        let first = SetupCheck.settings("hot", in: environment.setup), second = SetupCheck.settings("cold", in: environment.setup)
        _hot = State(initialValue: DestinationForm.hot(first, readsOnly: true))
        _cold = State(initialValue: DestinationForm.cold(second, readsOnly: true))
        _keysModel = State(initialValue: RestoreKeysModel(defaults: environment.keysSetup.defaults))
        _showsBothPlaces = State(initialValue: second != nil)
    }

    var body: some View {
        StartPage(
            head: StartHead(title: heading, line: line.isEmpty ? [] : [.text(line)]), gap: line.isEmpty ? 30 : 40, page: Page(
                page: flow.page, choice: showsPlaces ? nil : choice, isList: showsPlaces), dots: dots, leading: leading, later: later, primary: primary
        ) { _ in
            VStack(alignment: .leading, spacing: 20) { page }
                .frame(maxWidth: showsCards ? nil : 560, alignment: .leading)
        }
        .onAppear { DevLaunchOptions.applyRecovery(to: hot) }
        // The place is a line of the list now. When it is removed, the cards ask again.
        .onChange(of: hot.isSaved) { choice = nil }
        .onDisappear { flow.close() }
    }

    private struct Page: Hashable {
        var page: RecoveryFlow.Page
        var choice: PlaceChoice?
        var isList: Bool
    }

    /// The way has three parts; they only show where the person is.
    private var dots: StartDots? {
        guard flow.purpose == .newMac else { return nil }
        let names = ["Backup place", "Your key", "Your library"]
        return StartDots(dots: names.enumerated().map { StartDots.Dot(id: $0.offset, name: $0.element) }, current: step)
    }

    private var step: Int {
        switch flow.page {
        case .connect: 0
        case .unlock, .keysOnly: 1
        case .confirm, .loading, .done: 2
        }
    }

    private var heading: String {
        let isNew = flow.purpose == .newMac
        return switch flow.page {
        case .connect: "Where is your backup?"
        case .unlock: isNew ? "Unlock your backup" : "Is this your library?"
        case .keysOnly: "This backup has no photos yet"
        case .confirm: "Your library is here"
        case .loading: isNew ? "Bringing your library back" : "Getting your library ready"
        case .done: RecoveryTexts.doneHeading(flow.purpose, keys: environment.recovery.keys)
        }
    }

    /// The text under the headline. The pages about a library that was found begin with that library.
    private var line: String {
        switch flow.page {
        case .connect:
            "Use the same place as on your old Mac: the drive, the cloud storage or the server that has your backup. One place is enough to start."
        case .unlock where flow.typed.needsBoth: "Type both keys of this backup."
        case .unlock where flow.purpose == .newMac: "Type your passphrase or your paper key. One of them is enough."
        case .unlock:
            "This library came from another Mac. Type your passphrase or your paper key, then you can use it on this Mac. One of them is enough."
        case .keysOnly:
            "You can use its keys on this Mac. For that Album needs both: your passphrase and your paper key."
        case .loading:
            "Album puts your library together from the backup. This can take some minutes. Nothing on this Mac changes until it is complete."
        case .confirm, .done: ""
        }
    }

    @ViewBuilder private var page: some View {
        switch flow.page {
        case .connect: connect
        case .unlock: unlock
        case .keysOnly: keysOnly
        case .confirm: confirm
        case .loading: loading
        case .done: done
        }
    }

    // MARK: The footer

    private var leading: StartButton? {
        guard flow.canGoBack else { return nil }
        return StartButton(title: "Back", isOn: flow.page != .connect || ConnectPage.canGoBack([hot, cold])) {
            showsCopies = false
            if flow.page == .connect, choice != nil, !showsPlaces {
                choice = nil
            } else if !flow.back() {
                environment.recovery.endFlow()
            }
        }
    }

    private var later: StartButton? {
        guard flow.page == .keysOnly, keysModel.needsUncheckedConfirmation else { return nil }
        return StartButton(title: "Check again") { keysModel.dismissUncheckedConfirmation() }
    }

    private var primary: StartButton? {
        switch flow.page {
        case .connect where showsCards:
            StartButton(title: "Continue", isOn: picked != nil, action: openForm)
        case .connect:
            StartButton(title: "Continue", isOn: ConnectPage([hot, cold]).canContinue && !flow.isWorking) { run { await flow.lookInPlaces() } }
        case .unlock:
            StartButton(title: "Find my library", isOn: flow.typed.key != nil && !flow.isWorking) { run { await flow.open() } }
        case .keysOnly where keysModel.needsUncheckedConfirmation:
            StartButton(title: "Use this key", isOn: keysModel.canRestore, takesReturn: false) { restoreKeys(allowUnverifiedRecovery: true) }
        case .keysOnly:
            StartButton(title: "Restore keys", isOn: keysModel.canRestore) { restoreKeys() }
        case .confirm:
            StartButton(title: flow.purpose == .newMac ? "Bring it back" : "Use this Mac", isOn: !flow.isWorking) {
                run { await flow.bringBack() }
            }
        case .loading: nil
        case .done: StartButton(title: "Open library") { environment.recovery.endFlow() }
        }
    }

    // MARK: Connect

    private var savedPlaces: [DestinationSettings] { ConnectPage.places([hot, cold]) }
    /// The places as a list, once there is one: a saved place is one line there.
    private var showsPlaces: Bool { showsBothPlaces || hot.isSaved || cold.isSaved }
    private var showsCards: Bool { flow.page == .connect && !showsPlaces && choice == nil }

    private func openForm() {
        guard let picked else { return }
        hot.choose(StartFlow.kind(of: picked))
        choice = picked
    }

    @ViewBuilder private var connect: some View {
        if showsCards {
            PlaceCards(chosen: picked, alignment: .center) { picked = $0 }
        } else {
            places
        }
    }

    @ViewBuilder private var places: some View {
        if showsPlaces {
            DestinationsView(
                hot: hot, cold: cold, environment: environment, foldsSaved: true, showsSecond: showsBothPlaces || !savedPlaces.isEmpty,
                failedPlaces: flow.failedPlaces)
        } else {
            ConnectPlaceView(form: hot, environment: environment, choice: $choice)
        }
        if !showsBothPlaces, savedPlaces.isEmpty {
            Button("Add your other backup place") { showsBothPlaces = true }
                .buttonStyle(.roll(small: true))
        }
        if let archive = savedPlaces.first(where: { !$0.isReadableAtOnce }) {
            WarningNote(text: onlyArchives ? RecoveryTexts.onlyColdArchive(archive.placeName) : RecoveryTexts.coldArchive(archive.placeName))
        }
        if let problem = flow.problem { WarningNote(text: problem) }
        if flow.isWorking {
            working("Looking for your library…")
        } else if let hint = ConnectPage([hot, cold]).hint {
            text(hint, muted: true)
        }
    }

    /// Nothing can be read from them in the next hours.
    private var onlyArchives: Bool { !savedPlaces.isEmpty && !savedPlaces.contains(where: \.isReadableAtOnce) }

    // MARK: Unlock

    @ViewBuilder private var unlock: some View {
        KeyFields(typed: $flow.typed, problem: flow.problem, isWorking: flow.isWorking, takesKeyboard: true, isLarge: true) {
            run { await flow.open() }
        }
        text("The paper key is the recovery key that you printed or wrote down. It starts with \(KeyEntry.start).", muted: true)
        if flow.isWorking { working("Looking for your library. This can take some minutes.") }
    }

    private var keysOnly: some View {
        RestoreKeysView(model: keysModel) { restoreKeys() }
            .onDisappear { keysModel.forget() }
    }

    private func restoreKeys(allowUnverifiedRecovery: Bool = false) {
        run {
            await keysModel.restore(engine: environment.engine, allowUnverifiedRecovery: allowUnverifiedRecovery)
            guard keysModel.restored else { return }
            environment.keysSetup.keysWork(withPaperKey: true)
            environment.refreshSetup()
            environment.showsFirstRun = false
            environment.recovery.endFlow()
        }
    }

    // MARK: Confirm

    @ViewBuilder private var confirm: some View {
        if let copy = flow.chosenCopy {
            VStack(alignment: .leading, spacing: 6) {
                Text(RecoveryTexts.contents(copy))
                    .font(.system(size: 16, weight: .semibold))
                if let origin = RecoveryTexts.origin(copy) {
                    Text(origin).foregroundStyle(Color.rollMuted)
                    if let later = RecoveryTexts.addedLater(copy.addedLater) { Text(later) }
                }
            }
            .rollText()
            .monospacedDigit()
            .foregroundStyle(Color.rollInk)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(18)
            .rollPanel()
            .accessibilityElement(children: .combine)
            if let note = copy.note { WarningNote(text: note) }
        }
        if flow.purpose == .newMac {
            text([flow.chosenCopy.map(RecoveryTexts.whatIsLost), RecoveryTexts.oldMacFirst].compactMap(\.self).joined(separator: " "), muted: true)
            if let archive = (environment.setup?.destinations ?? []).first(where: { !$0.isReadableAtOnce }) {
                text(RecoveryTexts.coldArchive(archive.placeName), muted: true)
            }
        } else {
            ForEach(RecoveryTexts.copiedDiskParagraphs, id: \.self) { text($0, muted: true) }
        }
        if !flow.earlierCopies.isEmpty {
            if showsCopies {
                copies
            } else {
                Button("Choose an earlier copy") { showsCopies = true }
                    .buttonStyle(.roll(small: true))
            }
        }
        if let problem = flow.problem { WarningNote(text: problem) }
    }

    private var copies: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(flow.found?.copies ?? []) { copy in
                CopyRow(copy: copy, isChosen: copy.id == flow.chosenCopyID) { flow.choose(copy.id) }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Copies of your library")
    }

    // MARK: Loading and done

    @ViewBuilder private var loading: some View {
        working("Leave Album open, and your backup place connected.").frame(maxWidth: .infinity)
    }

    private var status: RecoveryStatus { environment.recovery.status }

    @ViewBuilder private var done: some View {
        let keys = environment.recovery.keys
        let next = RecoveryTexts.useAgain(keys)
        // Why this Mac only shows the library comes before what goes on meanwhile.
        if let next {
            doneNotes(keys)
            text(next)
        }
        if case .fillingIn(let done, let total) = status.phase {
            text(RecoveryTexts.photosComeBack(keys))
            text("\(RecoveryTexts.fillTitle(done: done, total: total)).", muted: true)
                .monospacedDigit()
        }
        if next == nil { doneNotes(keys) }
        if !status.waiting.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                text(RecoveryTexts.waitingLine(status.waiting.count))
                WaitingPhotosList(photos: Array(status.waiting.prefix(3)), places: environment.setup?.destinations.count ?? 0)
                if status.waiting.count > 3 { text("The Backup page has the whole list.", muted: true) }
            }
        }
        if SetupCheck.placesSaved(environment.setup) == 1 {
            text("Only one backup place is connected. Add the other one in Settings.", muted: true)
        }
    }

    private func doneNotes(_ keys: KeysStatus?) -> some View {
        ForEach(RecoveryTexts.doneNotes(status, keys: keys), id: \.self) { WarningNote(text: $0) }
    }

    // MARK: Parts

    private func text(_ text: String, muted: Bool = false) -> some View {
        Text(text)
            .rollText()
            .foregroundStyle(muted ? Color.rollMuted : .rollInk)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func working(_ text: String) -> some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            Text(text).rollText().foregroundStyle(Color.rollMuted).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func run(_ job: @escaping @MainActor () async -> Void) { Task { await job() } }
}

/// One saved copy of the library in the list of the earlier ones.
private struct CopyRow: View {
    var copy: LibraryCopy
    var isChosen: Bool
    var choose: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: choose) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Image(systemName: Icons.check)
                    .font(.system(size: 11, weight: .bold))
                    .opacity(isChosen ? 1 : 0)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).fontWeight(.medium)
                    Text(RecoveryTexts.contents(copy)).foregroundStyle(Color.rollMuted)
                }
                Spacer(minLength: 0)
            }
            .rollText()
            .monospacedDigit()
            .multilineTextAlignment(.leading)
            .foregroundStyle(Color.rollInk)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous)
                    .fill(isChosen || hovering ? Color.rollFill : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    /// "Today, 11:49", and what the first one is.
    private var title: String {
        let moment = RecoveryTexts.moment(copy.date)
        return moment.prefix(1).uppercased() + moment.dropFirst() + (copy.isSuggested ? " (suggested)" : "")
    }
}

/// Photos whose file is in no place that Album can read, by name and date, with the reason.
struct WaitingPhotosList: View {
    var photos: [WaitingPhoto]
    /// How many backup places there are.
    var places: Int
    var centred = false

    var body: some View {
        LazyVStack(alignment: centred ? .center : .leading, spacing: 12) {
            ForEach(photos) { photo in
                VStack(alignment: centred ? .center : .leading, spacing: 2) {
                    Text("\(photo.name), \(Formats.date(photo.date, pattern: "d MMMM yyyy", offsetSeconds: nil))")
                        .foregroundStyle(Color.rollInk)
                    Text(RecoveryTexts.reason(photo.reason, places: places))
                        .foregroundStyle(Color.rollMuted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .multilineTextAlignment(centred ? .center : .leading)
                .accessibilityElement(children: .combine)
            }
        }
        .rollText()
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: centred ? .center : .leading)
    }
}
