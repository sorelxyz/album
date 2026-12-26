import Foundation

/// What only a preset can do to a photo: no slider in the edit list has these.
public struct PhotoLook: Codable, Hashable, Sendable {
    /// A point of a curve: `x` before, `y` after, 0 to 1 on the finished picture (sRGB numbers).
    public struct CurvePoint: Codable, Hashable, Sendable {
        public var x, y: Double
        public init(x: Double, y: Double) { (self.x, self.y) = (x.clamped(to: 0...1), y.clamped(to: 0...1)) }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(x: try c.decode(Double.self, forKey: .x), y: try c.decode(Double.self, forKey: .y))
        }
    }

    /// A colour that is added to one part of the tones.
    public struct Tint: Codable, Hashable, Sendable {
        /// Degrees on the colour wheel.
        public var hue: Double = 0
        /// 0 to 100.
        public var saturation: Double = 0
        /// -100 to 100.
        public var luminance: Double = 0
        public init(hue: Double = 0, saturation: Double = 0, luminance: Double = 0) {
            (self.hue, self.saturation, self.luminance) = (hue, saturation, luminance)
        }
        public var isDefault: Bool { saturation == 0 && luminance == 0 }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            hue = try c.decodeIfPresent(Double.self, forKey: .hue)?.clamped(to: 0...360) ?? 0
            saturation = try c.decodeIfPresent(Double.self, forKey: .saturation)?.clamped(to: EditRecipe.amountRange) ?? 0
            luminance = try c.decodeIfPresent(Double.self, forKey: .luminance)?.clamped(to: EditRecipe.signedRange) ?? 0
        }
    }

    public struct Toning: Codable, Hashable, Sendable {
        public var shadows = Tint(), midtones = Tint(), highlights = Tint(), all = Tint()
        /// -100: the colour of the shadows reaches far up; 100: that of the highlights far down.
        public var balance: Double = 0
        public init() {}
        public var isDefault: Bool { shadows.isDefault && midtones.isDefault && highlights.isDefault && all.isDefault }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            shadows = try c.decodeIfPresent(Tint.self, forKey: .shadows) ?? Tint()
            midtones = try c.decodeIfPresent(Tint.self, forKey: .midtones) ?? Tint()
            highlights = try c.decodeIfPresent(Tint.self, forKey: .highlights) ?? Tint()
            all = try c.decodeIfPresent(Tint.self, forKey: .all) ?? Tint()
            balance = try c.decodeIfPresent(Double.self, forKey: .balance)?.clamped(to: EditRecipe.signedRange) ?? 0
        }
    }

    /// The photo in grey. `bands`: how bright each colour gets, -100 to 100, in the order of `MixerHue`.
    public struct BlackAndWhite: Codable, Hashable, Sendable {
        public private(set) var bands: [Double]
        /// 1: no colour is left.
        public var strength: Double

        public init(bands: [Double] = [], strength: Double = 1) {
            let known = bands.prefix(MixerHue.allCases.count).map { $0.clamped(to: EditRecipe.signedRange) }
            self.bands = known + [Double](repeating: 0, count: MixerHue.allCases.count - known.count)
            self.strength = strength.clamped(to: 0...1)
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(
                bands: try c.decodeIfPresent([Double].self, forKey: .bands) ?? [],
                strength: try c.decodeIfPresent(Double.self, forKey: .strength) ?? 1)
        }
    }

    /// Rising in `x`; fewer than two points is a straight line.
    public var curve: [CurvePoint] = []
    public var redCurve: [CurvePoint] = []
    public var greenCurve: [CurvePoint] = []
    public var blueCurve: [CurvePoint] = []
    public var toning = Toning()
    public var blackAndWhite: BlackAndWhite?
    /// -100 to 100.
    public var dehaze: Double = 0
    /// -100 to 100.
    public var clarity: Double = 0
    /// -100 (dark corners) to 100 (bright corners).
    public var vignette: Double = 0
    /// 0 to 100.
    public var grain: Double = 0

    public init() {}

    public var isDefault: Bool { self == PhotoLook() }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        curve = try c.decodeIfPresent([CurvePoint].self, forKey: .curve) ?? []
        redCurve = try c.decodeIfPresent([CurvePoint].self, forKey: .redCurve) ?? []
        greenCurve = try c.decodeIfPresent([CurvePoint].self, forKey: .greenCurve) ?? []
        blueCurve = try c.decodeIfPresent([CurvePoint].self, forKey: .blueCurve) ?? []
        toning = try c.decodeIfPresent(Toning.self, forKey: .toning) ?? Toning()
        blackAndWhite = try c.decodeIfPresent(BlackAndWhite.self, forKey: .blackAndWhite)
        dehaze = try c.decodeIfPresent(Double.self, forKey: .dehaze)?.clamped(to: EditRecipe.signedRange) ?? 0
        clarity = try c.decodeIfPresent(Double.self, forKey: .clarity)?.clamped(to: EditRecipe.signedRange) ?? 0
        vignette = try c.decodeIfPresent(Double.self, forKey: .vignette)?.clamped(to: EditRecipe.signedRange) ?? 0
        grain = try c.decodeIfPresent(Double.self, forKey: .grain)?.clamped(to: EditRecipe.amountRange) ?? 0
    }
}
