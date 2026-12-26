import Foundation

/// What a preset does. Its slider values are added to the user's own; `look` has the rest.
public struct PresetValues: Codable, Hashable, Sendable {
    public var light = EditRecipe.Light()
    /// Warmer or colder than the photo is, in mired (`EditRecipe.warmer`).
    public var warmth: Double = 0
    /// Added to the tint, -150 to 150.
    public var tint: Double = 0
    public var vibrance: Double = 0
    public var saturation: Double = 0
    public var sharpness: Double = 0
    public var noiseReduction: Double = 0
    public var mixer = ColourMixer()
    public var look = PhotoLook()

    /// Every step inside `EditRecipe.temperatureRange` fits: from 2000 K to 50000 K are 480 mired.
    public static let warmthRange: ClosedRange<Double> = -500...500

    public init() {}

    public var isDefault: Bool { self == PresetValues() }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        light = try c.decodeIfPresent(EditRecipe.Light.self, forKey: .light) ?? EditRecipe.Light()
        warmth = try c.decodeIfPresent(Double.self, forKey: .warmth)?.clamped(to: Self.warmthRange) ?? 0
        tint = try c.decodeIfPresent(Double.self, forKey: .tint)?.clamped(to: EditRecipe.tintRange) ?? 0
        vibrance = try c.decodeIfPresent(Double.self, forKey: .vibrance)?.clamped(to: EditRecipe.signedRange) ?? 0
        saturation = try c.decodeIfPresent(Double.self, forKey: .saturation)?.clamped(to: EditRecipe.signedRange) ?? 0
        sharpness = try c.decodeIfPresent(Double.self, forKey: .sharpness)?.clamped(to: EditRecipe.amountRange) ?? 0
        noiseReduction = try c.decodeIfPresent(Double.self, forKey: .noiseReduction)?.clamped(to: EditRecipe.amountRange) ?? 0
        mixer = try c.decodeIfPresent(ColourMixer.self, forKey: .mixer) ?? ColourMixer()
        look = try c.decodeIfPresent(PhotoLook.self, forKey: .look) ?? PhotoLook()
    }
}

/// A preset in the list.
public struct Preset: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    /// The heading in the list: `Preset.ownGroup`, or the name of an imported group.
    public var group: String
    public var values: PresetValues
    /// What Lightroom also does and Album leaves out, in words ("a mask", "point colour").
    public var missing: [String]
    public var createdAt: Date

    public static let ownGroup = "Yours"

    public init(
        id: UUID = UUID(), name: String, group: String = Preset.ownGroup, values: PresetValues, missing: [String] = [],
        createdAt: Date = Date()
    ) {
        (self.id, self.name, self.group, self.values) = (id, name, group, values)
        (self.missing, self.createdAt) = (missing, createdAt)
    }
}

/// The preset on a photo: a copy, so the photo stays the same when the preset is deleted.
public struct AppliedPreset: Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var values: PresetValues
    /// 0 to 100.
    public var amount: Double

    public init(_ preset: Preset, amount: Double = 100) {
        (id, name, values) = (preset.id, preset.name, preset.values)
        self.amount = amount.clamped(to: EditRecipe.amountRange)
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Only the mark in the list needs the id: a preset without one still draws.
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID(uuid: UUID_NULL)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "Preset"
        values = try c.value(.values, or: PresetValues(), needed: decoder.needsWholeEdit)
        amount = try c.decodeIfPresent(Double.self, forKey: .amount)?.clamped(to: EditRecipe.amountRange) ?? 100
    }
}
