import CoreGraphics
import Foundation
import Observation
import RollCore

/// The open photo with each preset of the list: only for what is on the screen, one after the other, and again when the
/// edit under them, or the preset itself, changed.
@MainActor
@Observable
final class PresetPictures {
    /// The long edge, for two pictures beside each other in the panel.
    static let maxPixel = 280

    typealias Draw = @MainActor (EditRecipe) async -> CGImage?

    private struct Picture {
        var edit: EditRecipe
        var values: PresetValues
        /// Nil: it could not be drawn.
        var image: CGImage?
    }

    private var pictures: [Preset.ID: Picture] = [:]
    @ObservationIgnored private var shown: [Preset] = []
    @ObservationIgnored private var draw: Draw?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var base = EditRecipe()

    /// The edit of the photo. The preset that it uses changes no picture.
    var edit: EditRecipe {
        get { base }
        set {
            var plain = newValue
            plain.preset = nil
            guard plain != base else { return }
            base = plain
            run()
        }
    }

    subscript(preset: Preset) -> CGImage? { pictures[preset.id]?.image }

    func start(edit: EditRecipe, draw: @escaping Draw) {
        self.draw = draw
        self.edit = edit
        run()
    }

    /// The list is gone.
    func stop() {
        draw = nil
        task?.cancel()
        task = nil
    }

    /// Also for a preset that changed in its place in the list.
    func show(_ preset: Preset) {
        if let index = shown.firstIndex(where: { $0.id == preset.id }) {
            shown[index] = preset
        } else {
            shown.append(preset)
        }
        run()
    }

    func hide(_ preset: Preset) { shown.removeAll { $0.id == preset.id } }

    private func run() {
        guard task == nil, draw != nil else { return }
        task = Task { [weak self] in
            while !Task.isCancelled, let self, let draw, let preset = next {
                let edit = base
                var recipe = edit
                recipe.preset = preset == .none ? nil : AppliedPreset(preset)
                let image = await draw(recipe)
                guard !Task.isCancelled else { return }
                pictures[preset.id] = Picture(
                    edit: edit, values: preset.values, image: image ?? pictures[preset.id]?.image)
            }
            if !Task.isCancelled { self?.task = nil }
        }
    }

    private var next: Preset? {
        shown.first { preset in
            guard let picture = pictures[preset.id] else { return true }
            return picture.edit != base || picture.values != preset.values
        }
    }
}
