import AppKit
import RollEngine
import SwiftUI

/// The rules of a passphrase that somebody chooses: at least 12 characters. In a field of dots it is typed twice; where the person
/// sees it, once.
enum PassphraseRules {
    static let minimumLength = 12

    enum Problem: Equatable {
        case tooShort, different
        /// A space or a line break at an end. Nobody sees it, so nobody would type it again.
        case hiddenSpace
        /// The recovery would take it for a paper key.
        case looksLikePaperKey
        /// A character that looks like another one or like nothing, so the next keyboard would give another one.
        case unusualCharacter
    }

    static func problem(_ passphrase: String, _ again: String) -> Problem? {
        if passphrase.unicodeScalars.contains(where: isUnusual) { return .unusualCharacter }
        if passphrase.count < minimumLength { return .tooShort }
        if passphrase != again { return .different }
        return nil
    }

    static func problem(shown passphrase: String) -> Problem? {
        if let first = passphrase.firstIndex(where: { !$0.isWhitespace }), let last = passphrase.lastIndex(where: { !$0.isWhitespace }),
           passphrase[first...last].unicodeScalars.contains(where: isUnusual) { return .unusualCharacter }
        if missing(passphrase) > 0 { return .tooShort }
        if passphrase.first?.isWhitespace == true || passphrase.last?.isWhitespace == true { return .hiddenSpace }
        return RecoveryKey.parse(passphrase).kind == .passphrase ? nil : .looksLikePaperKey
    }

    /// Only for a new passphrase. An old one can have such characters, and it must open its backup.
    private static func isUnusual(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x20: false
        // Hyphens and dashes, curly quotes, the ellipsis.
        case 0x2010...0x2015, 0x2018...0x201F, 0x2026: true
        default: scalar.properties.isWhitespace || [.control, .format].contains(scalar.properties.generalCategory)
        }
    }

    /// How many characters are still needed.
    static func missing(_ passphrase: String) -> Int { max(0, minimumLength - passphrase.count) }

    static func message(_ problem: Problem) -> String {
        switch problem {
        case .tooShort: "Use at least \(minimumLength) characters."
        case .different: "The two passphrases are not the same."
        case .hiddenSpace: "Remove the space at the start or the end. You would not see it on paper."
        case .looksLikePaperKey: "This starts like a paper key. Choose another passphrase."
        case .unusualCharacter: "Use normal spaces and quotes, so you can type it on any keyboard."
        }
    }
}

/// The check that the recovery key was written down or printed: the last 6 characters.
enum RecoveryConfirmation {
    static let length = 6

    static func matches(typed: String, key: String) -> Bool {
        let typed = typed.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return typed.count == length && key.uppercased().hasSuffix(typed)
    }
}

/// Whether the first run is needed: keys or destinations are missing. The facts come from the
/// engine (`setupState()`); only the paper-key confirmation is the app's own (`KeysState`).
enum SetupCheck {
    /// What this app knows about the recovery key of the engine's keys.
    enum KeysState: String, Equatable {
        /// This app never created keys.
        case none
        /// The engine made keys, but the user did not confirm the recovery key. The recovery
        /// identity cannot be shown again: the user must create new keys.
        case unconfirmed
        /// The user typed the last 6 characters of the recovery key.
        case confirmed
    }

    static let keysStateKey = "roll.setup.keysState"
    static func keysState(_ defaults: UserDefaults = .standard) -> KeysState {
        defaults.string(forKey: keysStateKey).flatMap(KeysState.init(rawValue:)) ?? .none
    }

    static func setKeysState(_ state: KeysState, _ defaults: UserDefaults = .standard) {
        defaults.set(state.rawValue, forKey: keysStateKey)
        // The keys are in use: no words wait for the paper any more.
        if state != .unconfirmed { defaults.removeObject(forKey: wordsShownKey) }
    }

    /// Six words were on the screen, and no keys were confirmed since then. Only this fact is saved, never a word: the person can
    /// have those words on paper, and the next ones are other ones.
    static let wordsShownKey = "roll.setup.wordsShown"
    static func wordsWereShown(_ defaults: UserDefaults = .standard) -> Bool {
        keysState(defaults) != .confirmed && defaults.bool(forKey: wordsShownKey)
    }

    static func rememberWordsWereShown(_ defaults: UserDefaults = .standard) {
        if keysState(defaults) != .confirmed { defaults.set(true, forKey: wordsShownKey) }
    }

    /// How many of the two backup places the engine has. Nil: not loaded yet.
    static func placesSaved(_ setup: SetupState?) -> Int? {
        setup.map { BackupRule.placesConfigured($0.destinations.map(\.id)) }
    }

    /// The engine has no backup place: one is enough to start. Nil (not loaded yet) counts as complete, so
    /// the first run never flashes.
    static func destinationsMissing(_ setup: SetupState?) -> Bool { placesSaved(setup) == 0 }

    /// The engine has no keys. Nil (not loaded yet) counts as complete.
    static func keysMissing(setup: SetupState?, keysState: KeysState) -> Bool {
        guard let setup else { return false }
        return !setup.hasKeys
    }

    /// The engine has keys in use, but this app showed their recovery key and the user never
    /// confirmed it. Only keys from a build before pending keys can be in this state: the engine now
    /// uses new keys only after `confirmRecoveryKey`. The engine refuses new keys once keys exist (no key
    /// rotation yet), so this is a warning in the settings, not the first run.
    static func recoveryUnconfirmed(setup: SetupState?, keysState: KeysState) -> Bool {
        setup?.hasKeys == true && keysState == .unconfirmed
    }

    /// The engine made keys whose recovery key was never confirmed (the app quit, or the user left
    /// the recovery step). They are not used: the keys form asks for new keys with a warning.
    static func keysPending(_ setup: SetupState?) -> Bool {
        setup?.hasKeys == false && setup?.keysPending == true
    }

    static func needsFirstRun(setup: SetupState?, keysState: KeysState) -> Bool {
        keysMissing(setup: setup, keysState: keysState) || destinationsMissing(setup)
    }

    /// The saved settings of a destination, for the forms.
    static func settings(_ id: String, in setup: SetupState?) -> DestinationSettings? {
        setup?.destinations.first { $0.id == id }
    }
}

/// Creating the keys: passphrase, then the recovery key to print and confirm.
///
/// The engine makes the keys as pending keys and never stores the recovery identity, so the
/// recovery step holds the only copy. The engine uses the keys only after the confirmation
/// (`confirmRecoveryKey`). While the step is on screen, the app does not let the user leave without
/// an explicit acknowledgement (`leave`); after one, the pending keys are not used and the user
/// creates keys again.
@MainActor
@Observable
final class KeysSetupModel {
    enum Step: Equatable {
        case passphrase
        case recovery(RecoveryKit)
        case done
    }

    /// The text of the confirmation before the recovery key is thrown away.
    static let leaveWarning = "If you leave now, the paper key is lost and Album does not use these keys. "
        + "You must create new keys before backups start."

    /// The keys form after keys were made but their recovery key was not confirmed.
    static let pendingWarning = "The paper key of the last keys was not confirmed, so Album does not use those keys. "
        + "The passphrase and the paper key that you wrote down for them open nothing. Create new keys, and confirm the new paper key."

    /// The settings text for keys whose recovery key was never confirmed.
    static let unconfirmedWarning = "You did not confirm your paper key, and Album cannot show it again. "
        + "If you have it on paper, check it here. Without it, nobody can open your backup when you lose the passphrase."

    private(set) var step = Step.passphrase
    /// The random passphrase on the tiles. Empty until a page shows them (`showWords`).
    private(set) var words: [String] = []
    /// Other words were on the screen before, and the person can have those on paper.
    private(set) var wordsAreNew = false
    /// The app has no word list, so the person must choose a passphrase.
    private(set) var hasNoList = false
    /// The person types their own passphrase.
    private(set) var usesOwn = false
    private var typedPassphrase = ""
    /// "It's on paper": the last six characters of the paper key are hidden and asked for.
    private(set) var asksForTheEnd = false
    var typedSuffix = ""
    private(set) var working = false
    private(set) var error: String?
    /// The date on the printed sheet.
    private(set) var created = Date()
    private(set) var keysState: SetupCheck.KeysState

    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored private let newWords: () -> [String]

    init(defaults: UserDefaults = .standard, newWords: @escaping () -> [String] = { PassphraseWords.six() }) {
        self.defaults = defaults
        self.newWords = newWords
        keysState = SetupCheck.keysState(defaults)
    }

    // MARK: The passphrase

    /// What the page shows, and what the engine gets: there is no other copy of it.
    var passphrase: String { usesOwn ? own : words.joined(separator: " ") }

    /// The text of the field for an own passphrase.
    var own: String {
        get { typedPassphrase }
        set { if !working { typedPassphrase = newValue } }
    }

    var problem: PassphraseRules.Problem? {
        guard !usesOwn else { return PassphraseRules.problem(shown: own) }
        return words.count == PassphraseWords.count ? nil : .tooShort
    }

    /// A page with the tiles opens. The same words come back until keys are made with them.
    func showWords() {
        guard words.isEmpty, !working, !usesOwn else { return }
        words = newWords()
        guard !words.isEmpty else {
            (usesOwn, hasNoList) = (true, true)
            return
        }
        wordsAreNew = SetupCheck.wordsWereShown(defaults)
        SetupCheck.rememberWordsWereShown(defaults)
    }

    /// A click on a tile. Not while the engine makes keys with these words.
    func replaceWord(at index: Int) {
        guard !working, !usesOwn else { return }
        words = PassphraseWords.replacing(index, in: words)
        error = nil
    }

    func useOwn() { choose(own: true) }
    func useWords() { choose(own: false) }

    private func choose(own: Bool) {
        guard !working else { return }
        (usesOwn, error) = (own, nil)
        showWords()
    }

    /// The line under the passphrase.
    var advice: String { wordsAreNew && !usesOwn ? Self.newWordsAdvice : Self.writeDown }
    static let writeDown = "Album does not keep it. Write it down now."
    static let newWordsAdvice = "These words are new. The ones you wrote down before no longer count. Write these down now."

    /// The page closes: nobody reads the person's own passphrase on it later. The words stay, because they can be on paper already.
    func forgetOwn() { typedPassphrase = "" }

    /// ⌘C on the tiles.
    func copyWords() {
        if !usesOwn, !words.isEmpty { copySecret(passphrase) }
    }

    /// ⌘C while the whole paper key is on the screen.
    func copyPaperKey() {
        if case .recovery(let kit) = step, !asksForTheEnd { copySecret(kit.recoveryIdentityBech32) }
    }

    /// It stays on this Mac, and apps with a history of the clipboard leave it out.
    private func copySecret(_ text: String) {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        item.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        ShareCenter.board.prepareForNewContents(with: .currentHostOnly)
        ShareCenter.board.writeObjects([item])
    }

    // MARK: The keys

    /// True while the recovery step shows a key that the user has not confirmed.
    var holdsUnconfirmedKey: Bool {
        if case .recovery = step { return true }
        return false
    }

    /// Starts the key creation; see `createKeys(engine:)`.
    func create(engine: any RollEngineAPI) {
        guard problem == nil, !working else { return }
        Task { await createKeys(engine: engine) }
    }

    func createKeys(engine: any RollEngineAPI) async {
        guard problem == nil, !working else { return }
        working = true
        error = nil
        let passphrase = passphrase
        do {
            // A helper that is silent now could make them later, when nobody sees their paper key.
            _ = try await engine.realSetupState()
            let kit = try await engine.setupKeys(passphrase: passphrase)
            created = Date()
            (words, usesOwn, typedPassphrase) = ([], false, "")
            (typedSuffix, asksForTheEnd) = ("", false)
            // The engine keeps these keys pending; until the confirmation they count as missing.
            setState(.unconfirmed)
            step = .recovery(kit)
        } catch {
            self.error = "The keys could not be created. \(RecoveryTexts.problem(error))"
        }
        working = false
    }

    /// "It's on paper".
    func askForTheEnd() {
        guard holdsUnconfirmedKey else { return }
        asksForTheEnd = true
    }

    /// The whole key again, to write it down or to compare it. The key stays unconfirmed.
    func showTheEnd() {
        guard !working else { return }
        (typedSuffix, asksForTheEnd, error) = ("", false, nil)
    }

    /// What is typed is the end of the key on the screen.
    var endIsRight: Bool {
        guard case .recovery(let kit) = step else { return false }
        return RecoveryConfirmation.matches(typed: typedSuffix, key: kit.recoveryIdentityBech32)
    }

    /// The last-6-characters check, then the engine commits the pending keys. Only both mark the keys
    /// as set up; when the engine fails, the recovery key stays on screen with the error.
    func confirmKeys(engine: any RollEngineAPI) async {
        guard case .recovery(let kit) = step, !working, endIsRight else { return }
        working = true
        error = nil
        do {
            try await engine.confirmRecoveryKey(recoveryRecipient: kit.recoveryRecipient)
            setState(.confirmed)
            (typedSuffix, asksForTheEnd) = ("", false)
            step = .done
        } catch {
            self.error = "The keys could not be saved. \(RecoveryTexts.problem(error))"
        }
        working = false
    }

    /// Asks to leave the keys pane. Refused (false) while an unconfirmed recovery key is on
    /// screen, unless the user acknowledged `leaveWarning`; then the key is thrown away, the engine's
    /// keys stay pending (not used), and the app asks for new keys.
    func leave(acknowledgingLoss: Bool) -> Bool {
        guard holdsUnconfirmedKey else { return true }
        guard acknowledgingLoss else { return false }
        (typedSuffix, asksForTheEnd) = ("", false)
        step = .passphrase
        // The page of the passphrase can be in front already.
        showWords()
        return true
    }

    /// The keys came from the backup, or the user typed the right paper key: then the paper key is confirmed.
    func keysWork(withPaperKey: Bool) { setState(withPaperKey ? .confirmed : .none) }

    private func setState(_ state: SetupCheck.KeysState) {
        keysState = state
        SetupCheck.setKeysState(state, defaults)
    }
}

/// A passphrase and a paper key are in it: never in a log, a message or a dump.
extension KeysSetupModel: @MainActor CustomReflectable {
    var customMirror: Mirror { Mirror(self, children: []) }
}

/// The paper key in groups, as the page shows it: together they are the whole key. The last group is what the check asks for.
struct PaperKeyGroups: Equatable {
    /// `AGE-SECRET-KEY-1`, the same in every key.
    let start: String
    /// One or two lines of groups of six characters. The group before the last one can be shorter.
    let lines: [[String]]

    init(_ key: String) {
        let prefix = "AGE-SECRET-KEY-1"
        start = key.hasPrefix(prefix) ? prefix : ""
        let rest = Array(key.dropFirst(start.count)), body = rest.dropLast(RecoveryConfirmation.length)
        var groups = stride(from: 0, to: body.count, by: 6).map { String(body[$0..<min($0 + 6, body.count)]) }
        groups.append(String(rest.suffix(RecoveryConfirmation.length)))
        let first = groups.count > 5 ? (groups.count + 1) / 2 : groups.count
        lines = [Array(groups[..<first]), Array(groups[first...])].filter { !$0.isEmpty }
    }

    var last: String { lines.last?.last ?? "" }
}

/// The keys pane of the settings while there are no keys yet (`KeysSection` shows them later). The first run has its own page.
struct KeysSetupView: View {
    @Bindable var model: KeysSetupModel
    var engine: any RollEngineAPI
    /// The engine has keys whose recovery key was never confirmed (`SetupCheck.keysPending`).
    var keysPending = false
    /// A saved place already has a library: opens the pages that bring it back.
    var bringBack: () -> Void
    var finished: () -> Void

    /// The lost-key guard: new keys are made only when no saved place holds keys.
    @State private var guardModel = RestoreKeysModel()

    var body: some View {
        Group {
            switch model.step {
            case .passphrase:
                guardedForm
            case .recovery:
                // The paper key is over the whole window (`RecoveryOverlay`).
                EmptyView()
            case .done:
                existing
            }
        }
        .onChange(of: model.step) { if model.step == .done { finished() } }
        .onDisappear { model.forgetOwn() }
    }

    /// Checks the saved places first. No "Create keys" when one of them has the keys of a library: that library comes back.
    @ViewBuilder private var guardedForm: some View {
        Group {
            switch guardModel.state {
            case .none:
                passphraseForm
            case .found:
                foundLibrary
            case .checking, .unreachable:
                KeyCheckNote(model: guardModel, engine: engine)
            }
        }
        .task {
            await guardModel.check(engine: engine)
        }
    }

    private var foundLibrary: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("This backup place already has an Album library. Bring it back with one of its keys, or choose another folder or bucket for a new library.")
                .font(.system(size: 13.5))
                .foregroundStyle(Color.rollInk)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer(minLength: 0)
                Button("Bring it back", action: bringBack)
                    .buttonStyle(.roll(.primary))
            }
        }
    }

    private var existing: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Your keys are ready. Every file is encrypted before it leaves this Mac.")
                .font(.system(size: 13.5))
                .foregroundStyle(Color.rollInk)
            Text("Keep the paper key in a safe place away from this Mac.")
                .font(.system(size: 13.5))
                .foregroundStyle(Color.rollMuted)
        }
    }

    private var passphraseForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            if keysPending || model.keysState == .unconfirmed {
                WarningNote(text: KeysSetupModel.pendingWarning)
            }
            Text("Album encrypts every file before it leaves this Mac. Your passphrase opens your backup on a new Mac.")
                .font(.system(size: 13.5))
                .foregroundStyle(Color.rollInk)
                .fixedSize(horizontal: false, vertical: true)
            StartHeadline(head: .ofWords(model))
                .frame(maxWidth: .infinity)
            PassphraseEditor(model: model) { model.create(engine: engine) }
            WarningNote(
                text: "Nobody can recover your backups if you lose both this passphrase and the paper key. Album cannot reset them.")
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                if model.working { ProgressView().controlSize(.small) }
                Button("Create keys") { model.create(engine: engine) }
                    .buttonStyle(.roll(.primary))
                    .disabled(model.problem != nil || model.working)
                    .help("Create the keys with this passphrase")
            }
        }
    }
}

/// A label at the left and a control at the right, for forms.
struct FormRow<Content: View>: View {
    var label: String
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(.system(size: 13.5))
                .foregroundStyle(Color.rollInk)
                .frame(width: 120, alignment: .leading)
            content
        }
    }
}

/// A warning with the warning symbol.
struct WarningNote: View {
    var text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: Icons.warning)
                .font(.system(size: 12, weight: .semibold))
            Text(text)
                .font(.system(size: 12.5))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Color.rollInk)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
