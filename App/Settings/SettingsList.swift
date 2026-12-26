import AppKit
import SwiftUI

/// The first page of the settings: the headline, the sentence about the backup, and a row for each part.
struct SettingsList: View {
    var facts: SettingsHealth.Facts
    /// The part whose name is on its way to the headline: it is not in its row meanwhile.
    var opened: SettingsPart?
    var isBusy: Bool
    var names: RowNames
    var focus: FocusState<SettingsView.Place?>.Binding
    var voice: AccessibilityFocusState<SettingsView.Place?>.Binding
    var open: (SettingsPart) -> Void
    var act: (SettingsHealth.Action) -> Void

    @State private var hovered: SettingsPart?

    var body: some View {
        let health = SettingsHealth.make(facts)
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Settings")
                    .font(.system(size: 46, weight: .bold))
                    .tracking(-1.9)
                    .foregroundStyle(Color.rollInk)
                    .accessibilityAddTraits(.isHeader)
                Text(health.sentence)
                    .font(.system(size: 15))
                    .lineSpacing(3)
                    .monospacedDigit()
                    .foregroundStyle(health.button == nil ? Color.rollMuted : .rollInk)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 480, alignment: .leading)
                    .padding(.top, 12)
                if let button = health.button {
                    HStack(spacing: 10) {
                        Button(button.title) { act(button.action) }
                            .buttonStyle(.roll(.primary, large: true))
                            .disabled(isBusy)
                            .help(button.action.help)
                        if isBusy { ProgressView().controlSize(.small) }
                    }
                    .padding(.top, 18)
                }
                rows.padding(.top, 26)
                Text(SettingsView.version)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.rollMuted)
                    .textSelection(.enabled)
                    .padding(.top, 24)
            }
            .animation(Motion.appear.animation, value: health)
            .modifier(SettingsColumn())
            .padding(.vertical, 40)
        }
        .coordinateSpace(.named(Self.space))
    }

    private var rows: some View {
        VStack(spacing: 0) {
            ForEach(Array(SettingsPart.allCases.enumerated()), id: \.element) { index, part in
                if index > 0 {
                    let isBeside = [part, SettingsPart.allCases[index - 1]].contains(hovered)
                    SettingsHairline().opacity(isBeside ? 0 : 1)
                }
                row(part)
            }
        }
        .animation(Motion.touch.animation, value: hovered)
    }

    private func row(_ part: SettingsPart) -> some View {
        let state = SettingsHealth.state(of: part, facts)
        return Button { open(part) } label: {
            HStack(spacing: 14) {
                GlyphIcon(part.glyph, size: 24)
                Text(part.title)
                    .font(.system(size: RowName.small, weight: .semibold))
                    .tracking(RowName.smallTracking)
                    .lineLimit(1)
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(Self.space)) }) { names.frames[part] = $0 }
                    .opacity(opened == part ? 0 : 1)
                Spacer(minLength: 8)
                if let state {
                    HStack(spacing: 7) {
                        if state.warns { GlyphIcon(.warn, size: 18) }
                        Text(state.text).font(.system(size: 14)).monospacedDigit().lineLimit(1)
                    }
                    .foregroundStyle(state.warns ? Color.rollInk : .rollMuted)
                    .transition(.opacity)
                }
                ForwardIcon(size: 17).foregroundStyle(Color.rollMuted)
            }
            .foregroundStyle(Color.rollInk)
            .frame(height: 60)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color.rollFill)
                    .padding(.horizontal, -16)
                    .opacity(hovered == part ? 1 : 0))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isOver in
            if isOver { hovered = part } else if hovered == part { hovered = nil }
        }
        .focused(focus, equals: .row(part))
        .accessibilityFocused(voice, equals: .row(part))
        .help("Open \(part.title)")
        .accessibilityLabel(part.title)
        .accessibilityValue(state?.text ?? "")
    }

    /// It moves with the list, so a name is where its row is when the list is back.
    private nonisolated static let space = "settings list"
}

/// A row as a page of its own: the name of the row grows into its headline.
struct SettingsPage<Content: View>: View {
    var part: SettingsPart
    var isOpen: Bool
    /// The person wants less motion: only the opacity changes.
    var isStill: Bool
    /// Where the name is in its row; nil when no row was on the screen.
    var row: CGRect?
    var focus: FocusState<SettingsView.Place?>.Binding
    var voice: AccessibilityFocusState<SettingsView.Place?>.Binding
    /// Escape goes back.
    var escapes: Bool
    var back: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headline
                .modifier(SettingsColumn())
                .padding(.top, 40)
                .padding(.bottom, 10)
            ScrollView {
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .modifier(SettingsColumn())
                    .padding(.top, 12)
                    .padding(.bottom, 48)
            }
            .takesTurn(isOpen)
            .offset(x: isOpen || isStill ? 0 : 40)
        }
        .disabled(!isOpen)
    }

    private var headline: some View {
        Text(part.title)
            .font(.system(size: RowName.large, weight: .bold))
            .tracking(RowName.largeTracking)
            .lineLimit(1)
            .hidden()
            .overlay(alignment: .topLeading) {
                GeometryReader { slot in
                    let frame = slot.frame(in: .named(RowNames.space))
                    RowName(
                        text: part.title, progress: isOpen || isStill ? 1 : 0,
                        away: row.map { CGSize(width: $0.minX - frame.minX, height: $0.minY - frame.minY) } ?? .zero)
                }
            }
            .opacity(isStill && !isOpen ? 0 : 1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(part.title)
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused(voice, equals: .headline)
            .focusable()
            .focusEffectDisabled()
            .focused(focus, equals: .headline)
            .overlay(alignment: .leading) {
                IconButton(glyph: .back, help: "Back to Settings", action: back)
                    .keyboardShortcut(escapes ? .cancelAction : nil)
                    .offset(x: -46)
                    .opacity(isOpen ? 1 : 0)
            }
    }
}

/// The name of a part between its row and the headline.
private struct RowName: View, Animatable {
    static let small: CGFloat = 15, smallTracking: CGFloat = -0.15
    static let large: CGFloat = 32, largeTracking: CGFloat = -1.1

    var text: String
    /// 0 in the row, 1 in the headline.
    var progress: Double
    /// From the headline to the row.
    var away: CGSize

    nonisolated var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        func between(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * progress }
        let weight = between(NSFont.Weight.semibold.rawValue, NSFont.Weight.bold.rawValue)
        return Text(text)
            .font(Font(NSFont.systemFont(ofSize: between(Self.small, Self.large), weight: NSFont.Weight(weight))))
            .tracking(between(Self.smallTracking, Self.largeTracking))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(Color.rollInk)
            .offset(x: away.width * (1 - progress), y: away.height * (1 - progress))
    }
}

extension View {
    /// The list and its page do not show through each other: one goes, then the other comes. Without an animation it is at once.
    func takesTurn(_ isThere: Bool) -> some View {
        transaction({ change in
            if change.animation != nil {
                change.animation = isThere ? Motion.appear.animation.delay(Motion.vanish.duration) : Motion.vanish.animation
            }
        }) { $0.opacity(isThere ? 1 : 0) }
    }
}

/// The middle of the window, with room for the back arrow beside it.
struct SettingsColumn: ViewModifier {
    func body(content: Content) -> some View {
        content
            .frame(maxWidth: 620, alignment: .leading)
            .padding(.horizontal, 58)
            .frame(maxWidth: .infinity)
    }
}
