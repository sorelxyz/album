import Observation
import RollCore
import RollEngine
import SwiftUI

/// The people the user ignores (`Catalog.hiddenPeople`), and "Bring back" (`setPersonHidden(false)` through the engine).
@MainActor
@Observable
final class HiddenPeopleModel {
    private(set) var people: [Person] = []
    var isShown = false
    /// Why the last "Bring back" failed; nil when it worked.
    private(set) var errorText: String?
    /// People brought back through the engine that the read-only catalog still lists as ignored.
    private var unhidden: Set<Int64> = []

    var shown: [Person] { people.filter { !unhidden.contains($0.id) } }

    func load(_ catalog: Catalog) async {
        let loaded = await Task.detached(priority: .userInitiated) {
            try? Person.load(try catalog.hiddenPeople(), from: catalog)
        }.value
        guard let people = loaded else { return }
        self.people = people
        unhidden = unhidden.filter { id in people.contains { $0.id == id } }
        if people.isEmpty { isShown = false }
    }

    func unhide(_ id: Int64, engine: any RollEngineAPI) async {
        unhidden.insert(id)
        do {
            try await engine.setPersonHidden(id: id, hidden: false)
            errorText = nil
        } catch {
            unhidden.remove(id)
            errorText = "This person could not be brought back. \(error.localizedDescription)"
        }
    }
}

/// "3 ignored" at the end of the page; it opens the pale faces of these people, each with "Bring back".
struct HiddenPeople: View {
    var environment: AppEnvironment
    var model: HiddenPeopleModel
    var width: CGFloat

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button(model.isShown ? "Close the ignored people" : "\(model.shown.count.formatted()) ignored") { model.isShown.toggle() }
                .buttonStyle(.roll(.secondary, small: true))
            if model.isShown {
                if let error = model.errorText {
                    Text(error).font(.system(size: 12.5)).foregroundStyle(Color.rollInk)
                }
                LazyVGrid(
                    columns: Array(
                        repeating: GridItem(.fixed(UnnamedFaces.side), spacing: Theme.gap, alignment: .top),
                        count: UnnamedFaces.columns(width: width)),
                    alignment: .leading, spacing: 14
                ) {
                    ForEach(model.shown) { person in
                        IgnoredPerson(environment: environment, person: person) {
                            let engine = environment.engine
                            Task { await model.unhide(person.id, engine: engine) }
                        }
                    }
                }
            }
        }
    }
}

private struct IgnoredPerson: View {
    var environment: AppEnvironment
    var person: Person
    var bringBack: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: bringBack) {
            VStack(alignment: .leading, spacing: 0) {
                PersonPicture(
                    person: person, size: CGSize(width: UnnamedFaces.side, height: UnnamedFaces.side), environment: environment)
                    .opacity(hovering ? 1 : 0.45)
                if let name = person.name {
                    Text(name)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(Color.rollInk)
                        .lineLimit(1)
                        .padding(.top, 8)
                }
                Text("Bring back")
                    .font(.system(size: 13.5))
                    .foregroundStyle(hovering ? Color.rollInk : .rollMuted)
                    .padding(.top, person.name == nil ? 8 : 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("Bring back \(person.name ?? "this person"), \(Formats.count(person.count, "photo"))")
    }
}
