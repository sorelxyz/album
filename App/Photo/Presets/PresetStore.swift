import Foundation
import RollCore
import RollEngine

/// What the list of presets needs: the library's own presets and the files of Lightroom. The tests have one in memory.
protocol PresetStore: Sendable {
    /// The ones that come with Album.
    var album: [Preset] { get }
    /// The user's own first, then the imported groups, the newest group first.
    func presets() async throws -> [Preset]
    /// One with the same id takes the place of the old one.
    func savePresets(_ presets: [Preset]) async throws
    func deletePresets(ids: [UUID]) async throws
    /// What "Save as preset" takes from an edit: everything but its crop, masks and lens.
    func values(of recipe: EditRecipe, asShotTemperature: Double?, asShotTint: Double?) -> PresetValues
    /// The files of Lightroom in what the user chose, also inside folders.
    func files(in urls: [URL]) async -> [URL]
    func read(_ file: URL) async -> LightroomPreset?
}

/// The presets of the library: read from its catalog, written by the engine.
struct LibraryPresetStore: PresetStore {
    /// The catalog of the moment: the app opens another one when the engine made it or moved it on.
    let catalog: @MainActor @Sendable () -> Catalog?
    let engine: any RollEngineAPI

    var album: [Preset] { AlbumPresets.all }

    func presets() async throws -> [Preset] { try await catalog()?.presets() ?? [] }
    func savePresets(_ presets: [Preset]) async throws { try await engine.savePresets(presets) }
    func deletePresets(ids: [UUID]) async throws { try await engine.deletePresets(ids: ids) }

    func values(of recipe: EditRecipe, asShotTemperature: Double?, asShotTint: Double?) -> PresetValues {
        PresetValues(recipe, asShotTemperature: asShotTemperature, asShotTint: asShotTint)
    }

    // Both read the disk: never on the main thread.
    @concurrent func files(in urls: [URL]) async -> [URL] { LightroomPreset.files(in: urls) }
    @concurrent func read(_ file: URL) async -> LightroomPreset? {
        (try? Data(contentsOf: file)).flatMap { LightroomPreset.read($0, fileName: file.lastPathComponent) }
    }
}
