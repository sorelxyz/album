import SwiftUI

/// Where the photo was taken, in the words of the user. A click turns the words into a field: Return saves, Esc goes back,
/// and an empty text takes the location away.
struct PhotoLocationRow: View {
    /// What happens while the user types. Pure, for tests.
    struct Typing: Equatable {
        private(set) var isOn = false
        var text = ""

        mutating func begin(_ place: String?) {
            text = place ?? ""
            isOn = true
        }

        /// The new location; nil when there is nothing to save. Only the first end counts: after Return the field also loses
        /// the keyboard.
        mutating func end(saves: Bool, place: String?) -> String? {
            guard isOn else { return nil }
            isOn = false
            let new = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return saves && new != place ?? "" ? new : nil
        }
    }

    static let add = "Add a location"

    var place: String?
    /// Nil: only words.
    var save: ((String) -> Void)?
    var ended: () -> Void = {}

    @State private var typing = Typing()
    @State private var isHovered = false
    @FocusState private var isFocused: Bool

    var body: some View {
        if typing.isOn {
            TextField(Self.add, text: $typing.text)
                .rollField()
                .focused($isFocused)
                .accessibilityLabel("Location")
                .onSubmit { end(saves: true) }
                .onExitCommand { end(saves: false) }
                .onAppear { isFocused = true }
                // A click beside the field keeps what was typed, and so does the way to another photo.
                .onChange(of: isFocused) { _, isFocused in if !isFocused { end(saves: true) } }
                .onDisappear { end(saves: true) }
                // The rows below stay where they are.
                .padding(.vertical, -8)
        } else if let place {
            Button { typing.begin(place) } label: {
                Text(place)
                    .fontWeight(.semibold)
                    .underline(isHovered && save != nil)
                    .foregroundStyle(Color.rollInk)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(save == nil)
            .onHover { isHovered = $0 }
            .help("Change the location")
            .accessibilityLabel("Location, \(place)")
        } else {
            InfoDrawerButton(title: Self.add) { typing.begin(nil) }
                .help("Only in Album. Links and saved files do not have it.")
        }
    }

    private func end(saves: Bool) {
        guard typing.isOn else { return }
        if let new = typing.end(saves: saves, place: place) { save?(new) }
        ended()
    }
}
