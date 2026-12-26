import Foundation

extension EditRecipe {
    /// What the renderer draws.
    public struct Resolved: Hashable, Sendable {
        /// The sliders with those of the preset added, within their ranges. It has no preset.
        public var recipe: EditRecipe
        /// The rest of the preset, at its amount.
        public var look: PhotoLook
    }

    /// The white balance to start from when nothing says what the camera recorded: that of every image that is no RAW file.
    fileprivate static let neutralTemperature = 6500.0

    /// The edit with its preset worked in. The white balance of the photo itself is needed because a preset makes it
    /// warmer or colder, whatever it is. A hidden section stays hidden, with what the preset adds to it.
    public func resolved(asShotTemperature: Double?, asShotTint: Double?) -> Resolved {
        var recipe = self
        recipe.preset = nil
        let amount = (preset?.amount ?? 0).clamped(to: Self.amountRange) / 100
        guard let values = preset?.values, amount > 0 else { return Resolved(recipe: recipe, look: PhotoLook()) }

        func add(_ value: Double, _ own: Double, _ range: ClosedRange<Double> = Self.signedRange) -> Double {
            (own + amount * value).clamped(to: range)
        }
        // Set in one step: a sum that is zero on the way must not end the older tone of an edit.
        var light = recipe.light
        light.exposure = add(values.light.exposure, light.exposure, Self.exposureRange)
        light.contrast = add(values.light.contrast, light.contrast)
        light.highlights = add(values.light.highlights, light.highlights)
        light.shadows = add(values.light.shadows, light.shadows)
        light.whites = add(values.light.whites, light.whites)
        light.blacks = add(values.light.blacks, light.blacks)
        recipe.light = light

        // Without a change by the preset, "as shot" stays "as shot".
        if values.warmth != 0 {
            recipe.color.temperature = Self.warmer(
                color.temperature ?? asShotTemperature ?? Self.neutralTemperature, by: amount * values.warmth)
        }
        if values.tint != 0 { recipe.color.tint = add(values.tint, color.tint ?? asShotTint ?? 0, Self.tintRange) }
        recipe.color.vibrance = add(values.vibrance, color.vibrance)
        recipe.color.saturation = add(values.saturation, color.saturation)
        recipe.detail.sharpness = add(values.sharpness, detail.sharpness, Self.amountRange)
        recipe.detail.noiseReduction = add(values.noiseReduction, detail.noiseReduction, Self.amountRange)
        for hue in MixerHue.allCases {
            let (own, band) = (mixer[hue], values.mixer[hue])
            recipe.mixer[hue] = ColourMixer.Band(
                hue: add(band.hue, own.hue), saturation: add(band.saturation, own.saturation),
                luminance: add(band.luminance, own.luminance))
        }
        return Resolved(recipe: recipe, look: values.look.at(amount))
    }

    /// `temperature` in kelvin, that many mired warmer (above 0) or colder: equal steps look equal at every temperature.
    public static func warmer(_ temperature: Double, by mired: Double) -> Double {
        let result = 1e6 / Swift.max(1e6 / temperature - mired, 1)
        return result.clamped(to: temperatureRange)
    }

    /// What ⌘C takes: everything but crop and masks.
    public var copied: EditRecipe {
        var result = self
        result.reset(.crop)
        result.masks = []
        return result
    }

    /// This edit with a copied one (`copied`) in its place. Its own crop and masks stay.
    public func pasting(_ other: EditRecipe) -> EditRecipe {
        var result = other
        (result.crop, result.masks) = (crop, masks)
        return result
    }
}

extension PhotoLook {
    /// This look at a part of its strength, 0 to 1.
    fileprivate func at(_ amount: Double) -> PhotoLook {
        /// From the straight line to the place of the point.
        func part(_ curve: [CurvePoint]) -> [CurvePoint] {
            curve.map { CurvePoint(x: $0.x, y: $0.x * (1 - amount) + $0.y * amount) }
        }
        func part(_ tint: Tint) -> Tint {
            Tint(hue: tint.hue, saturation: tint.saturation * amount, luminance: tint.luminance * amount)
        }
        var result = self
        (result.curve, result.redCurve) = (part(curve), part(redCurve))
        (result.greenCurve, result.blueCurve) = (part(greenCurve), part(blueCurve))
        (result.toning.shadows, result.toning.midtones) = (part(toning.shadows), part(toning.midtones))
        (result.toning.highlights, result.toning.all) = (part(toning.highlights), part(toning.all))
        result.blackAndWhite?.strength *= amount
        result.dehaze *= amount
        result.clarity *= amount
        result.vignette *= amount
        result.grain *= amount
        return result
    }
}

extension PresetValues {
    /// What "Save as preset" takes: everything that `recipe` does, also through its own preset, but not its crop, masks and
    /// lens. A white balance becomes a step from the one of the photo, so that it fits every photo.
    public init(_ recipe: EditRecipe, asShotTemperature: Double?, asShotTint: Double?) {
        self.init()
        let resolved = recipe.resolved(asShotTemperature: asShotTemperature, asShotTint: asShotTint)
        let edit = resolved.recipe
        if edit.light.enabled { light = edit.light }
        if edit.color.enabled {
            if let temperature = edit.color.temperature {
                warmth = (1e6 / (asShotTemperature ?? EditRecipe.neutralTemperature) - 1e6 / temperature)
                    .clamped(to: Self.warmthRange)
            }
            if let ownTint = edit.color.tint { tint = (ownTint - (asShotTint ?? 0)).clamped(to: EditRecipe.tintRange) }
            (vibrance, saturation) = (edit.color.vibrance, edit.color.saturation)
        }
        if edit.detail.enabled { (sharpness, noiseReduction) = (edit.detail.sharpness, edit.detail.noiseReduction) }
        if edit.mixer.enabled { mixer = edit.mixer }
        look = resolved.look
    }
}
