import SwiftUI

/// One row of the edit list: icon, name and number, then a thin line with a round knob. The ink part of the line starts at
/// `origin` (0 for signed values, the camera's value for temperature and tint). A double-click resets it, and a click on the
/// number types one (`EditSliderNumber`).
struct EditSlider: View {
    static let knob: CGFloat = 15

    var glyph: Glyph
    var title: String
    /// What VoiceOver says; nil: the title.
    var name: String?
    var value: Double
    var number: EditNumber
    /// In place of the number while the value is the photo's own: "As shot".
    var rest: String?
    /// The value is not the photo's own: its icon and number are ink.
    var isSet: Bool
    var origin: Double
    var set: (Double) -> Void
    var reset: () -> Void
    var editing: (Bool) -> Void

    @State private var dragging = false
    /// The text of the open number; nil: it is closed.
    @State private var typed: String?
    @Environment(\.isEnabled) private var isEnabled

    private var spoken: String { name ?? title }

    var body: some View {
        VStack(spacing: 5) {
            HStack(spacing: 10) {
                GlyphIcon(glyph, size: 18)
                    .frame(width: 20)
                    .foregroundStyle(isSet ? Color.rollInk : .rollMuted)
                Text(title).foregroundStyle(Color.rollInk).accessibilityHidden(true)
                Spacer(minLength: 8)
                EditSliderNumber(
                    name: "\(spoken), number", number: number, value: value, rest: rest, isSet: isSet, isDragged: dragging,
                    typed: $typed, set: set, reset: reset, editing: editing)
            }
            .font(.system(size: 13.5))
            .lineLimit(1)
            track
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(spoken)
                .accessibilityValue(rest ?? number.text(value))
                .accessibilityAdjustableAction { direction in
                    let delta = (number.range.upperBound - number.range.lowerBound) / 100
                    switch direction {
                    case .increment: set(number.snapped(value + delta))
                    case .decrement: set(number.snapped(value - delta))
                    @unknown default: break
                    }
                }
                .accessibilityAction(named: "Reset") { reset() }
        }
        .opacity(isEnabled ? 1 : 0.35)
        .contentShape(Rectangle())
        // The first click of a double-click on the number opened it: the second one is for the field.
        .simultaneousGesture(TapGesture(count: 2).onEnded { if typed == nil { reset() } })
    }

    private var track: some View {
        GeometryReader { geometry in
            let usable = max(1, geometry.size.width - Self.knob)
            let x = usable * number.scale.position(of: value)
            let start = usable * number.scale.position(of: origin)
            ZStack(alignment: .leading) {
                Capsule().fill(Color.rollFill2).frame(height: 3)
                Rectangle()
                    .fill(Color.rollInk)
                    .frame(width: abs(x - start), height: 3)
                    .offset(x: min(x, start) + Self.knob / 2)
                Circle()
                    .fill(Color.rollInk)
                    .frame(width: Self.knob, height: Self.knob)
                    .offset(x: x)
            }
            .frame(height: Self.knob)
            .contentShape(Rectangle().inset(by: -4))
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        if !dragging {
                            dragging = true
                            editing(true)
                        }
                        set(number.snapped(number.scale.value(at: (drag.location.x - Self.knob / 2) / usable)))
                    }
                    .onEnded { _ in end() })
            // A key can take the row away while the button is down: then the drag never ends.
            .onDisappear { if dragging { end() } }
        }
        .frame(height: Self.knob)
    }

    private func end() {
        dragging = false
        editing(false)
    }
}
