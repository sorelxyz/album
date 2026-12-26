import AppKit
import RollCore
import SwiftUI

/// The presets, two in a row, each with a picture of the open photo. The photo shows the one under the pointer; a click
/// uses it, and a click on the used one takes it away.
struct PresetList: View {
    var model: EditPanelModel
    var presets: PresetsModel
    /// The photo is open, so that a picture of it can be made.
    var isReady: Bool
    /// Scrolls to a group.
    var scroll: ScrollViewProxy

    @State private var pictures = PresetPictures()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let columns = Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: 2)

    /// All pictures have the shape of the photo.
    private var shape: CGFloat {
        guard let frame = model.frame, frame.height > 0 else { return 1.5 }
        return CGFloat(frame.width) / CGFloat(frame.height)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 30) {
            ForEach(presets.groups) { group in
                VStack(alignment: .leading, spacing: 12) {
                    Text(group.name)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.rollInk)
                        .accessibilityAddTraits(.isHeader)
                    LazyVGrid(columns: Self.columns, spacing: 14) {
                        ForEach(group.presets) { preset in
                            PresetTile(
                                preset: preset, picture: pictures[preset], shape: shape, isOn: model.uses(preset),
                                point: { model.point(at: preset, isOver: $0) }, press: { model.press(preset) },
                                delete: presets.canDelete(preset) ? { Task { await presets.delete(preset) } } : nil)
                                .onAppear { pictures.show(preset) }
                                .onChange(of: preset) { pictures.show(preset) }
                                .onDisappear {
                                    pictures.hide(preset)
                                    // It went away under the pointer.
                                    model.point(at: preset, isOver: false)
                                }
                        }
                    }
                }
                .id(group.id)
            }
        }
        .padding(.bottom, 26)
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            let files = urls.filter(\.isFileURL)
            guard !files.isEmpty else { return false }
            Task { await presets.importFiles(files) }
            return true
        }
        .task { await presets.load() }
        .onChange(of: isReady, initial: true) {
            guard isReady else { return }
            pictures.start(edit: model.recipe) { [weak model] recipe in
                await model?.picture?(recipe, PresetPictures.maxPixel)
            }
        }
        .onChange(of: model.recipe) { pictures.edit = model.recipe }
        .onChange(of: presets.newGroup, initial: true) { _, group in
            guard let group else { return }
            presets.newGroup = nil
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { scroll.scrollTo(group, anchor: .top) }
        }
        .onDisappear {
            pictures.stop()
            model.previewPreset = nil
        }
    }
}

private struct PresetTile: View {
    var preset: Preset
    var picture: CGImage?
    var shape: CGFloat
    var isOn: Bool
    var point: (Bool) -> Void
    var press: () -> Void
    /// Nil for the ones that come with Album.
    var delete: (() -> Void)?

    @State private var hovering = DevLaunchOptions.hoversEdit

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: press) {
                Color.rollFill
                    .aspectRatio(shape, contentMode: .fit)
                    .overlay {
                        if let picture { Image(decorative: picture, scale: 1).resizable().scaledToFill() }
                    }
                    .clipped()
                    .opacity(isOn || hovering ? 1 : 0.9)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isOn && preset != .none ? "Take \(preset.name) away" : preset.name)
            .accessibilityLabel(preset.name)
            .accessibilityAddTraits(isOn ? .isSelected : [])
            // The trash icon is only there under the pointer.
            .accessibilityActions { if let delete { Button("Delete preset", action: delete) } }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if isOn { Circle().fill(Color.rollInk).frame(width: 6, height: 6).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 2 } }
                Text(preset.name)
                    .font(.system(size: 13, weight: isOn ? .semibold : .medium))
                    .foregroundStyle(isOn || hovering ? Color.rollInk : .rollMuted)
                    .lineLimit(2)
                    .accessibilityHidden(true)
                Spacer(minLength: 0)
            }
            // Room for the trash icon, so that a long name does not jump under the pointer.
            .padding(.trailing, delete == nil ? 0 : 20)
            .overlay(alignment: .topTrailing) {
                if let delete { TrashButton(name: preset.name, action: delete).opacity(hovering ? 1 : 0) }
            }
        }
        .contentShape(Rectangle())
        .onHover {
            hovering = $0
            point($0)
        }
    }
}

/// Muted, ink under the pointer.
private struct TrashButton: View {
    var name: String
    var action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            GlyphIcon(.trash, size: 16)
                .foregroundStyle(hovering ? Color.rollInk : .rollMuted)
                .frame(width: 16, height: 16)
                .contentShape(Rectangle().inset(by: -4))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Delete this preset")
        .accessibilityLabel("Delete \(name)")
    }
}

/// Under the list: what Album leaves out of the used preset, how much of it the photo gets, and the two ways to a new
/// preset.
struct PresetFooter: View {
    var model: EditPanelModel
    var presets: PresetsModel
    var info: EditPreviewRenderer.Info?

    @State private var name = ""
    @FocusState private var isTyping: Bool

    private var values: PresetValues? { presets.values(toSave: model.recipe, info: info) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let missing = presets.missing(in: model.recipe.preset) {
                Text(missing)
                    .font(.system(size: 13))
                    .foregroundStyle(Color.rollMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }
            if let used = model.recipe.preset {
                EditSlider(
                    glyph: .fade, title: "Amount", value: used.amount, number: .amount, isSet: used.amount != 100, origin: 0,
                    set: { model.setPresetAmount($0) }, reset: { model.setPresetAmount(100) },
                    editing: { $0 ? model.beginAdjusting() : model.endAdjusting() })
                    .padding(.horizontal, 2)
            }
            if presets.isNaming { naming } else { buttons }
        }
        .onChange(of: model.recipe) { if values == nil { presets.isNaming = false } }
        .onDisappear { presets.isNaming = false }
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            Button {
                name = ""
                presets.isNaming = true
            } label: {
                Text("Save as preset").frame(maxWidth: .infinity)
            }
            .disabled(values == nil)
            .help(values == nil ? "Change the photo first" : "Save this edit as a preset")
            Button("Import") { presets.chooseFiles() }.help("Import Lightroom presets")
        }
        .buttonStyle(.roll())
    }

    private var naming: some View {
        HStack(spacing: 8) {
            TextField("Name", text: $name)
                .rollField()
                .focused($isTyping)
                .onSubmit(save)
                .onExitCommand { presets.isNaming = false }
                .task { isTyping = true }
                .help("The name of the new preset")
                .accessibilityLabel("Name of the preset")
            Button("Save", action: save)
                .buttonStyle(.roll(.primary))
                .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help("Save this edit as a preset")
        }
    }

    private func save() {
        guard let values else { return }
        Task { await presets.save(name: name, values: values) }
    }
}
