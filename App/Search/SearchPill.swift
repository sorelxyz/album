import SwiftUI

/// The closed search in the middle of the top bar. While the library shows a search it is the filter: black, with a sentence
/// that says what shows, and an × that shows everything again.
struct SearchPill: View {
    var model: SearchModel
    /// The space in which the pill reports its place.
    nonisolated static let space = "topBar"

    @State private var hovering = false

    var body: some View {
        let sentence = model.sentence
        ZStack(alignment: .trailing) {
            Button { model.open() } label: {
                Group {
                    if let sentence {
                        SearchSentenceView(sentence: sentence)
                    } else {
                        SearchPillWords()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Capsule().fill(sentence != nil ? Color.rollInk : hovering ? .rollFill2 : .rollFill))
                .opacity(isDrawn ? 1 : 0)
                // Also while the panel draws the pill: a click on its place answers at once.
                .overlay(Color.clear.contentShape(Capsule()))
            }
            .buttonStyle(.plain)
            .help(sentence?.text ?? "Search (⌘K)")
            .accessibilityLabel(sentence?.text ?? "Search")
            .accessibilityHint(sentence == nil ? "" : "Opens the search")
            .accessibilityActions {
                if sentence != nil { Button("Clear the search") { model.clear() } }
            }
            if sentence != nil {
                SearchClearButton(isDrawn: isDrawn) { model.clear() }
            }
        }
        .frame(height: SearchGeometry.pillHeight)
        .onHover { hovering = $0 }
        .animation(Motion.touch.animation, value: hovering)
        .animation(Motion.appear.animation, value: sentence == nil)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: { model.pillFrame = $0 }
        .onDisappear { model.pillFrame = nil }
        .task(id: model.needsNames) {
            if model.needsNames { model.refresh(keepsHighlight: true) }
        }
    }

    /// The panel that grows from the pill draws it, from the opening until the end of the closing motion.
    private var isDrawn: Bool { !(model.isPresented && model.growsFromPill) }
}

/// The magnifier, "Search" and its keys. The panel has the same at the start of its motion.
private struct SearchPillWords: View {
    var body: some View {
        HStack(spacing: 8) {
            GlyphIcon(.search, size: 17)
            SearchPillText()
            SearchPillKeys()
        }
        .foregroundStyle(Color.rollMuted)
        .padding(.leading, 11)
        .padding(.trailing, 8)
    }
}

struct SearchPillText: View {
    var body: some View {
        Text("Search")
            .font(.system(size: 13.5))
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SearchPillKeys: View {
    var body: some View {
        HStack(spacing: 3) {
            KeyBox("⌘", fill: .rollBackground)
            KeyBox("K", fill: .rollBackground)
        }
        .accessibilityHidden(true)
    }
}

/// The filter in words, in the middle of the bar. A sentence that does not fit ends with "…".
struct SearchSentenceView: View {
    var sentence: SearchSentence
    /// A name that is still on its way to its place, which stays empty until then.
    var missing: SearchRow.Target?

    var body: some View {
        SearchSentenceLayout {
            Text(words)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private var words: AttributedString {
        sentence.parts.reduce(into: AttributedString()) { words, part in
            var word = AttributedString(part.text)
            word.font = .system(size: SearchSentence.fontSize, weight: part.isName ? .bold : .regular)
            let isMissing = missing != nil && part.target == missing
            word.foregroundColor = isMissing ? .clear : part.isName ? .rollOnInk : .panelMuted
            words += word
        }
    }
}

/// The place that `SearchSentence` gives to a sentence.
private struct SearchSentenceLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for words in subviews {
            let place = SearchSentence.place(width: words.sizeThatFits(.unspecified).width, in: bounds.width)
            words.place(
                at: CGPoint(x: bounds.minX + place.x, y: bounds.midY), anchor: .leading,
                proposal: ProposedViewSize(width: place.width, height: nil))
        }
    }
}

/// The × at the right end of the bar.
struct SearchClearMark: View {
    var isHot = false

    static let size: CGFloat = 24

    var body: some View {
        GlyphIcon(.close, size: 13)
            .foregroundStyle(Color.rollOnInk)
            .frame(width: Self.size, height: Self.size)
            .background(Circle().fill(Color.rollOnInk.opacity(isHot ? 0.3 : 0.15)))
            .padding(.trailing, (SearchGeometry.pillHeight - Self.size) / 2)
    }
}

private struct SearchClearButton: View {
    var isDrawn: Bool
    var action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            SearchClearMark(isHot: hovering)
                .opacity(isDrawn ? 1 : 0)
                .overlay(Color.clear.contentShape(Rectangle()))
                .frame(maxHeight: .infinity)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(Motion.touch.animation, value: hovering)
        .help("Clear the search")
        .accessibilityLabel("Clear the search")
    }
}
