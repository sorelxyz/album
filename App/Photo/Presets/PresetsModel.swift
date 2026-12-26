import AppKit
import Observation
import RollCore
import UniformTypeIdentifiers

/// The two parts of the edit panel.
enum EditPart: String {
    case edit, presets
}

/// The presets of the library, for every photo that is open one after the other: the photo view and the importer have the
/// same list.
@MainActor
@Observable
final class PresetsModel {
    struct Group: Identifiable, Equatable {
        enum Kind: Hashable {
            case own, imported(String), album
        }

        var id: Kind
        var name: String
        var presets: [Preset]
    }

    static let partKey = "editPanelPart"
    /// The heading of files that do not name one.
    static let importedGroup = "Imported"

    /// What the panel shows, also for the next photo.
    var part: EditPart {
        didSet { defaults?.set(part.rawValue, forKey: Self.partKey) }
    }
    /// The name of a new preset is asked for.
    var isNaming = false
    /// New presets came in this group: the list scrolls to it once.
    var newGroup: Group.Kind?
    private(set) var stored: [Preset] = []

    @ObservationIgnored private let store: any PresetStore
    @ObservationIgnored private let toasts: ToastCenter
    @ObservationIgnored private let defaults: UserDefaults?

    /// `defaults`: remembers the part of the panel; nil remembers nothing.
    init(store: any PresetStore, toasts: ToastCenter, defaults: UserDefaults? = .standard) {
        (self.store, self.toasts, self.defaults) = (store, toasts, defaults)
        part = defaults?.string(forKey: Self.partKey).flatMap(EditPart.init) ?? .edit
    }

    // MARK: The list

    /// "Yours", each imported group, "Album".
    var groups: [Group] {
        var groups: [Group] = []
        for preset in stored {
            let kind: Group.Kind = preset.group == Preset.ownGroup ? .own : .imported(preset.group)
            if let index = groups.firstIndex(where: { $0.id == kind }) {
                groups[index].presets.append(preset)
            } else {
                groups.append(Group(id: kind, name: preset.group, presets: [preset]))
            }
        }
        return groups + [Group(id: .album, name: "Album", presets: [.none] + store.album)]
    }

    func canDelete(_ preset: Preset) -> Bool { stored.contains { $0.id == preset.id } }

    func load() async {
        // Without an answer the list stays as it was.
        if let presets = try? await store.presets() { stored = presets }
    }

    /// The line for the preset that is used; nil when Album has all of it.
    func missing(in used: AppliedPreset?) -> String? {
        guard let missing = stored.first(where: { $0.id == used?.id })?.missing, !missing.isEmpty else { return nil }
        return "Lightroom also uses \(Self.words(missing)) here. Album leaves that out."
    }

    /// "a mask, point colour and camera calibration".
    private static func words(_ missing: [String]) -> String {
        guard let last = missing.last, missing.count > 1 else { return missing.first ?? "" }
        return missing.dropLast().joined(separator: ", ") + " and " + last
    }

    // MARK: Saving and deleting

    /// What "Save as preset" would save; nil when there is nothing, or only a preset of the list as it is.
    func values(toSave recipe: EditRecipe, info: EditPreviewRenderer.Info?) -> PresetValues? {
        var edit = recipe.copied
        // The lens is about this photo, as the crop and the masks are.
        edit.reset(.optics)
        var own = edit
        if let used = own.preset, used.amount == 100, (stored + store.album).contains(where: { $0.id == used.id }) {
            own.preset = nil
        }
        guard !own.isIdentity else { return nil }
        // With the preset: it is a part of what the photo shows.
        let values = store.values(of: edit, asShotTemperature: info?.asShotTemperature, asShotTint: info?.asShotTint)
        return values.isDefault ? nil : values
    }

    func save(name: String, values: PresetValues) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        isNaming = false
        let preset = Preset(name: name, values: values)
        guard await put([preset], or: "The preset could not be saved") else { return }
        newGroup = .own
        toasts.show("\u{201C}\(name)\u{201D} is in Yours") { [weak self] in self?.takeAway([preset]) }
    }

    /// A photo that uses it keeps its look: the edit has a copy.
    func delete(_ preset: Preset) async {
        guard await remove([preset.id]) else { return }
        toasts.show("\u{201C}\(preset.name)\u{201D} is deleted") { [weak self] in
            Task { await self?.put([preset], or: "The preset could not be saved") }
        }
    }

    /// Undo of new presets. `replaced`: what was in the place of some of them.
    private func takeAway(_ presets: [Preset], replaced: [Preset] = []) {
        let added = presets.map(\.id).filter { id in !replaced.contains { $0.id == id } }
        Task {
            // Before anything goes away: when this does not work, the list stays as it is.
            if !replaced.isEmpty {
                guard await put(replaced, or: "The presets could not be saved") else { return }
            }
            if !added.isEmpty { await remove(added) }
        }
    }

    @discardableResult
    private func put(_ presets: [Preset], or failure: String) async -> Bool {
        do { try await store.savePresets(presets) } catch {
            toasts.show(failure)
            return false
        }
        await load()
        return true
    }

    @discardableResult
    private func remove(_ ids: [UUID]) async -> Bool {
        do { try await store.deletePresets(ids: ids) } catch {
            toasts.show("The presets could not be deleted")
            return false
        }
        await load()
        return true
    }

    // MARK: Importing

    /// "Import": files or folders.
    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = ["xmp", "lrtemplate"].compactMap { UTType(filenameExtension: $0) }
        panel.prompt = "Import"
        panel.message = "Choose Lightroom presets, or a folder that has them."
        let done: @MainActor (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK else { return }
            let urls = panel.urls
            Task { await self?.importFiles(urls) }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window) { response in MainActor.assumeIsolated { done(response) } }
        } else {
            done(panel.runModal())
        }
    }

    func importFiles(_ urls: [URL]) async {
        await load()
        var new: [Preset] = [], replaced: [Preset] = [], profiles = 0, empty = 0, unknown = 0
        var leftOut: [String] = []
        for file in await store.files(in: urls) {
            switch await store.read(file) {
            case .preset(let name, let group, let values, let missing):
                guard !values.isDefault else {
                    empty += 1
                    leftOut = missing
                    continue
                }
                var preset = Preset(name: name, group: group ?? Self.importedGroup, values: values, missing: missing)
                // The same preset once more takes the place of the first one.
                func isSame(_ other: Preset) -> Bool { other.name == preset.name && other.group == preset.group }
                if let old = stored.first(where: isSame) {
                    preset.id = old.id
                    if !replaced.contains(where: { $0.id == old.id }) { replaced.append(old) }
                }
                new.removeAll(where: isSame)
                new.append(preset)
            case .profile: profiles += 1
            case nil: unknown += 1
            }
        }
        let others = profiles + empty + unknown
        guard let first = new.first else {
            return toasts.show(Self.nothingCameIn(profiles: profiles, empty: empty, unknown: unknown, leftOut: leftOut))
        }
        guard await put(new, or: "The presets could not be saved") else { return }
        newGroup = first.group == Preset.ownGroup ? .own : .imported(first.group)
        toasts.show(Self.cameIn(new.count, others: others)) { [weak self] in self?.takeAway(new, replaced: replaced) }
    }

    private static func cameIn(_ count: Int, others: Int) -> String {
        let text = count == 1 ? "1 preset is in" : "\(count) presets are in"
        return others == 0 ? text : text + ". Album cannot use \(others) other\(others == 1 ? "" : "s")."
    }

    private static func nothingCameIn(profiles: Int, empty: Int, unknown: Int, leftOut: [String]) -> String {
        switch (profiles, empty, unknown) {
        case (0, 0, 0): "No Lightroom presets here"
        case (1, 0, 0): "This is an Adobe profile, not a preset. Only Adobe apps can read it."
        case (0, 1, 0): "This preset has only \(words(leftOut)). Album cannot use it."
        case (0, 0, 1): "This file is not a Lightroom preset."
        case let (profiles, 0, 0): "These \(profiles) files are Adobe profiles, not presets. Only Adobe apps can read them."
        default: "Album cannot use these \(profiles + empty + unknown) files."
        }
    }
}

extension Preset {
    /// The first one of Album's own: the photo without a preset.
    static let none = Preset(id: UUID(uuid: UUID_NULL), name: "None", group: "Album", values: PresetValues(), createdAt: .distantPast)
}

// MARK: - The open photo

extension EditPanelModel {
    /// The panel shows the presets. Crop mode has its own tools, in the edit list.
    var showsPresets: Bool { presets?.part == .presets && !holdsPhoto }

    /// "Edit" and "Presets" at the top of the panel.
    func show(_ part: EditPart) {
        leaveModes()
        previewPreset = nil
        if part == .presets {
            mask.selected = nil
            mask.tool = nil
        }
        presets?.part = part
    }

    func uses(_ preset: Preset) -> Bool { recipe.preset?.id == (preset == .none ? nil : preset.id) }

    /// A click on a preset: it takes the place of the one before, so nothing adds up. The used one goes away.
    func press(_ preset: Preset) {
        // The photo shows the edit now, not what is under the pointer.
        previewPreset = nil
        change { $0.preset = preset == .none || uses(preset) ? nil : AppliedPreset(preset) }
    }

    /// The pointer came on a preset, or left it: only the photo shows that.
    func point(at preset: Preset, isOver: Bool) {
        if isOver {
            // The used one shows with its own amount.
            previewPreset = uses(preset) ? nil : AppliedPreset(preset, amount: preset == .none ? 0 : 100)
        } else if previewPreset?.id == preset.id {
            previewPreset = nil
        }
    }

    func setPresetAmount(_ amount: Double) { change { $0.preset?.amount = amount } }
}
