import Foundation

/// The eight colours of the mixer and of a black and white mix, in the order of the dots.
public enum MixerHue: Int, Codable, CaseIterable, Hashable, Sendable {
    case red, orange, yellow, green, aqua, blue, purple, magenta

    /// The middle of the colour on the colour wheel, in degrees.
    public var degrees: Double {
        switch self {
        case .red: 0
        case .orange: 28
        case .yellow: 56
        case .green: 115
        case .aqua: 175
        case .blue: 214
        case .purple: 272
        case .magenta: 325
        }
    }
}

/// Hue, saturation and light of one colour of the photo alone.
public struct ColourMixer: Codable, Hashable, Sendable {
    /// All from -100 to 100.
    public struct Band: Codable, Hashable, Sendable {
        public var hue: Double = 0
        public var saturation: Double = 0
        public var luminance: Double = 0

        public init(hue: Double = 0, saturation: Double = 0, luminance: Double = 0) {
            self.hue = hue.clamped(to: EditRecipe.signedRange)
            self.saturation = saturation.clamped(to: EditRecipe.signedRange)
            self.luminance = luminance.clamped(to: EditRecipe.signedRange)
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                hue: try c.decodeIfPresent(Double.self, forKey: .hue) ?? 0,
                saturation: try c.decodeIfPresent(Double.self, forKey: .saturation) ?? 0,
                luminance: try c.decodeIfPresent(Double.self, forKey: .luminance) ?? 0)
        }

        public var isDefault: Bool { hue == 0 && saturation == 0 && luminance == 0 }
    }

    public var enabled = true
    /// Always one for each `MixerHue`.
    public private(set) var bands = [Band](repeating: Band(), count: MixerHue.allCases.count)

    public init() {}

    public subscript(hue: MixerHue) -> Band {
        get { bands[hue.rawValue] }
        set { bands[hue.rawValue] = newValue }
    }

    public var isDefault: Bool { bands.allSatisfy(\.isDefault) }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        for (index, band) in (try c.decodeIfPresent([Band].self, forKey: .bands) ?? []).prefix(bands.count).enumerated() {
            bands[index] = band
        }
    }
}
