import RollEngine

/// Whether "Where is your backup?" can go on. It looks only in places that are saved, so what is typed must be what is saved.
struct ConnectPage: Equatable {
    var canContinue: Bool
    /// Why it cannot go on, when that is not plain from the form.
    var hint: String?

    init(canContinue: Bool, hint: String?) { (self.canContinue, self.hint) = (canContinue, hint) }

    @MainActor init(_ forms: [DestinationForm]) {
        let changed = forms.first(where: \.isChanged)
        self.init(
            canContinue: changed == nil && Self.places(forms).contains(where: \.isReadableAtOnce),
            hint: changed.map { Self.hint($0, canClose: forms.contains(where: \.isSaved)) })
    }

    /// The answer of a test belongs to the page where it was asked, so "Back" waits for it.
    @MainActor static func canGoBack(_ forms: [DestinationForm]) -> Bool { !forms.contains { $0.phase == .working } }

    /// What to do with this form first. It names no button that is off or not there.
    @MainActor private static func hint(_ form: DestinationForm, canClose: Bool) -> String {
        guard form.kind == .local else { return "Test the connection of \(form.placeName) first." }
        guard form.problem == nil else { return "Choose a folder on \(form.placeName)" + (canClose ? ", or close it." : " first.") }
        return "Save \(form.placeName) first."
    }

    /// The places that Album can look in now: a server also needs a key that the user trusts.
    @MainActor static func places(_ forms: [DestinationForm]) -> [DestinationSettings] {
        forms.filter { $0.isSaved && ($0.kind != .sftp || $0.pinnedFingerprint != nil) }.map(\.settings)
    }
}
