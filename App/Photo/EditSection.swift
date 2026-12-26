import RollCore
import SwiftUI

/// One part of the edit list: a large name, then its rows, always open. The name stays in view while the rows scroll
/// (`EditSectionFrame`). Over it, "Reset" and the eye come in place of the number of changes; the eye shows the photo
/// without this part.
struct EditSectionView<Accessory: View, Content: View>: View {
    var glyph: Glyph
    var title: String
    var section: EditSection
    var model: EditPanelModel
    /// Stays at the right end of the name.
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content

    @State private var hovering = false

    private var isHidden: Bool { model.isHidden(section) }
    private var name: String { title.lowercased() }

    var body: some View {
        EditSectionFrame {
            header
        } content: {
            VStack(alignment: .leading, spacing: 22) { content }.opacity(isHidden ? 0.35 : 1)
        }
        .id(section)
    }

    private var header: some View {
        HStack(spacing: 11) {
            EditHeadline(glyph: glyph, title: title)
            Spacer(minLength: 0)
            status
            accessory
        }
        .foregroundStyle(Color.rollInk)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }

    /// In the accessibility tree all the time, so VoiceOver does not need the pointer.
    private var status: some View {
        let isEdited = model.isEdited(section)
        let changes = model.recipe.changeCount(section, sourceSize: model.sourceSize)
        return ZStack(alignment: .trailing) {
            if changes > 0, !hovering, !isHidden {
                Text("\(changes) changed")
                    .foregroundStyle(Color.rollMuted)
                    .monospacedDigit()
                    .fixedSize()
                    .allowsHitTesting(false)
            }
            HStack(spacing: 10) {
                if isEdited {
                    HeaderButton(help: "Reset \(name)") { model.reset(section) } label: { Text("Reset").fixedSize() }
                        .opacity(hovering ? 1 : 0)
                }
                if isEdited || isHidden {
                    HeaderButton(help: isHidden ? "Show \(name)" : "Hide \(name)") {
                        model.toggleVisibility(section)
                    } label: {
                        EyeIcon(isOff: isHidden)
                    }
                    .opacity(hovering || isHidden ? 1 : 0)
                }
            }
        }
        .font(.system(size: 12.5))
    }
}

/// Muted, ink under the pointer and when it is on.
struct HeaderButton<Label: View>: View {
    var help: String
    /// What VoiceOver says; nil: the same as `help`.
    var name: String?
    var isOn = false
    var action: () -> Void
    @ViewBuilder var label: Label
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            label
                .frame(minHeight: 24)
                .foregroundStyle(isOn || hovering ? Color.rollInk : .rollMuted)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(name ?? help)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

/// "Auto" beside Light and Colour: ink with a dot while the part has just its values.
struct AutoButton: View {
    var model: EditPanelModel
    var section: EditSection
    var info: EditPreviewRenderer.Info?

    @State private var isLooking = false

    var body: some View {
        let isOn = model.isAuto(section)
        HeaderButton(
            help: isOn ? "Take Auto away" : "Let Album choose", name: section == .light ? "Auto light" : "Auto colour",
            isOn: isOn
        ) {
            guard !isLooking else { return }
            isLooking = true
            Task {
                await model.pressAuto(
                    section, asShotTemperature: info?.asShotTemperature ?? 6500, asShotTint: info?.asShotTint ?? 0)
                isLooking = false
            }
        } label: {
            HStack(spacing: 6) {
                Text("Auto").font(.system(size: 13.5, weight: .semibold)).fixedSize()
                if isOn { Circle().frame(width: 6, height: 6) }
            }
        }
    }
}

/// The small dropper beside Colour and the mixer: the next click on the photo picks.
struct PickerButton: View {
    var model: EditPanelModel
    var picker: EditPicker

    var body: some View {
        if model.has(picker) {
            HeaderButton(help: picker.help, isOn: model.activePicker == picker) {
                model.toggle(picker)
            } label: {
                GlyphIcon(.dropper, size: 18)
            }
        }
    }
}

/// The eye, with a line through it when the part is hidden.
private struct EyeIcon: View {
    var isOff: Bool

    var body: some View {
        GlyphIcon(.eye, size: 18)
            .overlay {
                if isOff { Capsule().frame(width: 1.4, height: 18).rotationEffect(.degrees(45)) }
            }
    }
}

extension EditRecipe {
    /// How many values of a part are not the photo's own. With `sourceSize` the edges that "Straighten" takes away by
    /// itself are no crop.
    func changeCount(_ section: EditSection, sourceSize: CGSize? = nil) -> Int {
        let plain = EditRecipe()
        let changes: [Bool]
        switch section {
        case .crop:
            changes = [
                isCropped(sourceSize: sourceSize) || crop.aspect != plain.crop.aspect || crop.orientation != plain.crop.orientation
                    || crop.quarterTurns != 0 || crop.flipped,
                crop.angle != 0, crop.vertical != 0, crop.horizontal != 0,
            ]
        case .light:
            changes = [
                light.exposure != plain.light.exposure, light.contrast != plain.light.contrast,
                light.highlights != plain.light.highlights, light.shadows != plain.light.shadows,
                light.whites != plain.light.whites, light.blacks != plain.light.blacks,
            ]
        case .color:
            changes = [
                color.temperature != nil, color.tint != nil, color.vibrance != plain.color.vibrance,
                color.saturation != plain.color.saturation,
            ]
        case .detail:
            changes = [
                detail.sharpness != plain.detail.sharpness, detail.noiseReduction != plain.detail.noiseReduction,
                detail.enhanced != plain.detail.enhanced,
            ]
        case .optics:
            changes = [optics.lensCorrection != plain.optics.lensCorrection]
        case .mixer: changes = mixer.bands.map { !$0.isDefault }
        case .preset: changes = [preset != nil]
        case .masks: changes = masks.map { _ in true }
        }
        return changes.filter { $0 }.count
    }

    private func isCropped(sourceSize: CGSize?) -> Bool {
        guard crop.angle != 0, let sourceSize else { return crop.rect != .full }
        let base = crop.straightenBase(sourceSize: sourceSize), full = CropRect.full
        return [base.x - full.x, base.y - full.y, base.width - full.width, base.height - full.height].contains { abs($0) > 0.002 }
    }
}
