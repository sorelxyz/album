import RollEngine
import SwiftUI

/// The lost-key guard in the keys pane. Before new keys are made, the app asks the engine whether a saved
/// backup place already holds a backup's keys. When one does, that library comes back (`RecoveryView`); there is no way to
/// make new keys for that backup. When it has no photos yet, only its keys are restored here.
@MainActor
@Observable
final class RestoreKeysModel {
    enum State: Equatable {
        /// Asking the engine.
        case checking
        /// No saved place holds keys, and every place answered: new keys are fine.
        case none
        /// A saved place holds the keys of a backup.
        case found([KeyFileRef])
        /// Nothing was found, and nothing is known about some places (why, and what the user can do).
        case unreachable(String)
    }

    private(set) var state = State.checking
    /// The saved places that gave no answer in the last check.
    private(set) var silentPlaces: [DestinationSettings] = []
    var passphrase = ""
    var recoveryKey = ""
    private(set) var working = false
    private(set) var error: String?
    private(set) var restored = false
    /// The backup has no files yet, so the engine could not check the recovery key. The user decides.
    private(set) var needsUncheckedConfirmation = false

    static let uncheckedMessage = "Album could not check your paper key, because this backup has no files yet. "
        + "Check that you typed it as it is on the paper."

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Found keys win over places that did not answer: the backup exists, so the user restores it.
    static func state(for existing: ExistingKeys, places: [DestinationSettings] = []) -> State {
        if !existing.found.isEmpty { return .found(existing.found) }
        if !existing.unreachable.isEmpty { return .unreachable(RecoveryTexts.unanswered(existing, places: places)) }
        return .none
    }

    /// New keys are offered only when every saved place answered and none holds keys.
    var allowsNewKeys: Bool { state == .none }

    var canRestore: Bool {
        !working && !passphrase.isEmpty && !recoveryKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func check(engine: any RollEngineAPI) async {
        state = .checking
        silentPlaces = []
        // First: a helper that is silent names no place, and that would look like "no place has keys".
        guard let places = await RecoveryAnswer.places(engine) else {
            state = .unreachable(RecoveryTexts.noAnswer)
            return
        }
        let existing = await engine.existingBackupKeys()
        silentPlaces = places.filter { existing.unreachable.contains($0.id) }
        state = Self.state(for: existing, places: places)
    }

    /// "Check again": goes back to the fields.
    func dismissUncheckedConfirmation() { needsUncheckedConfirmation = false }

    func restore(engine: any RollEngineAPI, allowUnverifiedRecovery: Bool = false) async {
        guard canRestore else { return }
        working = true
        error = nil
        needsUncheckedConfirmation = false
        do {
            let paperKey = paperKey
            try await TypedWords.open(passphrase, plain: PassphraseWords.plainForm(passphrase)) {
                try await engine.restoreKeys(
                    passphrase: $0, recoveryIdentity: paperKey, allowUnverifiedRecovery: allowUnverifiedRecovery)
            }
            // The user holds the paper key, so the recovery key counts as confirmed.
            SetupCheck.setKeysState(.confirmed, defaults)
            restored = true
            // The recovery key is not kept after the call.
            passphrase = ""
            recoveryKey = ""
        } catch EngineError.recoveryKeyCannotBeChecked {
            needsUncheckedConfirmation = true
        } catch {
            self.error = RecoveryTexts.problem(error, key: .both)
        }
        working = false
    }

    /// The paper key as it is on the paper can have spaces and line ends in it.
    private var paperKey: String {
        if case .paperKey(let key) = RecoveryKey.parse(recoveryKey) { key } else { recoveryKey }
    }

    /// The page closed: what was typed goes with it.
    func forget() {
        (passphrase, recoveryKey) = ("", "")
        (error, needsUncheckedConfirmation) = (nil, false)
    }
}

/// The two fields of `Restore keys`, for a backup with keys and without photos. The buttons are in the footer of the page.
struct RestoreKeysView: View {
    @Bindable var model: RestoreKeysModel
    var submit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LabelledKeyField(label: "Passphrase", text: $model.passphrase, takesKeyboard: true, submit: submit)
            LabelledKeyField(label: "Paper key", prompt: "AGE-SECRET-KEY-1…", text: $model.recoveryKey, submit: submit)
            if model.needsUncheckedConfirmation {
                WarningNote(text: RestoreKeysModel.uncheckedMessage)
            } else if let error = model.error {
                WarningNote(text: error)
            }
            if model.working { ProgressView().controlSize(.small) }
        }
    }
}

/// The keys pane when the check found nothing safe to make keys on: looking, or a place did not answer.
struct KeyCheckNote: View {
    var model: RestoreKeysModel
    var engine: any RollEngineAPI

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch model.state {
            case .checking:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking for an existing backup…")
                        .font(.system(size: 13.5))
                        .foregroundStyle(Color.rollInk)
                }
            case .unreachable(let why):
                WarningNote(text: why)
                Button("Try again") { Task { await model.check(engine: engine) } }
                    .buttonStyle(.roll(small: true))
            case .none, .found:
                EmptyView()
            }
        }
    }
}
