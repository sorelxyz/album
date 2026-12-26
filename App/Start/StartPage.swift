import SwiftUI

/// A headline and one line of text, as every page of the first run and of the recovery has them.
struct StartHead {
    var title: String
    var line: [StartWords]
}

/// Part of the line under a headline. A link does something on the page.
enum StartWords {
    case text(String)
    case link(String, help: String, open: () -> Void)
}

/// The dots of a way, and which one the person is at.
struct StartDots {
    struct Dot: Identifiable {
        var id: Int
        var name: String
        /// The dots before it are another part of the way.
        var startsPart = false
        /// Nil: the dot only shows where the person is.
        var open: (() -> Void)?
    }

    var dots: [Dot]
    var current: Int
}

/// A button in the footer.
struct StartButton {
    var title: String
    var help: String?
    var isOn = true
    /// False for an answer that nobody should give by accident: then it needs a click.
    var takesReturn = true
    var action: () -> Void
}

/// The one skeleton of the first run and of the recovery: a headline with one line of text, right above the content of the page, and
/// the footer. On the pages about the app the content fills the window, so the headline is at the top; on the others the two stand in
/// the middle. A window that is too small for a page scrolls.
struct StartPage<Content: View>: View {
    var head: StartHead
    /// Below the headline: smaller for a page that fills the window.
    var gap: CGFloat = 49
    /// Which page this is: a change of it moves the headline and exchanges the content.
    var page: AnyHashable
    var dots: StartDots?
    var leading: StartButton?
    /// Escape does what the button at the left says.
    var leadingIsBack = true
    var later: StartButton?
    var primary: StartButton?
    /// It gets the space that is free for it.
    @ViewBuilder var content: (CGSize) -> Content

    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    static var footer: CGFloat { 84 }
    static var top: CGFloat { 38 }
    static var bottom: CGFloat { 24 }
    static var side: CGFloat { 24 }

    var body: some View {
        GeometryReader { window in
            let room = max(0, window.size.height - Self.footer)
            VStack(spacing: 0) {
                ScrollView {
                    ZStack {
                        VStack(spacing: gap) {
                            StartHeadline(head: head)
                            content(CGSize(
                                width: window.size.width - 2 * Self.side,
                                height: room - Self.top - Self.bottom - StartHeadline.height - gap))
                        }
                        // With less motion the page changes where it stands, and nothing goes from one place to another.
                        .id(reducesMotion ? page : AnyHashable(0))
                        .transition(.opacity)
                    }
                    .padding(.horizontal, Self.side)
                    .padding(.top, Self.top)
                    .padding(.bottom, Self.bottom)
                    .frame(maxWidth: .infinity, minHeight: room)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(height: room)
                footer.frame(height: Self.footer)
            }
        }
        .background(Color.rollBackground)
        .animation(Motion.move.animation(reduced: reducesMotion), value: page)
    }

    private var footer: some View {
        ZStack {
            if let dots { StartDotsView(dots: dots) }
            HStack(spacing: 6) {
                if let leading {
                    button(leading)
                        .buttonStyle(.roll(.plain, large: true))
                        .keyboardShortcut(leadingIsBack ? KeyboardShortcut.cancelAction : nil)
                }
                Spacer(minLength: 0)
                if let later { button(later).buttonStyle(.roll(.plain, large: true)) }
                if let primary {
                    button(primary)
                        .buttonStyle(.roll(.primary, large: true))
                        .keyboardShortcut(primary.takesReturn ? KeyboardShortcut.defaultAction : nil)
                }
            }
        }
        .padding(.leading, 22)
        .padding(.trailing, 26)
        .padding(.bottom, 8)
    }

    private func button(_ button: StartButton) -> some View {
        Button(button.title) {
            // A key that is held down must not run through pages that nobody read.
            guard NSApp.currentEvent.map({ $0.type == .keyDown && $0.isARepeat }) != true else { return }
            button.action()
        }
        .disabled(!button.isOn)
        .help(button.help ?? button.title)
    }
}

/// The big headline of a page and the line under it.
struct StartHeadline: View {
    var head: StartHead

    /// With one line of text.
    static let height: CGFloat = 73

    var body: some View {
        VStack(spacing: 3) {
            Text(head.title)
                .font(.system(size: 38, weight: .bold))
                .tracking(-1.33)
                .foregroundStyle(Color.rollInk)
                .frame(minHeight: 46)
                .accessibilityAddTraits(.isHeader)
            if !head.line.isEmpty { StartLine(words: head.line).frame(maxWidth: 800) }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .contentTransition(.opacity)
    }
}

/// A centred text whose links are real buttons: they have a tooltip and can have the keyboard.
struct StartLine: View {
    var words: [StartWords]

    /// Words that stay together on one line: a link and the full stop after it.
    private struct Group: Identifiable {
        var id: Int
        var parts: [StartWords]
    }

    private var groups: [Group] {
        var groups: [[StartWords]] = [], isOpen = false
        for words in words {
            switch words {
            case .link:
                groups.append([words])
                isOpen = true
            case .text(let text):
                for (index, word) in text.split(separator: " ", omittingEmptySubsequences: true).enumerated() {
                    if index == 0, isOpen, !text.hasPrefix(" ") {
                        groups[groups.count - 1].append(.text(String(word)))
                    } else {
                        groups.append([.text(String(word))])
                    }
                }
                isOpen = false
            }
        }
        return groups.enumerated().map { Group(id: $0.offset, parts: $0.element) }
    }

    private var plain: String {
        words.map { words in
            switch words {
            case .text(let text), .link(let text, _, _): text
            }
        }.joined()
    }

    var body: some View {
        CentredWords(space: 4.6, lineHeight: 24) {
            ForEach(groups) { group in
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    ForEach(Array(group.parts.enumerated()), id: \.offset) { _, part in
                        switch part {
                        case .text(let text): Text(text).foregroundStyle(Color.rollMuted)
                        case .link(let text, let help, let open): StartLink(text: text, help: help, open: open)
                        }
                    }
                }
            }
        }
        .font(.system(size: 16.5))
        .lineLimit(1)
        .accessibilityRepresentation {
            VStack {
                Text(plain)
                ForEach(Array(words.enumerated()), id: \.offset) { _, words in
                    if case .link(let text, _, let open) = words { Button(text, action: open) }
                }
            }
        }
    }
}

private struct StartLink: View {
    var text: String
    var help: String
    var open: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            Text(text)
                .fontWeight(.medium)
                .foregroundStyle(Color.rollInk)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(hovering ? Color.rollInk : .rollFill2).frame(height: 2).offset(y: 2)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(Motion.touch.animation, value: hovering)
        .pointerStyle(.link)
        .help(help)
    }
}

/// Words in centred lines, as in a text.
private struct CentredWords: Layout {
    var space: CGFloat
    var lineHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) -> CGSize {
        let lines = lines(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: lines.map(\.width).max() ?? 0, height: CGFloat(lines.count) * lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Void) {
        // The width that was asked for, not the rounded one of the bounds: the lines must break at the same words.
        for (row, line) in lines(subviews, width: max(proposal.width ?? .infinity, bounds.width)).enumerated() {
            var x = bounds.midX - line.width / 2
            for index in line.words {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(
                    at: CGPoint(x: x, y: bounds.minY + (CGFloat(row) + 0.5) * lineHeight), anchor: .leading, proposal: .unspecified)
                x += size.width + space
            }
        }
    }

    private func lines(_ subviews: Subviews, width: CGFloat) -> [(words: Range<Int>, width: CGFloat)] {
        var lines: [(words: Range<Int>, width: CGFloat)] = [], start = 0, used: CGFloat = 0
        for (index, view) in subviews.enumerated() {
            let word = view.sizeThatFits(.unspecified).width
            if index > start, used + space + word > width {
                lines.append((start..<index, used))
                (start, used) = (index, word)
            } else {
                used += (index > start ? space : 0) + word
            }
        }
        if start < subviews.count { lines.append((start..<subviews.count, used)) }
        return lines
    }
}

/// A dot that does nothing looks like the others.
private struct DotStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

/// The dots: the current one is a line.
private struct StartDotsView: View {
    var dots: StartDots

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(dots.dots.enumerated()), id: \.element.id) { index, dot in
                let isCurrent = dot.id == dots.current
                Button {
                    dot.open?()
                } label: {
                    Capsule()
                        .fill(isCurrent ? Color.rollInk : .rollFill2)
                        .frame(width: isCurrent ? 24 : 7, height: 7)
                        .padding(.horizontal, 4.5)
                        .frame(height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(DotStyle())
                .disabled(dot.open == nil && !isCurrent)
                .focusable(dot.open != nil)
                .padding(.leading, dot.startsPart ? 12 : 0)
                .help(dot.name)
                .accessibilityLabel("\(dot.name), page \(index + 1) of \(dots.dots.count)")
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Pages")
    }
}
