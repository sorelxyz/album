import RollCore
import SwiftUI

/// The mixer: a dot for each colour, and three sliders that change only the chosen one. A changed colour has a small dot
/// under it.
struct MixerControls: View {
    var model: EditPanelModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 0) {
                ForEach(MixerHue.allCases, id: \.self) { hue in
                    MixerDot(
                        hue: hue, isOn: model.mixerHue == hue, isChanged: !model.recipe.mixer[hue].isDefault
                    ) { model.mixerHue = hue }
                }
            }
            .padding(.horizontal, -6)
            slider(.colour, "Hue", \.hue)
            slider(.saturation, "Saturation", \.saturation)
            slider(.light, "Light", \.luminance)
        }
    }

    private func slider(_ glyph: Glyph, _ title: String, _ part: WritableKeyPath<ColourMixer.Band, Double>) -> some View {
        let keyPath = (\EditRecipe.mixer[model.mixerHue]).appending(path: part), value = model.recipe[keyPath: keyPath]
        return EditSlider(
            glyph: glyph, title: title, name: "\(model.mixerHue.title), \(title.lowercased())", value: value, number: .signed,
            isSet: value != 0, origin: 0, set: { model.set(keyPath, to: $0) }, reset: { model.set(keyPath, to: 0) },
            editing: { $0 ? model.beginAdjusting() : model.endAdjusting() })
            // Another colour has its own numbers: they do not roll to it, and an open one ends.
            .id(model.mixerHue)
    }
}

private struct MixerDot: View {
    var hue: MixerHue
    var isOn: Bool
    var isChanged: Bool
    var action: () -> Void

    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: action) {
            Circle()
                .fill(hue.colour)
                .frame(width: 18, height: 18)
                .scaleEffect(isOn ? 1.6 : hovering ? 1.2 : 1)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isOn)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hovering)
                .frame(maxWidth: .infinity)
                .frame(height: 36)
                .overlay(alignment: .bottom) {
                    if isChanged { Circle().fill(Color.rollInk).frame(width: 4, height: 4).offset(y: 3) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(hue.title)
        .accessibilityLabel(hue.title)
        .accessibilityValue(isChanged ? "Changed" : "")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

extension MixerHue {
    var title: String {
        switch self {
        case .red: "Red"
        case .orange: "Orange"
        case .yellow: "Yellow"
        case .green: "Green"
        case .aqua: "Aqua"
        case .blue: "Blue"
        case .purple: "Purple"
        case .magenta: "Magenta"
        }
    }

    /// The dot, the same in light and in dark.
    var colour: Color {
        switch self {
        case .red: Color(hex: 0xD8412C)
        case .orange: Color(hex: 0xE9882F)
        case .yellow: Color(hex: 0xE6C22E)
        case .green: Color(hex: 0x4F9B41)
        case .aqua: Color(hex: 0x2FA59C)
        case .blue: Color(hex: 0x2F70D2)
        case .purple: Color(hex: 0x7B50C6)
        case .magenta: Color(hex: 0xD2559D)
        }
    }
}

private extension Color {
    init(hex: Int) {
        self.init(
            .sRGB, red: Double(hex >> 16 & 0xFF) / 255, green: Double(hex >> 8 & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}
