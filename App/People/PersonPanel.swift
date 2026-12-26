import SwiftUI

/// The open panel of a person: a new name, or the person to join with.
struct PersonPrompt: Equatable {
    enum Kind {
        case name, join
    }

    var kind: Kind
    var person: Person
}

/// "Rename…" and "Join with…": one field and a list of people, as the add-to-album list. Arrows move, Return chooses,
/// Escape closes.
struct PersonPanel: View {
    var environment: AppEnvironment
    var prompt: PersonPrompt
    var people: [Person]
    /// Hidden people: only a name that one of them has makes a row.
    var hidden: [Person] = []
    var choose: (PersonChoice) -> Void
    var close: () -> Void

    @State private var text = ""
    /// The row that Return takes. The pointer does not change it: a row can come to rest under the pointer, and a join
    /// cannot be undone.
    @State private var highlighted: Int?
    @State private var hovered: PersonChoice.ID?
    @FocusState private var focused: Bool

    private var rows: [PersonChoice] {
        switch prompt.kind {
        case .name: PersonChoice.naming(prompt.person, text: text, in: people, hidden: hidden)
        case .join: PersonChoice.joining(prompt.person, text: text, in: people)
        }
    }

    private var placeholder: String {
        switch prompt.kind {
        case .name: "Name"
        case .join: prompt.person.name.map { "Join \($0) with" } ?? "Join with"
        }
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.rollBackground.opacity(0.72)
                .contentShape(Rectangle())
                .onTapGesture(perform: close)
            GeometryReader { proxy in
                panel(maxHeight: proxy.size.height * 0.6)
                    .frame(width: min(440, proxy.size.width * 0.86))
                    .frame(maxWidth: .infinity)
                    .padding(.top, proxy.size.height * 0.16)
            }
        }
        .onAppear {
            if prompt.kind == .name { text = prompt.person.name ?? "" }
        }
        // In `onAppear` the field does not get the focus when the list has people.
        .task { focused = true }
        // Nothing is chosen in the whole list, so that Return alone joins nobody.
        .onChange(of: text) { highlighted = text.isEmpty ? nil : 0 }
    }

    private func panel(maxHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                PersonPicture(person: prompt.person, size: CGSize(width: 32, height: 32), environment: environment)
                TextField(placeholder, text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 18))
                    .foregroundStyle(Color.rollInk)
                    .focused($focused)
                    .onSubmit(submit)
                    .onKeyPress(.downArrow) { move(1) }
                    .onKeyPress(.upArrow) { move(-1) }
                    .onKeyPress(.escape) {
                        close()
                        return .handled
                    }
            }
            .padding(.horizontal, 10)
            .frame(height: 46)
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                            Button { choose(row) } label: { line(row, on: index == highlighted) }
                                .buttonStyle(.plain)
                                .onHover { inside in
                                    if inside { hovered = row.id } else if hovered == row.id { hovered = nil }
                                }
                                .id(row.id)
                        }
                    }
                }
                .scrollIndicators(.never)
                // Whole rows only.
                .frame(maxHeight: min(CGFloat(rows.count), (maxHeight / 46).rounded(.down)) * 46)
                .onChange(of: highlighted) { _, index in
                    if let index, rows.indices.contains(index) { scroll.scrollTo(rows[index].id) }
                }
            }
            if prompt.kind == .join {
                Text("You cannot take two people apart again.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.rollMuted)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }
        }
        .padding(8)
        .rollPanel()
    }

    private func line(_ row: PersonChoice, on: Bool) -> some View {
        HStack(spacing: 10) {
            switch row {
            case .save(let name):
                GlyphIcon(.tick).frame(width: 32, height: 32)
                Text(name).lineLimit(1)
                Spacer(minLength: 8)
            case .join(let person):
                PersonPicture(person: person, size: CGSize(width: 32, height: 32), environment: environment)
                Text(PeopleScan.menuLabel(person.summary))
                    .foregroundStyle(person.name == nil ? Color.rollMuted : .rollInk)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(prompt.kind == .name ? "Join" : person.count.formatted())
                    .monospacedDigit()
                    .foregroundStyle(Color.rollMuted)
            }
        }
        .font(.system(size: 13.5))
        .foregroundStyle(Color.rollInk)
        .padding(.horizontal, 10)
        .frame(height: 46)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(on ? Color.rollFill2 : hovered == row.id ? Color.rollFill2.opacity(0.5) : .clear))
        .contentShape(Rectangle())
    }

    private func move(_ step: Int) -> KeyPress.Result {
        guard !rows.isEmpty else { return .handled }
        highlighted = highlighted.map { min(max($0 + step, 0), rows.count - 1) } ?? 0
        return .handled
    }

    private func submit() {
        if let highlighted, rows.indices.contains(highlighted) {
            choose(rows[highlighted])
        } else if prompt.kind == .name {
            // The name did not change.
            close()
        }
    }
}
