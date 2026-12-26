import AppKit
import RollEngine

/// What Album asks before it quits, one question after the other. The password comes first: only this app has it.
/// An answer throws nothing away, because a later one, also during a logout, can still keep Album open.
@MainActor
enum QuitQuestions {
    /// True when nothing speaks against it, or when the user wants it all the same.
    static func mayQuit(
        sharing: ShareCenter, keys: KeysSetupModel, asksAboutUploads: Bool,
        ask: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }
    ) -> Bool {
        let passwords = sharing.uncopiedPasswords
        if !passwords.isEmpty {
            let alert = question(
                ShareTexts.quitTitle(passwords.count), ShareTexts.quitMessage(passwords.map(\.album)),
                ShareTexts.quitButtons(passwords.count))
            alert.buttons.last?.keyEquivalent = "\u{1b}"
            switch ask(alert) {
            case .alertFirstButtonReturn: sharing.copyAllPasswords()
            // The password stays here: the next question can still keep Album open.
            case .alertSecondButtonReturn: break
            default: return false
            }
        }
        if keys.holdsUnconfirmedKey {
            let alert = question("Quit without confirming the paper key?", KeysSetupModel.leaveWarning, ["Stay", "Quit"])
            // The key stays on screen: the next question can still keep Album open. It goes with the app, and only then.
            guard ask(alert) == .alertSecondButtonReturn else { return false }
        }
        guard asksAboutUploads else { return true }
        return ask(question(QuitRule.question, QuitRule.explanation, ["Keep open", "Quit"])) == .alertSecondButtonReturn
    }

    /// The first button has Return.
    private static func question(_ text: String, _ explanation: String, _ buttons: [String]) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = text
        alert.informativeText = explanation
        for title in buttons { alert.addButton(withTitle: title) }
        return alert
    }
}
