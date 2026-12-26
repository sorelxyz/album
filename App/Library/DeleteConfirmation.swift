import AppKit

/// ⌫ (and ⌘⌫, forward delete) in the library and the photo view.
enum DeleteKey {
    static func matches(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.option, .control, .shift])
        return modifiers.isEmpty && (event.keyCode == 51 || event.keyCode == 117)
    }
}

/// The question before Delete, and the message when it fails.
@MainActor
enum DeleteConfirmation {
    /// Up to this many photos go to Recently Deleted without a question: the message after it has an Undo. More than
    /// this is easily a slip (⌘A, ⌫), and it stops the backup of every one of them.
    static let askAbove = 100

    /// "Move 200 items to Recently Deleted? You can restore them for 30 days." Runs `confirmed` on Delete.
    static func ask(count: Int, in window: NSWindow?, confirmed: @escaping @MainActor () -> Void) {
        let alert = NSAlert()
        alert.messageText = RecentlyDeletedTexts.moveTitle(count: count)
        alert.informativeText = RecentlyDeletedTexts.moveMessage
        // Not marked destructive: macOS would draw it in red, and the app is black and white only.
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        if let window {
            alert.beginSheetModal(for: window) { response in
                if response == .alertFirstButtonReturn { confirmed() }
            }
        } else if alert.runModal() == .alertFirstButtonReturn {
            confirmed()
        }
    }

    static func showFailure(_ error: any Error, in window: NSWindow?) {
        let alert = NSAlert()
        alert.messageText = "The items could not be deleted."
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }
}
