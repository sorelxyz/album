import Foundation

/// The sections of the edit panel, in panel order. Each one can be hidden (its eye toggle) or reset
/// on its own.
public enum EditSection: String, Codable, CaseIterable, Hashable, Sendable {
    case crop, light, color, mixer, detail, optics, preset, masks
}

/// A non-destructive photo edit: slider values and the crop. The original file never changes; the
/// renderer (`EditRenderer` in RollIngest) applies the recipe to it.
///
/// Every section has `enabled`: a disabled section renders as its defaults. The edit panel's
/// eye toggles and Before/After use `applying(sectionsVisible:)` for the preview only; the
/// saved recipe keeps every section enabled.
///
/// Decoding is tolerant: missing fields take their defaults, unknown fields are ignored, and
/// values out of range are clamped. A crop, a mixer, a preset or a mask that cannot be read is
/// left out alone; `init(whole:)` refuses such an edit.
public struct EditRecipe: Codable, Hashable, Sendable {
    /// The versions of the stored text. 3: it can have a mixer, a preset and masks. 2: the tone sliders work on the light of the
    /// photo (`LightTone` in RollIngest). 1: on the finished picture, as Album did until December 2026.
    public static let currentVersion = 3

    /// What an Album has to know to show the edit: this version, or the newer one that made it. The text has an older number when
    /// that is enough (`encode`).
    public private(set) var version = EditRecipe.currentVersion
    /// The tone sliders still render the older way. An older edit keeps its look until `useCurrentTone()`, also with a mask, a
    /// preset or a mixer.
    public private(set) var usesOlderTone = false
    public var light = Light() {
        didSet { leaveOlderTone() }
    }
    public var color = Color()
    public var detail = Detail()
    public var optics = Optics()
    /// Quarter turns, straighten and crop (see `EditRecipe+Crop.swift`). Recipes saved before crop
    /// existed decode with the default: the whole photo.
    public var crop = Crop()
    public var mixer = ColourMixer()
    /// Its values are added to the sliders when the photo is drawn (`resolved`).
    public var preset: AppliedPreset?
    /// In the order they were made; each one works on what the ones before it left.
    public var masks: [EditMask] = []

    public init() {}

    // MARK: Ranges

    /// Exposure in EV.
    public static let exposureRange: ClosedRange<Double> = -5...5
    /// Contrast, highlights, shadows, whites, blacks, vibrance, saturation.
    public static let signedRange: ClosedRange<Double> = -100...100
    /// Sharpness and noise reduction.
    public static let amountRange: ClosedRange<Double> = 0...100
    /// White balance temperature in kelvin.
    public static let temperatureRange: ClosedRange<Double> = 2000...50000
    public static let tintRange: ClosedRange<Double> = -150...150

    // MARK: Sections

    public struct Light: Codable, Hashable, Sendable {
        public var enabled = true
        public var exposure: Double = 0
        public var contrast: Double = 0
        public var highlights: Double = 0
        public var shadows: Double = 0
        public var whites: Double = 0
        public var blacks: Double = 0

        public init() {}

        var isDefault: Bool { exposure == 0 && !hasTone }

        /// A slider that shapes the tones is away from zero (exposure is not one: it is the same in every version).
        public var hasTone: Bool {
            contrast != 0 || highlights != 0 || shadows != 0 || whites != 0 || blacks != 0
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
            exposure = try c.decodeIfPresent(Double.self, forKey: .exposure)?.clamped(to: EditRecipe.exposureRange) ?? 0
            contrast = try c.decodeIfPresent(Double.self, forKey: .contrast)?.clamped(to: EditRecipe.signedRange) ?? 0
            highlights = try c.decodeIfPresent(Double.self, forKey: .highlights)?.clamped(to: EditRecipe.signedRange) ?? 0
            shadows = try c.decodeIfPresent(Double.self, forKey: .shadows)?.clamped(to: EditRecipe.signedRange) ?? 0
            whites = try c.decodeIfPresent(Double.self, forKey: .whites)?.clamped(to: EditRecipe.signedRange) ?? 0
            blacks = try c.decodeIfPresent(Double.self, forKey: .blacks)?.clamped(to: EditRecipe.signedRange) ?? 0
        }
    }

    public struct Color: Codable, Hashable, Sendable {
        public var enabled = true
        /// Kelvin; nil keeps the white balance the camera recorded ("as shot").
        public var temperature: Double?
        /// Nil keeps the tint the camera recorded.
        public var tint: Double?
        public var vibrance: Double = 0
        public var saturation: Double = 0

        public init() {}

        var isDefault: Bool {
            temperature == nil && tint == nil && vibrance == 0 && saturation == 0
        }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
            temperature = try c.decodeIfPresent(Double.self, forKey: .temperature)?.clamped(to: EditRecipe.temperatureRange)
            tint = try c.decodeIfPresent(Double.self, forKey: .tint)?.clamped(to: EditRecipe.tintRange)
            vibrance = try c.decodeIfPresent(Double.self, forKey: .vibrance)?.clamped(to: EditRecipe.signedRange) ?? 0
            saturation = try c.decodeIfPresent(Double.self, forKey: .saturation)?.clamped(to: EditRecipe.signedRange) ?? 0
        }
    }

    public struct Detail: Codable, Hashable, Sendable {
        public var enabled = true
        public var sharpness: Double = 0
        public var noiseReduction: Double = 0
        /// Asks for the system's enhanced RAW decoder (version 9, macOS 27). Where the system or the camera does not have
        /// it, the photo renders as without it.
        public var enhanced = false

        public init() {}

        var isDefault: Bool { sharpness == 0 && noiseReduction == 0 && !enhanced }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
            sharpness = try c.decodeIfPresent(Double.self, forKey: .sharpness)?.clamped(to: EditRecipe.amountRange) ?? 0
            noiseReduction = try c.decodeIfPresent(Double.self, forKey: .noiseReduction)?.clamped(to: EditRecipe.amountRange) ?? 0
            enhanced = try c.decodeIfPresent(Bool.self, forKey: .enhanced) ?? false
        }
    }

    public struct Optics: Codable, Hashable, Sendable {
        public var enabled = true
        /// The camera's lens profile (distortion and vignetting), when the decoder has one.
        public var lensCorrection = true

        public init() {}

        var isDefault: Bool { lensCorrection }

        public init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
            lensCorrection = try c.decodeIfPresent(Bool.self, forKey: .lensCorrection) ?? true
        }
    }

    private enum CodingKeys: String, CodingKey {
        case version, olderTone, light, color, detail, optics, crop, mixer, preset, masks
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let stored = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        version = max(stored, Self.currentVersion)
        usesOlderTone = try stored < 2
            || decoder.part(or: false) { try c.decodeIfPresent(Bool.self, forKey: .olderTone) ?? false }
        light = try c.decodeIfPresent(Light.self, forKey: .light) ?? Light()
        color = try c.decodeIfPresent(Color.self, forKey: .color) ?? Color()
        detail = try c.decodeIfPresent(Detail.self, forKey: .detail) ?? Detail()
        optics = try c.decodeIfPresent(Optics.self, forKey: .optics) ?? Optics()
        // A crop that cannot be read at all (a later format, a hand edit) keeps the whole photo.
        crop = try decoder.part(or: Crop()) { try c.decodeIfPresent(Crop.self, forKey: .crop) ?? Crop() }
        mixer = try decoder.part(or: ColourMixer()) { try c.decodeIfPresent(ColourMixer.self, forKey: .mixer) ?? ColourMixer() }
        preset = try decoder.part(or: nil) { try c.decodeIfPresent(AppliedPreset.self, forKey: .preset) }
        masks = try decoder.part(or: []) { try c.decodeIfPresent([StoredMask].self, forKey: .masks)?.compactMap(\.mask) ?? [] }
        leaveOlderTone()
    }

    /// A mask in the text; nil when it cannot be read.
    private struct StoredMask: Decodable {
        var mask: EditMask?

        init(from decoder: any Decoder) throws {
            mask = try decoder.part(or: nil) { try EditMask(from: decoder) }
        }
    }

    /// An edit without a mixer, a preset or masks is stored as before them, with version 1 or 2: a link knows a photo by this
    /// text. With one of them it has version 3, which an Album that has no masks refuses to share. The older tone has a key of its
    /// own then.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        let hasMixer = !mixer.isDefault || !mixer.enabled
        let hasNewContent = hasMixer || preset != nil || !masks.isEmpty
        let stored = version > Self.currentVersion || hasNewContent ? version : usesOlderTone ? 1 : 2
        try c.encode(stored, forKey: .version)
        if usesOlderTone, stored > 1 { try c.encode(true, forKey: .olderTone) }
        try c.encode(light, forKey: .light)
        try c.encode(color, forKey: .color)
        try c.encode(detail, forKey: .detail)
        try c.encode(optics, forKey: .optics)
        try c.encode(crop, forKey: .crop)
        if hasMixer { try c.encode(mixer, forKey: .mixer) }
        try c.encodeIfPresent(preset, forKey: .preset)
        if !masks.isEmpty { try c.encode(masks, forKey: .masks) }
    }

    // MARK: The older tone

    /// Renders the same slider values the current way: the photo changes its look.
    public mutating func useCurrentTone() { usesOlderTone = false }

    /// With every tone slider at zero both ways give the same picture, so nothing holds the recipe back.
    private mutating func leaveOlderTone() {
        if usesOlderTone, !light.hasTone { useCurrentTone() }
    }

    // MARK: Queries

    /// True when nothing has to be stored: every section is disabled or at its defaults, and there is no mask (one whose
    /// tools are at zero is kept too).
    public var isIdentity: Bool {
        EditSection.allCases.allSatisfy { !isEnabled($0) || isDefault($0) }
    }

    public func isEnabled(_ section: EditSection) -> Bool {
        switch section {
        case .light: light.enabled
        case .color: color.enabled
        case .detail: detail.enabled
        case .optics: optics.enabled
        case .crop: crop.enabled
        case .mixer: mixer.enabled
        case .preset, .masks: true
        }
    }

    /// True when the section's values are its defaults (whether or not it is enabled).
    public func isDefault(_ section: EditSection) -> Bool {
        switch section {
        case .light: light.isDefault
        case .color: color.isDefault
        case .detail: detail.isDefault
        case .optics: optics.isDefault
        case .crop: crop.isDefault
        case .mixer: mixer.isDefault
        case .preset: preset.map { $0.amount == 0 || $0.values.isDefault } ?? true
        case .masks: masks.isEmpty
        }
    }

    /// The recipe with the sections not in `sectionsVisible` disabled. The eye toggles use it; an
    /// empty set is Before (the original).
    public func applying(sectionsVisible: Set<EditSection>) -> EditRecipe {
        var result = self
        result.light.enabled = light.enabled && sectionsVisible.contains(.light)
        result.color.enabled = color.enabled && sectionsVisible.contains(.color)
        result.detail.enabled = detail.enabled && sectionsVisible.contains(.detail)
        result.optics.enabled = optics.enabled && sectionsVisible.contains(.optics)
        result.crop.enabled = crop.enabled && sectionsVisible.contains(.crop)
        result.mixer.enabled = mixer.enabled && sectionsVisible.contains(.mixer)
        if !sectionsVisible.contains(.preset) { result.preset = nil }
        if !sectionsVisible.contains(.masks) { result.masks = [] }
        return result
    }

    /// Sets the section's values to their defaults and keeps its `enabled` flag.
    public mutating func reset(_ section: EditSection) {
        switch section {
        case .light:
            let enabled = light.enabled
            light = Light()
            light.enabled = enabled
        case .color:
            let enabled = color.enabled
            color = Color()
            color.enabled = enabled
        case .detail:
            let enabled = detail.enabled
            detail = Detail()
            detail.enabled = enabled
        case .optics:
            let enabled = optics.enabled
            optics = Optics()
            optics.enabled = enabled
        case .crop:
            let enabled = crop.enabled
            crop = Crop()
            crop.enabled = enabled
        case .mixer:
            let enabled = mixer.enabled
            mixer = ColourMixer()
            mixer.enabled = enabled
        case .preset: preset = nil
        case .masks: masks = []
        }
    }
}

extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double {
        guard !isNaN else { return range.lowerBound < 0 && range.upperBound > 0 ? 0 : range.lowerBound }
        return Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}
