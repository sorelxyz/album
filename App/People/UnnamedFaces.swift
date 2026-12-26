import SwiftUI

/// The faces without a name: one row, "Add a name" under each. A click turns the words into a field in place.
struct UnnamedFaces: View {
    static let side: CGFloat = 128

    var environment: AppEnvironment
    var people: [Person]
    /// Everyone, for the names that show while typing.
    var everyone: [Person]
    /// Ignored people: a name that one of them has shows as a join.
    var hidden: [Person] = []
    var width: CGFloat
    /// There is no wall above: all faces show at once.
    var alwaysAll: Bool
    @Binding var editing: Int64?
    @Binding var prompt: PersonPrompt?
    var choose: (PersonChoice, Person) -> Void
    var ignore: (Person) -> Void
    /// The cell of the open field grew: the names under it must be in view.
    var reveal: (Int64) -> Void

    @State private var showsAll = DevLaunchOptions.showsAllFaces
    /// The text in the open field.
    @State private var draft = DevLaunchOptions.typedName ?? ""

    var body: some View {
        let columns = Self.columns(width: width)
        let isCut = people.count > columns && !alwaysAll
        VStack(alignment: .leading, spacing: 14) {
            LazyVGrid(
                columns: Array(repeating: GridItem(.fixed(Self.side), spacing: Theme.gap, alignment: .top), count: columns),
                alignment: .leading, spacing: Theme.gap
            ) {
                ForEach(isCut && !showsAll ? Array(people.prefix(columns)) : people) { person in
                    UnnamedFace(
                        environment: environment, person: person, everyone: everyone, hidden: hidden, isEditing: editing == person.id,
                        draft: $draft,
                        startEditing: { edit(person) },
                        cancel: { if editing == person.id { editing = nil } },
                        choose: { choice in
                            if editing == person.id { editing = nil }
                            choose(choice, person)
                        },
                        ignore: { ignore(person) },
                        reveal: { reveal(person.id) })
                        .contextMenu {
                            Button("Add a name") { edit(person) }
                            Button("Join with…") { prompt = PersonPrompt(kind: .join, person: person) }
                                .disabled(everyone.count < 2)
                            Button("Ignore") { ignore(person) }
                            Divider()
                            Button("Show photos") { environment.route = .person(person.id) }
                        }
                        .id(person.id)
                }
            }
            if isCut {
                Button(showsAll ? "Show fewer" : "Show all \(people.count.formatted())") { showsAll.toggle() }
                    .buttonStyle(.roll(.secondary, small: true))
            }
        }
    }

    /// Opens the field under a face. A name typed under another face is saved first, when it is free.
    private func edit(_ person: Person) {
        guard editing != person.id else { return }
        if let last = people.first(where: { $0.id == editing }),
           let choice = Self.leaving(last, draft: draft, everyone: everyone + hidden) {
            choose(choice, last)
        }
        draft = ""
        editing = person.id
    }

    /// What happens to a typed name when the user goes somewhere else: a free name is saved. A name that someone has
    /// already would join the two for good, so it needs Return or a click ("Nora" can be the start of "Norah").
    static func leaving(_ person: Person, draft: String, everyone: [Person]) -> PersonChoice? {
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, PersonChoice.owner(of: name, in: everyone, except: person.id) == nil else { return nil }
        return .save(name)
    }

    static func columns(width: CGFloat) -> Int {
        max(1, Int((width + Theme.gap) / (side + Theme.gap)))
    }
}

private struct UnnamedFace: View {
    var environment: AppEnvironment
    var person: Person
    var everyone: [Person]
    var hidden: [Person]
    var isEditing: Bool
    @Binding var draft: String
    var startEditing: () -> Void
    var cancel: () -> Void
    var choose: (PersonChoice) -> Void
    var ignore: () -> Void
    var reveal: () -> Void

    @State private var hovering = DevLaunchOptions.hoversPeople

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: startEditing) {
                PersonPicture(
                    person: person, size: CGSize(width: UnnamedFaces.side, height: UnnamedFaces.side), environment: environment)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Add a name, \(Formats.count(person.count, "photo"))")
            .accessibilityAction(named: "Show photos") { environment.route = .person(person.id) }
            .accessibilityAction(named: "Ignore", ignore)
            .overlay(alignment: .topTrailing) {
                if hovering, !isEditing { IgnoreButton(action: ignore) }
            }
            if isEditing {
                NameField(
                    environment: environment, person: person, everyone: everyone, hidden: hidden, text: $draft,
                    cancel: cancel, choose: choose)
                    .padding(.top, 4)
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { _ in reveal() }
            } else {
                Button(action: startEditing) {
                    Text("Add a name")
                        .font(.system(size: 13.5))
                        .foregroundStyle(hovering ? Color.rollInk : .rollMuted)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHidden(true)
            }
        }
        .frame(width: UnnamedFaces.side)
        .onHover { hovering = $0 }
    }
}

/// The field under a face, and the names that fit the text. Return saves the text; an arrow or a click takes a name.
private struct NameField: View {
    var environment: AppEnvironment
    var person: Person
    var everyone: [Person]
    var hidden: [Person]
    @Binding var text: String
    var cancel: () -> Void
    var choose: (PersonChoice) -> Void

    /// The name that Return takes. Only the arrows change it: a join cannot be undone, and the pointer can rest on a name
    /// by chance.
    @State private var highlighted: Int?
    @State private var hovered: Int64?
    /// Return, Escape or a click decided. The field also loses the focus then, which must not save again.
    @State private var isDone = false
    @FocusState private var focused: Bool

    private var names: [Person] {
        let names = PersonChoice.matches(text, in: everyone, except: person.id, limit: 4)
        guard let owner = PersonChoice.owner(of: text, in: hidden, except: person.id) else { return names }
        return [owner] + names.prefix(3)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            TextField("Name", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(Color.rollInk)
                .padding(.horizontal, 9)
                .frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.rollFill))
                .focused($focused)
                .onSubmit(save)
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.upArrow) { move(-1) }
                .onKeyPress(.escape) {
                    finish(nil)
                    return .handled
                }
                .task { focused = true }
                .onChange(of: text) {
                    highlighted = nil
                    // The name under the pointer can leave the list.
                    if let hovered, !names.contains(where: { $0.id == hovered }) { self.hovered = nil }
                }
                .onChange(of: focused) { _, isFocused in
                    // A click on a name below also ends the editing; that click decides.
                    if !isFocused, hovered == nil {
                        finish(UnnamedFaces.leaving(person, draft: text, everyone: everyone + hidden))
                    }
                }
            VStack(spacing: 0) {
                ForEach(Array(names.enumerated()), id: \.element.id) { index, name in
                    Button { finish(.join(name)) } label: { row(name, on: index == highlighted) }
                        .buttonStyle(.plain)
                        .onHover { inside in
                            if inside { hovered = name.id } else if hovered == name.id { hovered = nil }
                        }
                }
            }
        }
        .padding(.bottom, 4)
    }

    private func row(_ other: Person, on: Bool) -> some View {
        HStack(spacing: 8) {
            PersonPicture(person: other, size: CGSize(width: 22, height: 22), environment: environment)
            Text(other.name ?? "")
                .font(.system(size: 13.5))
                .foregroundStyle(Color.rollInk)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 5)
        .frame(height: 32)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(on ? Color.rollFill : hovered == other.id ? Color.rollFill.opacity(0.5) : .clear))
        .contentShape(Rectangle())
    }

    private func move(_ step: Int) -> KeyPress.Result {
        guard !names.isEmpty else { return .handled }
        // Up from the first name goes back to the typed text.
        let next = (highlighted ?? -1) + step
        highlighted = next < 0 ? nil : min(next, names.count - 1)
        return .handled
    }

    private func save() {
        if let highlighted, names.indices.contains(highlighted) {
            finish(.join(names[highlighted]))
        } else {
            saveText()
        }
    }

    private func saveText() {
        finish(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : .save(text))
    }

    private func finish(_ choice: PersonChoice?) {
        guard !isDone else { return }
        isDone = true
        if let choice { choose(choice) } else { cancel() }
    }
}
