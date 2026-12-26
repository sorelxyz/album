import CoreGraphics
import RollCore
import RollIngest

/// What "Auto" set in Light and in Colour since the photo was opened, and how it finds that.
struct EditAuto {
    /// The long edge of the picture that it looks at.
    static let maxPixel = 512

    fileprivate(set) var light: EditRecipe.Light?
    fileprivate(set) var colour: EditRecipe.Color?

    /// Tests put their own values here.
    var lightFor: @Sendable (CGImage) -> EditRecipe.Light = { AutoEdit.light(for: $0) }
    var colourFor: @Sendable (CGImage, _ temperature: Double, _ tint: Double) -> EditRecipe.Color = {
        AutoEdit.colour(for: $0, asShotTemperature: $1, asShotTint: $2)
    }
}

extension EditPanelModel {
    /// The part has just the values that "Auto" set.
    func isAuto(_ section: EditSection) -> Bool {
        switch section {
        case .light: auto.light == recipe.light
        case .color: auto.colour == recipe.color
        default: false
        }
    }

    /// "Auto" beside Light and beside Colour. Pressed again, it takes its values away.
    func pressAuto(_ section: EditSection, asShotTemperature: Double, asShotTint: Double) async {
        if isAuto(section) { return reset(section) }
        guard let picture else { return }
        let before = recipe
        var plain = recipe
        plain.reset(section)
        let flushes = flushCount
        guard let image = await picture(plain, EditAuto.maxPixel), flushCount == flushes else { return }
        if section == .light {
            let find = auto.lightFor
            let found = await Task.detached(priority: .userInitiated) { find(image) }.value
            guard flushCount == flushes else { return }
            guard found != EditRecipe.Light() else { return tell(.text("The light is good already")) }
            auto.light = found
            // Older sliders: "Auto" is made for the new ones, and the reset brings those.
            change { recipe in
                let light = Self.values(
                    found, of: [\.exposure, \.contrast, \.highlights, \.shadows, \.whites, \.blacks], before.light, recipe.light)
                recipe.reset(.light)
                recipe.light = light
            }
        } else {
            let find = auto.colourFor
            let found = await Task.detached(priority: .userInitiated) { find(image, asShotTemperature, asShotTint) }.value
            guard flushCount == flushes else { return }
            guard found != EditRecipe.Color() else { return tell(.text("The colours are good already")) }
            auto.colour = found
            change { recipe in
                let balance = Self.values(found, of: [\.temperature, \.tint], before.color, recipe.color)
                recipe.color = Self.values(balance, of: [\.vibrance, \.saturation], before.color, recipe.color)
            }
        }
    }

    /// What "Auto" found, but a value that the user changed while it looked stays as it is `now`.
    private static func values<Part, Value: Equatable>(
        _ found: Part, of paths: [WritableKeyPath<Part, Value>], _ before: Part, _ now: Part
    ) -> Part {
        paths.reduce(into: found) { found, path in
            if now[keyPath: path] != before[keyPath: path] { found[keyPath: path] = now[keyPath: path] }
        }
    }
}
