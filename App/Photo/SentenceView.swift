import SwiftUI

/// The sentence as the headline of the details. A filled word with a link opens what it names; the pointer is all that
/// changes over it.
struct SentenceView: View {
    var sentence: PhotoSentence
    /// Nil in the importer: the words go nowhere.
    var open: ((PhotoSentence.Link) -> Void)?

    var body: some View {
        HeadlineText(parts: sentence.parts.map {
            HeadlineText.Part(text: Self.tied($0), isFilled: $0.isFilled, isLink: open != nil && $0.link != nil)
        }, isSmall: sentence.text.count > Self.longest) { index in
            if let link = sentence.parts[index].link { open?(link) }
        }
    }

    /// A longer question for the AI would fill the panel.
    static let longest = 80

    /// A line never ends with "in" or "a": they stay with the word after them. "July 2025" stays together too.
    static func tied(_ part: PhotoSentence.Part) -> String {
        let text = part.text
        if case .month = part.link { return text.replacingOccurrences(of: " ", with: "\u{A0}") }
        for end in ["in ", "on a "] where text.hasSuffix(end) {
            return String(text.dropLast(end.count)) + end.replacingOccurrences(of: " ", with: "\u{A0}")
        }
        return text
    }
}

/// A sentence as a headline: the words that matter are filled, the others pale. A click on a link gives its place in
/// `parts`.
struct HeadlineText: View {
    struct Part: Equatable {
        var text: String
        var isFilled = false
        var isLink = false
    }

    var parts: [Part]
    var isSmall = false
    var open: (Int) -> Void

    var body: some View {
        BalancedLines {
            Text(text)
                .font(.system(size: isSmall ? 20 : 29, weight: .bold))
                .tracking(isSmall ? -0.4 : -1)
                .fixedSize(horizontal: false, vertical: true)
        }
        // The links take the tint.
        .tint(Color.rollInk)
        .environment(\.openURL, OpenURLAction { url in
            guard let index = Self.index(url), parts.indices.contains(index), parts[index].isLink else { return .discarded }
            open(index)
            return .handled
        })
        .accessibilityAddTraits(.isHeader)
    }

    private var text: AttributedString {
        var result = AttributedString()
        for (index, part) in parts.enumerated() {
            var words = AttributedString(part.text)
            words.foregroundColor = part.isFilled ? .rollInk : .rollInk.opacity(0.3)
            if part.isLink { words.link = Self.url(index) }
            result += words
        }
        result.lineHeight = .exact(points: isSmall ? 25 : 32)
        return result
    }

    private static func url(_ index: Int) -> URL? { URL(string: "sentence:\(index)") }
    private static func index(_ url: URL) -> Int? { Int(url.absoluteString.dropFirst("sentence:".count)) }
}

/// Gives one text the smallest width with the same number of lines, so the lines are about equally long.
struct BalancedLines: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let text = subviews.first else { return .zero }
        let full = text.sizeThatFits(proposal)
        return CGSize(width: proposal.width ?? full.width, height: full.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let text = subviews.first else { return }
        let width = Self.width(in: bounds.width) { text.sizeThatFits(ProposedViewSize(width: $0, height: nil)).height }
        text.place(at: bounds.origin, proposal: ProposedViewSize(width: width, height: bounds.height))
    }

    /// The smallest width up to `limit` where the text is as high as at `limit`.
    static func width(in limit: CGFloat, height: (CGFloat) -> CGFloat) -> CGFloat {
        guard limit > 1 else { return limit }
        let target = height(limit)
        var low = limit / 3, high = limit
        while high - low > 1 {
            let middle = (low + high) / 2
            if height(middle) <= target { high = middle } else { low = middle }
        }
        return high.rounded(.up)
    }
}
