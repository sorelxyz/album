import Observation

/// Which part of the settings is open. The list stays behind its page, and a page is there until it is back in its row.
@MainActor
@Observable
final class SettingsPages {
    /// The part whose page is there, also while it goes back.
    private(set) var part: SettingsPart?
    /// False: the page is as small as its row, or on its way there.
    private(set) var isOpen = false
    /// The person came from "Open Settings" on the black screen, to type the key.
    private(set) var takesKeyboard = false
    /// The id of the backup place that is being connected.
    private(set) var connecting: String?
    /// The kind of that place. Without one the places show again.
    var choice: PlaceChoice? {
        didSet { if choice == nil { connecting = nil } }
    }

    /// A row was chosen. `grow` follows when the page is there, so that it can grow from the row.
    func open(_ part: SettingsPart) {
        if part != self.part { leave(for: part) }
    }

    func grow() { isOpen = part != nil }

    /// Without a row: the page is there at once.
    func show(_ part: SettingsPart) {
        leave(for: part)
        isOpen = true
    }

    private func leave(for part: SettingsPart) {
        (self.part, isOpen, takesKeyboard, choice) = (part, false, false, nil)
    }

    /// One step: from the fields of a new place to the places, then to the list.
    func back() {
        if choice != nil { choice = nil } else { isOpen = false }
    }

    /// The page arrived in its row, if nobody opened it again meanwhile.
    func closed() {
        if !isOpen { part = nil }
    }

    func connect(_ id: String, _ choice: PlaceChoice) {
        (self.choice, connecting) = (choice, id)
    }

    /// The links from the rest of the app, and `ROLL_DEV_ROUTE` (`asked`). Each one counts once.
    func follow(_ shell: ShellState, asked: SettingsPart? = nil) {
        if let asked { show(asked) }
        let links: [(ReferenceWritableKeyPath<ShellState, Bool>, SettingsPart)] = [
            (\.opensPlacesSettings, .places), (\.opensSharingSettings, .sharing), (\.opensAISettings, .ai),
        ]
        for (flag, part) in links where shell[keyPath: flag] {
            shell[keyPath: flag] = false
            show(part)
            takesKeyboard = part == .ai
        }
    }
}
