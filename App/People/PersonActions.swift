import SwiftUI

/// The menu of a person's page, for the right side of the top bar: rename, join with someone, ignore.
struct PersonActions: View {
    var environment: AppEnvironment
    var personID: Int64

    @State private var model = PeopleModel()
    @State private var prompt: PersonPrompt?
    @State private var hovering = false

    var body: some View {
        let person = model.person(personID)
        Menu {
            if let person {
                PersonMenu(person: person, canJoin: model.shown.count > 1, prompt: $prompt) { ignore(person) }
            }
        } label: {
            GlyphIcon(.more)
                .frame(width: 32, height: 32)
                .foregroundStyle(Color.rollInk)
                .background(Circle().fill(hovering ? Color.rollFill : .clear))
                .contentShape(Circle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { hovering = $0 }
        .help("More")
        .accessibilityLabel("More")
        .opacity(person == nil ? 0 : 1)
        .disabled(person == nil)
        .windowPanel(prompt) { prompt in
            PersonPanel(environment: environment, prompt: prompt, people: model.shown, hidden: model.hidden) { choice in
                self.prompt = nil
                perform(choice, on: prompt.person)
            } close: {
                self.prompt = nil
            }
        }
        .task(id: environment.libraryRevision) {
            await model.load(environment.catalog)
            if let person = model.person(personID), prompt == nil, let kind = DevLaunchOptions.personPanel {
                prompt = PersonPrompt(kind: kind, person: person)
            }
        }
    }

    private func perform(_ choice: PersonChoice, on person: Person) {
        Task {
            let owner: Int64? = switch choice {
            case .save(let name):
                await model.rename(person, to: name, engine: environment.engine, toasts: environment.toasts)
            case .join(let target):
                await model.join(person, into: target, engine: environment.engine, toasts: environment.toasts)
            }
            // The person is part of someone else now: their page takes its place.
            if let owner, owner != personID, environment.route == .person(personID) { environment.route = .person(owner) }
        }
    }

    private func ignore(_ person: Person) {
        Task {
            let isIgnored = await model.ignore(person, engine: environment.engine, toasts: environment.toasts)
            if isIgnored, environment.route == .person(personID) { environment.route = .people }
        }
    }
}

/// The menu items of a person, on the wall and on their page.
struct PersonMenu: View {
    var person: Person
    var canJoin: Bool
    @Binding var prompt: PersonPrompt?
    var ignore: () -> Void

    var body: some View {
        Button(person.name == nil ? "Add a name…" : "Rename…") { prompt = PersonPrompt(kind: .name, person: person) }
        Button("Join with…") { prompt = PersonPrompt(kind: .join, person: person) }
            .disabled(!canJoin)
        Button("Ignore", action: ignore)
    }
}
