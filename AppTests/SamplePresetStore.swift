import Foundation
import RollCore
@testable import Roll

/// Presets in memory, with a few of its own.
actor SamplePresetStore: PresetStore {
    private var stored: [Preset] = []
    /// What the files of the next import have; nil: one preset for each file, with its name.
    private var files: [LightroomPreset?]?

    /// Nothing can be saved.
    private var isFull = false

    struct Full: Error {}

    func setFiles(_ files: [LightroomPreset?]) { self.files = files }
    func setFull(_ isFull: Bool) { self.isFull = isFull }

    nonisolated let album: [Preset] = [
        preset("Soft") {
            $0.light.contrast = -25
            $0.light.shadows = 20
            $0.saturation = -10
        },
        preset("Warm") {
            $0.warmth = 30
            $0.vibrance = 10
        },
        preset("Rich") {
            $0.light.contrast = 30
            $0.vibrance = 35
        },
        preset("Black and white") {
            $0.look.blackAndWhite = .init()
            $0.saturation = -100
        },
    ]

    private static func preset(_ name: String, _ change: (inout PresetValues) -> Void) -> Preset {
        var values = PresetValues()
        change(&values)
        return Preset(name: name, group: "Album", values: values)
    }

    func presets() -> [Preset] {
        let own = stored.filter { $0.group == Preset.ownGroup }.sorted { $0.name < $1.name }
        let groups = Dictionary(grouping: stored.filter { $0.group != Preset.ownGroup }, by: \.group).values
            .map { $0.sorted { $0.name < $1.name } }
            .sorted { $0.map(\.createdAt).max()! > $1.map(\.createdAt).max()! }
        return own + groups.flatMap(\.self)
    }

    func savePresets(_ presets: [Preset]) throws {
        if isFull { throw Full() }
        for preset in presets {
            if let index = stored.firstIndex(where: { $0.id == preset.id }) { stored[index] = preset } else { stored.append(preset) }
        }
    }

    func deletePresets(ids: [UUID]) { stored.removeAll { ids.contains($0.id) } }

    nonisolated func values(of recipe: EditRecipe, asShotTemperature: Double?, asShotTint: Double?) -> PresetValues {
        // Only roughly: the user's own values take the place of the preset's.
        var values = recipe.preset?.values ?? PresetValues()
        if !recipe.isDefault(.light) { values.light = recipe.light }
        if !recipe.isDefault(.color) { (values.vibrance, values.saturation) = (recipe.color.vibrance, recipe.color.saturation) }
        if !recipe.isDefault(.detail) { values.sharpness = recipe.detail.sharpness }
        if !recipe.isDefault(.mixer) { values.mixer = recipe.mixer }
        return values
    }

    func files(in urls: [URL]) -> [URL] {
        guard let files else { return urls }
        return files.indices.map { URL(filePath: "/tmp/\($0).xmp") }
    }

    func read(_ file: URL) -> LightroomPreset? {
        let name = file.deletingPathExtension().lastPathComponent
        if let files { return Int(name).flatMap { files[$0] } }
        var values = PresetValues()
        values.warmth = 20
        return .preset(name: name, group: nil, values: values, missing: [])
    }
}
