import RollEngine
import SwiftUI

/// The bar of the import review: back, the card and "8 of 98" (or "98 new" over all photos), "One by one / All", then
/// edit, details and "Import 64". After the last photo the page has the numbers and "Import", and the bar has none.
struct ImportTopBar: View {
    struct Actions {
        var close: () -> Void
        var setMode: (ImportReviewState.Mode) -> Void
        var toggle: (PhotoPanelTab) -> Void
        var importNow: () -> Void
        var addToAlbum: () -> Void
    }

    var environment: AppEnvironment
    var state: ImportReviewState
    var editor: ImportPhotoEditor
    var actions: Actions

    private var card: CardSummary? {
        environment.cards.first { $0.id == state.cardID }
    }

    /// Nothing to choose and nothing to import: only the way back.
    private var hasNew: Bool { state.selection.map { !$0.items.isEmpty } ?? false }

    /// With a selection the bar has its words, as in the library.
    private var selected: ImportSelection? {
        state.mode == .grid ? state.selection.flatMap { $0.selected.isEmpty ? nil : $0 } : nil
    }

    var body: some View {
        Group {
            if let selected { selectionBar(selected) } else { bar }
        }
        .padding(.leading, TrafficLights.barLeading(isFull: environment.shell.fullScreen.isFull))
        .padding(.trailing, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .gesture(WindowDragGesture())
        .task(id: StatusKey(card: card, pending: environment.status?.pendingUploads)) {
            state.cardStatus = await environment.engine.importStatus(cardID: state.cardID)
        }
    }

    /// "Clean card" depends on the card and on the open uploads: ask again when one changes.
    private struct StatusKey: Equatable {
        var card: CardSummary?
        var pending: Int?
    }

    private func selectionBar(_ selection: ImportSelection) -> some View {
        HStack(spacing: 4) {
            Text("\(selection.selected.count.formatted()) selected")
                .rollText(weight: .semibold)
                .monospacedDigit()
                .foregroundStyle(Color.rollInk)
                .padding(.leading, 8)
            Spacer(minLength: 12)
            Button("Add to album", action: actions.addToAlbum)
            Button("Skip") { selection.setKeepForSelection(false) }
            Button("Keep") { selection.setKeepForSelection(true) }
            Button("Done") { selection.clearSelection() }
        }
        .buttonStyle(.roll(.plain))
    }

    /// The pill stays in the middle while both sides have room. Beside the panel of a small window the words at the
    /// left go first, then the pill: Space does the same.
    private var bar: some View {
        ViewThatFits(in: .horizontal) {
            bar(heading(name: true, count: true))
            bar(heading(name: true, count: false))
            bar(heading(name: false, count: false))
            bar(heading(name: false, count: false), hasPill: false)
        }
    }

    private func bar(_ heading: some View, hasPill: Bool = true) -> some View {
        HStack(spacing: 8) {
            heading.frame(maxWidth: .infinity, alignment: .leading)
            if hasNew {
                if hasPill {
                    SegmentedPill(
                        items: [(.oneByOne, "One by one"), (.grid, "All")],
                        selection: Binding(get: { state.mode }, set: { actions.setMode($0) }))
                        .fixedSize()
                        .help("One by one or all (Space)")
                }
                HStack(spacing: 8) { trailing }
                    .fixedSize()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .monospacedDigit()
    }

    private func heading(name: Bool, count: Bool) -> some View {
        HStack(spacing: 8) {
            IconButton(glyph: .back, help: "Back", action: actions.close)
            if name {
                Text(card.map(CardTexts.tab) ?? "Card")
                    .rollText(weight: .semibold)
                    .foregroundStyle(Color.rollInk)
                    .padding(.leading, 4)
            }
            if count, let words = countWords {
                Text(words).rollText().foregroundStyle(Color.rollMuted)
            }
        }
        .lineLimit(1)
        .fixedSize()
    }

    private var countWords: String? {
        guard hasNew, let selection = state.selection else { return nil }
        if state.mode == .grid { return "\(selection.items.count.formatted()) new" }
        return selection.isAtEnd
            ? nil : ImportTexts.place(selection.place, of: selection.roundCount, again: selection.again)
    }

    @ViewBuilder private var trailing: some View {
        let count = state.selection?.keptCount ?? 0
        if state.mode == .oneByOne, state.selection?.current != nil {
            // A video has no editor.
            if editor.model != nil { panelButton(.edit, .edit, "Edit (E)") }
            panelButton(.info, .details, "Details (I)")
        }
        if state.mode == .grid || state.selection?.isAtEnd != true {
            Button("Import \(count.formatted())", action: actions.importNow)
                .buttonStyle(.roll(.primary))
                .disabled(count == 0 || state.starting)
        }
    }

    private func panelButton(_ glyph: Glyph, _ tab: PhotoPanelTab, _ help: String) -> some View {
        IconButton(glyph: glyph, help: help, isOn: state.shownTab(hasEditor: editor.model != nil) == tab) {
            actions.toggle(tab)
        }
    }
}
