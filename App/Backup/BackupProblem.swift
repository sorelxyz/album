import RollEngine

/// What stops the backup and needs the user: one text and one thing to do. Pure, for tests.
///
/// Waiting for the internet, for power or for a drive is no problem: the headline says it, and it ends by itself.
struct BackupProblem: Equatable {
    enum Action: Equatable {
        case setUpKeys
        /// No backup place is set up: the settings have the forms.
        case openSettings
        case tryAgain
        /// Photos are in no backup place: the page lists them.
        case showWaiting
        /// The library came with a copied disk: one of its keys opens it.
        case typeKey

        var title: String {
            switch self {
            case .setUpKeys: "Set up keys"
            case .openSettings: "Set up"
            case .tryAgain: "Try again"
            case .showWaiting: "Show them"
            case .typeKey: "Type your key"
            }
        }
    }

    var text: String
    var action: Action?

    /// `setup`: nil until the engine said it. Then nobody knows what would help, so there is a text and no button.
    /// `copyFailed`: files of the last import did not come in; a new try of the backup does not help them.
    static func make(
        words: BackupWords, pause: PauseReason?, setup: SetupState?, copyFailed: Bool = false,
        recovery: RecoveryStatus = .idle, keys: KeysStatus? = nil
    ) -> BackupProblem? {
        let message = words.state == .attention ? words.detail : nil
        if let message, keys?.movedFromAnotherMac == true { return BackupProblem(text: message, action: .typeKey) }
        if let message, Engine.isMissingPhotosMessage(message) {
            return BackupProblem(text: message, action: recovery.waiting.isEmpty ? nil : .showWaiting)
        }
        if setup?.hasKeys == false, pause == .missingKeys || message != nil {
            return BackupProblem(text: message ?? "Set up the keys first.", action: .setUpKeys)
        }
        if let message {
            if copyFailed || setup == nil { return BackupProblem(text: message, action: nil) }
            return BackupProblem(text: message, action: SetupCheck.destinationsMissing(setup) ? .openSettings : .tryAgain)
        }
        if words.state != .safe, case .destinationError(let id, let message)? = pause {
            return BackupProblem(text: "\((setup?.destinations ?? []).placeName(id)): \(message)", action: .tryAgain)
        }
        return nil
    }
}

extension BackupProblem {
    /// The problem on the Backup page. The two ways to a setup are only there while the engine answers.
    @MainActor static func of(_ environment: AppEnvironment, copyFailed: Bool = false) -> BackupProblem? {
        var problem = make(
            words: environment.backupWords, pause: environment.backupProgress.pause, setup: environment.setup, copyFailed: copyFailed,
            recovery: environment.recovery.status, keys: environment.recovery.keys)
        if !environment.knowsSetup, [.setUpKeys, .openSettings].contains(problem?.action) { problem?.action = nil }
        return problem
    }
}
