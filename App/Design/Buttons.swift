import SwiftUI

/// Text buttons: flat capsules, 32 pt high (26 pt when `small`, 38 pt when `large`: under a very large headline).
/// - `primary`: ink fill, inverted text. One per screen.
/// - `secondary`: `fill`.
/// - `plain`: no fill until the pointer is over it.
struct RollButtonStyle: ButtonStyle {
    enum Kind {
        case primary, secondary, plain
    }

    var kind: Kind = .secondary
    var small = false
    var large = false
    /// The button is on a `fill` panel: `secondary` uses `fill2`.
    var onPanel = false

    func makeBody(configuration: Configuration) -> some View {
        RollButtonBody(configuration: configuration, kind: kind, small: small, large: large, onPanel: onPanel)
    }
}

private struct RollButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let kind: RollButtonStyle.Kind
    let small: Bool
    let large: Bool
    let onPanel: Bool

    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        configuration.label
            .font(.system(size: small ? 12.5 : large ? 14.5 : 13.5, weight: kind == .primary ? .semibold : .medium))
            .monospacedDigit()
            .lineLimit(1)
            .padding(.horizontal, small ? 11 : large ? 20 : (kind == .plain ? 11 : 15))
            .frame(height: small ? 26 : large ? 38 : 32)
            .foregroundStyle(kind == .primary ? Color.rollOnInk : .rollInk)
            .background(Capsule().fill(fill))
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.35)
            .contentShape(Capsule())
            .onHover { hovering = $0 }
    }

    private var fill: Color {
        let hot = hovering && isEnabled
        switch kind {
        case .primary: return .rollInk
        case .secondary:
            if onPanel { return hot ? .rollInk.opacity(0.18) : .rollFill2 }
            return hot ? .rollFill2 : .rollFill
        case .plain: return hot ? (onPanel ? .rollFill2 : .rollFill) : .clear
        }
    }
}

extension ButtonStyle where Self == RollButtonStyle {
    static func roll(
        _ kind: RollButtonStyle.Kind = .secondary, small: Bool = false, large: Bool = false, onPanel: Bool = false
    ) -> RollButtonStyle {
        RollButtonStyle(kind: kind, small: small, large: large, onPanel: onPanel)
    }
}

/// A bare icon in the top bar: 32 pt round target, a flat fill on hover, ink when on.
struct IconButton: View {
    var glyph: Glyph
    var help: String
    var isOn = false
    var iconSize: CGFloat = 20
    /// Of the icon only: what is behind it keeps its size.
    var iconScale: CGFloat = 1
    var action: () -> Void

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            GlyphIcon(glyph, size: iconSize)
                .scaleEffect(iconScale)
                .frame(width: 32, height: 32)
                .foregroundStyle(isOn ? Color.rollOnInk : .rollInk)
                .background(Circle().fill(isOn ? Color.rollInk : (hovering && isEnabled ? .rollFill : .clear)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.35)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// Two or more choices in one flat capsule; the chosen one is ink.
struct SegmentedPill<Value: Hashable>: View {
    var items: [(value: Value, title: String)]
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: 0) {
            ForEach(items, id: \.value) { item in
                let isOn = item.value == selection
                Button { selection = item.value } label: {
                    Text(item.title)
                        .font(.system(size: 13.5, weight: .medium))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 14)
                        .frame(height: 26)
                        .foregroundStyle(isOn ? Color.rollOnInk : .rollMuted)
                        .background(Capsule().fill(isOn ? Color.rollInk : .clear))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Capsule().fill(Color.rollFill))
    }
}

/// A key of the keyboard in a small box: "⌘", "K", "S".
struct KeyBox: View {
    var key: String
    var isOn = false
    var fill: Color = .rollFill

    init(_ key: String, isOn: Bool = false, fill: Color = .rollFill) {
        self.key = key
        self.isOn = isOn
        self.fill = fill
    }

    var body: some View {
        Text(key)
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 5)
            .frame(minWidth: 21, minHeight: 21)
            .foregroundStyle(isOn ? Color.rollOnInk : .rollMuted)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(isOn ? Color.rollInk : fill))
    }
}

/// A plain text field on a flat fill, for forms. Apply it to a `TextField` or `SecureField`.
struct RollFieldModifier: ViewModifier {
    var onPanel = false

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .font(.system(size: 13.5))
            .foregroundStyle(Color.rollInk)
            .padding(.horizontal, 12)
            .frame(minHeight: 34)
            .background(
                RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous)
                    .fill(onPanel ? Color.rollFill2 : .rollFill))
    }
}

extension View {
    func rollField(onPanel: Bool = false) -> some View {
        modifier(RollFieldModifier(onPanel: onPanel))
    }
}
