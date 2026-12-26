import RollCore
import SwiftUI

/// The tools of the selected mask: Light, Colour and Detail, then what the mask is. The bin at its square in the row deletes it.
struct MaskTools: View {
    var model: EditPanelModel

    var body: some View {
        if let mask = model.selectedMask {
            VStack(alignment: .leading, spacing: 0) {
                section(.light, "Light") {
                    slider(.exposure, "Exposure", \.light.exposure, .exposure)
                    slider(.contrast, "Contrast", \.light.contrast)
                    slider(.highlights, "Highlights", \.light.highlights)
                    slider(.shadows, "Shadows", \.light.shadows)
                    slider(.whites, "Whites", \.light.whites)
                    slider(.blacks, "Blacks", \.light.blacks)
                }
                section(.colour, "Colour") {
                    slider(.temperature, "Temperature", \.color.temperature)
                    slider(.tint, "Tint", \.color.tint)
                    slider(.vibrance, "Vibrance", \.color.vibrance)
                    slider(.saturation, "Saturation", \.color.saturation)
                }
                section(.detail, "Detail") {
                    slider(.detail, "Sharpness", \.detail.sharpness, .amount)
                    slider(.noise, "Noise", \.detail.noiseReduction, .amount)
                }
                Toggle("Everything else", isOn: Binding(
                    get: { mask.isInverted }, set: { isOn in model.changeMask { $0.isInverted = isOn } }))
                    .toggleStyle(InkToggleStyle())
                    .help("The mask is what is outside of it")
                Button("Reset", action: model.resetMask)
                    .disabled(mask.isDefault)
                    .help("Set the tools of this mask to zero")
                    .buttonStyle(.roll())
                    .padding(.top, 24)
                    .padding(.bottom, EditSectionPlace.after)
            }
            // Another mask has its own numbers: they do not roll to it, and an open one ends.
            .id(mask.id)
        }
    }

    private func section(_ glyph: Glyph, _ title: String, @ViewBuilder content: () -> some View) -> some View {
        EditSectionFrame { EditHeadline(glyph: glyph, title: title) } content: { content() }
    }

    private func slider(
        _ glyph: Glyph, _ title: String, _ keyPath: WritableKeyPath<EditMask, Double>, _ number: EditNumber = .signed
    ) -> some View {
        let id = model.mask.selected, value = model.selectedMask?[keyPath: keyPath] ?? 0
        func set(_ value: Double) {
            // An entry can end after another mask was chosen.
            guard model.mask.selected == id else { return }
            model.changeMask { $0[keyPath: keyPath] = value }
        }
        return EditSlider(
            glyph: glyph, title: title, value: value, number: number, isSet: value != 0, origin: 0, set: set, reset: { set(0) },
            editing: { if $0 { model.beginAdjusting() } else { model.endAdjusting() } })
    }
}
