import RollCore
import SwiftUI

/// "Edit" and "Presets" at the top, and one of them under it. The edit list: Crop, Light, Colour, Mixer, Detail and Lens
/// under each other with air between, all open. "Reset" is at the bottom once something is changed. The original shows
/// while the photo itself is held (`ZoomPhotoView.onHold`).
///
/// The next photo has a list and a bottom of its own: a drag does not go on in it.
struct EditPanel: View {
    var model: EditPanelModel
    var source: EditPreviewController.SourceState

    private static let top = "top"

    /// The edit of the photo is there: what changes after it is a step of the user.
    @State private var isSettled = false

    private var info: EditPreviewRenderer.Info? {
        if case .ready(let info) = source { return info }
        return nil
    }

    var body: some View {
        VStack(spacing: 0) {
            if let presets = model.presets { parts(presets) }
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Color.clear.frame(height: model.presets == nil ? 18 : 10).id(Self.top)
                        note
                        Group {
                            if model.showsPresets, let presets = model.presets {
                                PresetList(
                                    model: model, presets: presets, isReady: info != nil && model.isLoaded, scroll: scroll)
                            } else {
                                editList
                            }
                        }
                        .disabled(info == nil || !model.isLoaded)
                    }
                    .padding(.horizontal, 22)
                    .id(ObjectIdentifier(model))
                }
                .scrollIndicators(.never)
                // Each part starts at its top.
                .id(model.showsPresets)
                .onChange(of: model.holdsPhoto) { _, holdsPhoto in
                    // `R` works wherever the list is.
                    if holdsPhoto { scroll.scrollTo(Self.top, anchor: .top) }
                }
                .onChange(of: info != nil) {
                    if let part = DevLaunchOptions.photoScroll { scroll.scrollTo(part, anchor: .top) }
                    DevLaunchOptions.applyToEditList()
                }
            }
            footer.id(ObjectIdentifier(model))
        }
        .environment(\.numbersRoll, isSettled && !model.isAdjusting)
        .onChange(of: model.isLoaded, initial: true) { _, isLoaded in isSettled = isLoaded }
        // A mask took the photo from the picker: it does not come back after it.
        .onChange(of: model.activePicker) { _, active in if active == nil { model.picker = nil } }
    }

    /// The two words. Crop mode keeps their room, so that the list does not jump.
    private func parts(_ presets: PresetsModel) -> some View {
        HStack(spacing: 16) {
            PartWord(title: "Edit", help: "Change the photo yourself", isOn: presets.part == .edit) { model.show(.edit) }
            PartWord(title: "Presets", help: "Ready-made looks", isOn: presets.part == .presets) {
                model.show(.presets)
            }
            Spacer(minLength: 0)
        }
        .padding(EdgeInsets(top: 8, leading: 22, bottom: 10, trailing: 22))
        .opacity(model.holdsPhoto ? 0 : 1)
        .allowsHitTesting(!model.holdsPhoto)
        .accessibilityHidden(model.holdsPhoto)
    }

    @ViewBuilder private var editList: some View {
        // Only the photo view can show masks: `source` of the importer has no areas.
        if model.hasMasks { MaskRow(model: model, source: source) }
        if model.hasMasks, model.mask.selected != nil {
            MaskTools(model: model)
        } else {
            crop
            light
            colour
            mixer
            detail
            lens
        }
    }

    // MARK: Notes

    @ViewBuilder private var note: some View {
        if model.loadFailed {
            // The saved edit could not be read: nothing can change until it is.
            VStack(alignment: .leading, spacing: 10) {
                Text(EditPanelModel.loadFailedText).foregroundStyle(Color.rollInk)
                Button("Try again") { Task { await model.load() } }.buttonStyle(.roll(small: true))
            }
            .noteStyle()
        } else {
            switch source {
            case .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Opening the photo").foregroundStyle(Color.rollMuted)
                }
                .noteStyle()
            case .unavailable(let message):
                VStack(alignment: .leading, spacing: 3) {
                    Text("The original is not available").fontWeight(.semibold).foregroundStyle(Color.rollInk)
                    Text(message).foregroundStyle(Color.rollMuted)
                }
                .noteStyle()
            case .ready:
                if let error = model.errorText { Text(error).foregroundStyle(Color.rollInk).noteStyle() }
            }
        }
    }

    // MARK: Parts

    private var crop: some View {
        EditSectionView(glyph: .crop, title: "Crop", section: .crop, model: model) {
            ThirdsButton(model: model)
        } content: {
            CropControls(model: model)
        }
    }

    private var light: some View {
        EditSectionView(glyph: .light, title: "Light", section: .light, model: model) {
            AutoButton(model: model, section: .light, info: info)
        } content: {
            HistogramView(model: model)
            slider(.exposure, "Exposure", \.light.exposure, .exposure)
            slider(.contrast, "Contrast", \.light.contrast)
            slider(.highlights, "Highlights", \.light.highlights)
            slider(.shadows, "Shadows", \.light.shadows)
            slider(.whites, "Whites", \.light.whites)
            slider(.blacks, "Blacks", \.light.blacks)
            if model.recipe.usesOlderTone { olderTone }
        }
    }

    /// An edit from before the sliders worked on the light of the photo: it keeps its look until the user asks.
    private var olderTone: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("This edit uses the older sliders. The new ones keep more detail in bright and dark places.")
                .foregroundStyle(Color.rollMuted)
                .fixedSize(horizontal: false, vertical: true)
            Button("Use the new sliders") { model.useCurrentTone() }
                .buttonStyle(.roll(small: true))
                .help("The photo changes its look. The message has Undo.")
        }
        .font(.system(size: 13.5))
    }

    private var colour: some View {
        EditSectionView(glyph: .colour, title: "Colour", section: .color, model: model) {
            PickerButton(model: model, picker: .whiteBalance)
            AutoButton(model: model, section: .color, info: info)
        } content: {
            optionalSlider(
                .temperature, "Temperature", \.color.temperature, asShot: info?.asShotTemperature ?? 6500, .kelvin)
            optionalSlider(.tint, "Tint", \.color.tint, asShot: info?.asShotTint ?? 0, .tint)
            slider(.vibrance, "Vibrance", \.color.vibrance)
            slider(.saturation, "Saturation", \.color.saturation)
        }
    }

    private var mixer: some View {
        EditSectionView(glyph: .mixer, title: "Mixer", section: .mixer, model: model) {
            PickerButton(model: model, picker: .mixer)
        } content: {
            MixerControls(model: model)
        }
    }

    private var detail: some View {
        section(.detail, .detail, "Detail") {
            slider(.detail, "Sharpness", \.detail.sharpness, .amount)
            slider(.noise, "Noise", \.detail.noiseReduction, .amount)
            if info?.supportsEnhanced == true || model.recipe.detail.enhanced { enhanced }
        }
    }

    /// Only for a RAW photo that the system can open this way, or that has it on already.
    private var enhanced: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Enhanced", isOn: Binding(
                get: { model.recipe.detail.enhanced }, set: { model.set(\.detail.enhanced, to: $0) }))
                .toggleStyle(InkToggleStyle())
                .help("Finer detail and less noise. It takes longer.")
            if let info, !info.supportsEnhanced {
                Text("This Mac cannot do this for this photo. It shows without it.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.rollMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Only for a photo whose lens can be corrected.
    @ViewBuilder private var lens: some View {
        if info?.supportsLensCorrection == true || model.isEdited(.optics) {
            section(.optics, .lens, "Lens") {
                Toggle("Correct the lens", isOn: Binding(
                    get: { model.recipe.optics.lensCorrection }, set: { model.set(\.optics.lensCorrection, to: $0) }))
                    .toggleStyle(InkToggleStyle())
            }
        }
    }

    private func section(
        _ section: EditSection, _ glyph: Glyph, _ title: String, @ViewBuilder content: () -> some View
    ) -> some View {
        EditSectionView(glyph: glyph, title: title, section: section, model: model, accessory: { EmptyView() }, content: content)
    }

    private func slider(
        _ glyph: Glyph, _ title: String, _ keyPath: WritableKeyPath<EditRecipe, Double>, _ number: EditNumber = .signed
    ) -> some View {
        let value = model.recipe[keyPath: keyPath], plain = EditRecipe()[keyPath: keyPath]
        return EditSlider(
            glyph: glyph, title: title, value: value, number: number, isSet: value != plain, origin: 0,
            set: { model.set(keyPath, to: $0) }, reset: { model.set(keyPath, to: plain) }, editing: adjust)
    }

    /// Temperature and tint: nil is the camera's own value.
    private func optionalSlider(
        _ glyph: Glyph, _ title: String, _ keyPath: WritableKeyPath<EditRecipe, Double?>, asShot: Double, _ number: EditNumber
    ) -> some View {
        let value = model.recipe[keyPath: keyPath]
        return EditSlider(
            glyph: glyph, title: title, value: value ?? asShot, number: number, rest: value == nil ? "As shot" : nil,
            isSet: value != nil, origin: asShot,
            set: { model.set(keyPath, to: Optional($0)) }, reset: { model.set(keyPath, to: nil) }, editing: adjust)
    }

    private func adjust(_ isAdjusting: Bool) {
        if isAdjusting { model.beginAdjusting() } else { model.endAdjusting() }
    }

    // MARK: Bottom

    /// Crop mode and the lines need an answer first: Cancel or Done, always in view. Else "Reset", once there is
    /// something to take away; a mask has its own (`MaskTools`).
    @ViewBuilder private var footer: some View {
        if model.holdsPhoto {
            HStack(spacing: 8) {
                wide("Cancel", .secondary) { if model.isDrawing { model.cancelDrawing() } else { model.cancelCrop() } }
                    .help("Cancel (Esc)")
                wide("Done", .primary) { model.leaveModes() }.help("Done (Return)")
            }
            .footerStyle()
        } else if model.showsPresets, let presets = model.presets {
            PresetFooter(model: model, presets: presets, info: info)
                .disabled(info == nil || !model.isLoaded)
                .footerStyle()
        } else if model.canReset, model.mask.selected == nil {
            wide("Reset", .secondary) { Task { await model.resetAll() } }
                .help("Take every edit away")
                .footerStyle()
        }
    }

    private func wide(_ title: String, _ kind: RollButtonStyle.Kind, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).frame(maxWidth: .infinity) }.buttonStyle(.roll(kind))
    }
}

/// A word at the top of the panel: ink when its part is open, else muted.
private struct PartWord: View {
    var title: String
    var help: String
    var isOn: Bool
    var action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 18, weight: .semibold))
                .tracking(-0.27)
                .foregroundStyle(isOn ? Color.rollInk : Color.rollInk.opacity(hovering ? 0.55 : 0.3))
                .frame(height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

private extension View {
    func footerStyle() -> some View {
        padding(EdgeInsets(top: 12, leading: 20, bottom: 16, trailing: 20))
    }

    func noteStyle() -> some View {
        font(.system(size: 13.5))
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 24)
    }
}

/// A flat switch: ink when on.
struct InkToggleStyle: ToggleStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack {
                configuration.label.font(.system(size: 13.5)).foregroundStyle(Color.rollInk)
                Spacer(minLength: 8)
                Capsule()
                    .fill(configuration.isOn ? Color.rollInk : .rollFill2)
                    .frame(width: 34, height: 20)
                    .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                        Circle().fill(configuration.isOn ? Color.rollOnInk : .rollBackground).padding(3)
                    }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: configuration.isOn)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}
