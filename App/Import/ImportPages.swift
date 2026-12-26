import RollEngine
import SwiftUI

/// The few words of the importer. Pure, for tests.
enum ImportTexts {
    static let nothingNew = "Nothing new on this card."

    /// The line over all photos.
    static func all(kept: Int, skipped: Int) -> String {
        skipped == 0
            ? "Everything comes in. Click a photo to leave it on the card." : summary(kept: kept, skipped: skipped)
    }

    /// "4 to keep, 3 stay on the card."
    static func summary(kept: Int, skipped: Int) -> String {
        let stay = skipped == 1 ? "1 stays on the card." : "\(skipped.formatted()) stay on the card."
        if skipped == 0 { return "\(kept.formatted()) to keep." }
        return kept == 0 ? stay : "\(kept.formatted()) to keep, \(stay)"
    }

    /// A part of the sentence after the last photo. A number opens its photos.
    struct EndPart: Equatable {
        var text: String
        var opens: ImportSelection.Again?
    }

    /// "Import 12 photos, leave 4 on the card." Photos in no pile come in too, so the sentence says when only some have none.
    static func end(coming: Int, skipped: Int, open: Int) -> [EndPart] {
        let total = coming + skipped
        let all = total > 2 ? "all " : ""
        let photos = EndPart(
            text: coming == 1 ? "1 photo" : "\(coming.formatted()) photos", opens: open > 0 ? .coming : .pile(.keep))
        var parts: [EndPart]
        if coming == 0 {
            parts = [
                EndPart(text: "Leave \(all)"),
                EndPart(text: skipped == 1 ? "1 photo" : skipped.formatted(), opens: .pile(.skip)),
                EndPart(text: " on the card."),
            ]
        } else if skipped == 0 {
            parts = [EndPart(text: "Import \(all)"), photos, EndPart(text: ".")]
        } else {
            parts = [
                EndPart(text: "Import "), photos, EndPart(text: ", leave "),
                EndPart(text: skipped.formatted(), opens: .pile(.skip)), EndPart(text: " on the card."),
            ]
        }
        if open > 0, open < total {
            parts += [
                EndPart(text: " "), EndPart(text: open.formatted(), opens: .open),
                EndPart(text: open == 1 ? " has no pile yet." : " have no pile yet."),
            ]
        }
        return parts
    }

    /// The sentence word by word, for its lines. A number stays with its noun, and a comma or full stop with the word
    /// before it.
    static func words(_ parts: [EndPart]) -> [[EndPart]] {
        var words: [[EndPart]] = [[]]
        for part in parts {
            guard part.opens == nil else {
                words[words.count - 1].append(part)
                continue
            }
            for (index, piece) in part.text.split(separator: " ", omittingEmptySubsequences: false).enumerated() {
                if index > 0 { words.append([]) }
                if !piece.isEmpty { words[words.count - 1].append(EndPart(text: String(piece))) }
            }
        }
        return words.filter { !$0.isEmpty }
    }

    /// Where the user is: "8 of 16", and in a round of "Go again" for one pile "1 of the 4 you skip".
    static func place(_ place: Int, of count: Int, again: ImportSelection.Again?) -> String {
        let words: String? = switch again {
        case nil, .all: nil
        case .coming: "to import"
        case .pile(.keep): "you keep"
        case .pile(.skip): "you skip"
        case .open: "without a pile"
        }
        let start = (place + 1).formatted()
        return words.map { "\(start) of the \(count.formatted()) \($0)" } ?? "\(start) of \(count.formatted())"
    }

    /// The first words when edits did not reach the engine, so the import did not start.
    static func unsavedEdits(_ fileNames: [String]) -> String {
        fileNames.count == 1
            ? "The edit of \(fileNames[0]) is not saved." : "\(fileNames.count.formatted()) edits are not saved."
    }

    static func importWithout(_ count: Int) -> String {
        count == 1 ? "Import without the edit" : "Import without the edits"
    }
}

/// A few centred words with a line below and the next steps.
struct ImportPage<Buttons: View>: View {
    var title: String
    var details: [String] = []
    @ViewBuilder var buttons: Buttons

    var body: some View {
        VStack(spacing: 0) {
            Text(title)
                .font(.system(size: 24, weight: .bold))
                .tracking(-0.5)
                .foregroundStyle(Color.rollInk)
                .accessibilityAddTraits(.isHeader)
            ForEach(details, id: \.self) { line in
                Text(line)
                    .rollText()
                    .monospacedDigit()
                    .foregroundStyle(Color.rollMuted)
                    .frame(maxWidth: 420)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 4)
            }
            HStack(spacing: 8) { buttons }.padding(.top, 16)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// After the last photo: one large sentence says what happens now. Its numbers open their photos, "Go again" opens all.
struct ImportEndPage: View {
    var selection: ImportSelection
    var state: ImportReviewState
    var importNow: () -> Void
    /// Back to the library, when nothing comes in.
    var done: () -> Void

    var body: some View {
        let parts = ImportTexts.end(
            coming: selection.keptCount, skipped: selection.skipped.count, open: selection.openCount)
        GeometryReader { proxy in
            let size = min(56, max(34, proxy.size.width * 0.06))
            VStack(spacing: size * 0.55) {
                EndSentence(parts: parts, size: size) { selection.goAgain($0) }
                    .frame(maxWidth: size * 12.5)
                HStack(spacing: 8) {
                    if selection.keptCount > 0 {
                        Button("Import", action: importNow)
                            .buttonStyle(.roll(.primary, large: true))
                            .keyboardShortcut(.defaultAction)
                            .disabled(state.starting)
                    } else {
                        Button("Done", action: done).buttonStyle(.roll(.primary, large: true))
                    }
                    Button("Go again") { selection.goAgain() }
                        .buttonStyle(.roll(.secondary, large: true))
                        .disabled(state.starting)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .onAppear { AccessibilityNotification.Announcement(parts.map(\.text).joined()).post() }
    }
}

/// The sentence in pale words, and its numbers in ink. The numbers are buttons, for the pointer and for VoiceOver.
private struct EndSentence: View {
    var parts: [ImportTexts.EndPart]
    var size: CGFloat
    var open: (ImportSelection.Again) -> Void

    var body: some View {
        CentredWords(gap: size * 0.2, lineHeight: (size * 1.08).rounded()) {
            ForEach(Array(ImportTexts.words(parts).enumerated()), id: \.offset) { _, word in
                HStack(spacing: 0) {
                    ForEach(Array(word.enumerated()), id: \.offset) { _, part in
                        if let which = part.opens {
                            EndNumber(text: part.text) { open(which) }
                        } else {
                            Text(part.text).foregroundStyle(Color.rollInk.opacity(0.27)).accessibilityHidden(true)
                        }
                    }
                }
                .fixedSize()
            }
        }
        .font(.system(size: size, weight: .bold))
        .tracking(-0.05 * size)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(parts.map(\.text).joined())
    }
}

private struct EndNumber: View {
    var text: String
    var action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(text)
                .underline(hovering)
                .foregroundStyle(Color.rollInk)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .pointerStyle(.link)
        .accessibilityLabel("\(text), go again")
    }
}

/// Sets words in centred lines that are about equally long, like `BalancedLines` does for one text.
private struct CentredWords: Layout {
    var gap: CGFloat
    var lineHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let widths = subviews.map { $0.sizeThatFits(.unspecified).width }
        let lines = Self.lines(widths, gap: gap, width: proposal.width ?? .infinity)
        let longest = lines.map { Self.width(widths[$0], gap: gap) }.max() ?? 0
        return CGSize(width: proposal.width ?? longest, height: CGFloat(lines.count) * lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let widths = subviews.map { $0.sizeThatFits(.unspecified).width }
        let full = Self.lines(widths, gap: gap, width: bounds.width).count
        let width = BalancedLines.width(in: bounds.width) {
            CGFloat(Self.lines(widths, gap: gap, width: $0).count)
        }
        var lines = Self.lines(widths, gap: gap, width: width)
        if lines.count != full { lines = Self.lines(widths, gap: gap, width: bounds.width) }
        for (row, line) in lines.enumerated() {
            var x = bounds.midX - Self.width(widths[line], gap: gap) / 2
            let y = bounds.minY + (CGFloat(row) + 0.5) * lineHeight
            for index in line {
                subviews[index].place(at: CGPoint(x: x, y: y), anchor: .leading, proposal: .unspecified)
                x += widths[index] + gap
            }
        }
    }

    private static func width(_ widths: ArraySlice<CGFloat>, gap: CGFloat) -> CGFloat {
        widths.reduce(0, +) + gap * CGFloat(max(widths.count - 1, 0))
    }

    /// As many words on each line as fit.
    private static func lines(_ widths: [CGFloat], gap: CGFloat, width: CGFloat) -> [Range<Int>] {
        var lines: [Range<Int>] = []
        var start = 0
        for index in widths.indices where index > start && Self.width(widths[start...index], gap: gap) > width {
            lines.append(start..<index)
            start = index
        }
        if start < widths.count { lines.append(start..<widths.count) }
        return lines
    }
}

/// A card whose photos are all in the library. "Clean card" shows only when the engine says that files on it are
/// safe to delete; the sheet asks again.
struct NothingNewPage: View {
    var environment: AppEnvironment
    var state: ImportReviewState
    var clean: () -> Void
    var done: () -> Void

    var body: some View {
        ImportPage(
            title: ImportTexts.nothingNew,
            details: [CardTexts.otherFilesLine(environment.cards.first { $0.id == state.cardID })].compactMap(\.self).map { $0 + "." }
        ) {
            if CleanTexts.offersClean(state.cardStatus) {
                Button("Clean card", action: clean).buttonStyle(.roll(.primary))
                Button("Done", action: done).buttonStyle(.roll(.secondary))
            } else {
                Button("Done", action: done).buttonStyle(.roll(.primary))
            }
        }
    }
}

/// Before the card's files are here, or when they could not be read.
struct ImportLoadingPage: View {
    var state: ImportReviewState
    var retry: () -> Void

    var body: some View {
        if let error = state.loadError {
            ImportPage(title: "This card cannot be read.", details: [error]) {
                Button("Try again", action: retry).buttonStyle(.roll(.primary))
            }
        } else {
            ProgressView()
                .controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
