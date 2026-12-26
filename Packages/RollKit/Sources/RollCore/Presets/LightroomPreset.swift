import Foundation

/// A preset file of Lightroom: `.xmp`, or the older `.lrtemplate`. It is only read; nothing in it is run or opened.
public enum LightroomPreset: Hashable, Sendable {
    /// `group`: the one that the file names. `values` can be empty when `missing` says why. `missing`: what the preset also
    /// does and Album leaves out, in words.
    case preset(name: String, group: String?, values: PresetValues, missing: [String])
    /// A colour profile: only Adobe apps can read what it does.
    case profile(name: String)

    /// A larger file is no preset.
    static let mostBytes = 4_000_000
    private static let mostFiles = 2000

    /// Nil for a file that is no Lightroom preset, is damaged, or changes nothing: never a part of a preset. `fileName` gives
    /// the name when the file has none.
    public static func read(_ data: Data, fileName: String) -> LightroomPreset? {
        guard data.count <= mostBytes, let file = LightroomFile(template: data) ?? LightroomFile(xmp: data) else { return nil }
        let settings = LightroomSettings(file.settings)
        let ownName = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
        let name = file.name.flatMap(words) ?? words(ownName) ?? "Preset"
        if settings.isProfile { return .profile(name: name) }
        let values = settings.values, missing = settings.missing
        guard !values.isDefault || !missing.isEmpty else { return nil }
        return .preset(name: name, group: file.group.flatMap(words), values: values, missing: missing)
    }

    /// One line of at most 100 characters; nil when nothing is left.
    private static func words(_ text: String) -> String? {
        let line = text.prefix(1000).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.isEmpty ? nil : String(line.prefix(100))
    }

    /// The preset files in `urls` (files, and folders to any depth), each one once, in the order of the Finder. It looks no
    /// further than the first 2000, and finds none when its task is cancelled.
    public static func files(in urls: [URL]) -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        func isPreset(_ url: URL) -> Bool {
            guard ["xmp", "lrtemplate"].contains(url.pathExtension.lowercased()),
                  let values = try? url.resourceValues(forKeys: keys)
            else { return false }
            return values.isRegularFile == true && (values.fileSize ?? 0) <= mostBytes
        }
        var found: [String: URL] = [:]
        for url in urls where found.count < mostFiles {
            if isPreset(url) { found[url.standardizedFileURL.path] = url }
            // Hidden files: a zip from a Mac has a "._" file beside each real one. A file has nothing to go through.
            let folder = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles)
            while !Task.isCancelled, found.count < mostFiles, let file = folder?.nextObject() as? URL {
                if isPreset(file) { found[file.standardizedFileURL.path] = file }
            }
        }
        if Task.isCancelled { return [] }
        return found.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }.map(\.value)
    }
}

/// The settings of a preset file, by Adobe's names, and what they are in Album.
private struct LightroomSettings {
    private let fields: [String: LightroomFile.Value]

    init(_ fields: [String: LightroomFile.Value]) { self.fields = fields }

    private func number(_ key: String) -> Double? { fields[key]?.number }
    private func value(_ key: String) -> Double { number(key) ?? 0 }
    private func signed(_ value: Double) -> Double { value.clamped(to: EditRecipe.signedRange) }
    private func amount(_ value: Double) -> Double { value.clamped(to: EditRecipe.amountRange) }

    var isProfile: Bool { fields["PresetType"]?.text == "Look" || fields["RGBTable"] != nil }

    // MARK: Values

    /// Written before Lightroom 4 (2012), whose sliders are others. A file that does not say its version shows it by the names
    /// of its sliders.
    private var isOlderProcess: Bool {
        if let version = number("ProcessVersion") { return version < 6 }
        let names = ["Exposure", "Contrast", "Clarity"] + Self.olderSliders.map(\.name)
        return !fields.keys.contains { $0.hasSuffix("2012") } && names.contains { fields[$0] != nil }
    }

    private var isGrey: Bool {
        fields["ConvertToGrayscale"]?.text?.lowercased() == "true" || profileNames.contains("Adobe Monochrome")
    }

    var values: PresetValues {
        var result = PresetValues()
        let isOlder = isOlderProcess
        func new(_ key: String) -> Double { isOlder ? 0 : value(key) }
        result.light.exposure = value(isOlder ? "Exposure" : "Exposure2012").clamped(to: EditRecipe.exposureRange)
        // 25 was "no contrast" then.
        result.light.contrast = signed(isOlder ? (number("Contrast") ?? 25) - 25 : value("Contrast2012"))
        result.light.highlights = signed(new("Highlights2012") + value("ParametricLights") * 0.5)
        result.light.shadows = signed(new("Shadows2012") + value("ParametricDarks") * 0.5)
        result.light.whites = signed(new("Whites2012") + value("ParametricHighlights") * 0.4)
        result.light.blacks = signed(new("Blacks2012") + value("ParametricShadows") * 0.4)
        result.warmth = signed(value("IncrementalTemperature") * 0.6)
        result.tint = value("IncrementalTint").clamped(to: EditRecipe.tintRange)
        result.vibrance = signed(value("Vibrance"))
        result.saturation = signed(value("Saturation"))
        // Lightroom sharpens every RAW photo by 40 without a preset.
        result.sharpness = amount((value("Sharpness") - 40) * 0.7)
        result.noiseReduction = amount(value("LuminanceSmoothing"))
        result.look = look(isOlder: isOlder)
        // Lightroom has the mixer or the black and white mix, never both.
        if !isGrey {
            for hue in MixerHue.allCases {
                let name = Self.name(hue)
                result.mixer[hue] = .init(
                    hue: value("HueAdjustment\(name)"), saturation: value("SaturationAdjustment\(name)"),
                    luminance: value("LuminanceAdjustment\(name)"))
            }
        }
        return result
    }

    private func look(isOlder: Bool) -> PhotoLook {
        var look = PhotoLook()
        look.clarity = signed(value(isOlder ? "Clarity" : "Clarity2012") + value("Texture") * 0.5)
        look.dehaze = signed(value("Dehaze"))
        look.vignette = signed(value("PostCropVignetteAmount"))
        look.grain = amount(value("GrainAmount"))
        if isGrey { look.blackAndWhite = .init(bands: MixerHue.allCases.map { value("GrayMixer\(Self.name($0))") }) }
        // Every older RAW photo had "Medium Contrast": it is part of how Album shows a photo without an edit.
        if !isOlder {
            look.curve = curve("ToneCurvePV2012")
            look.redCurve = curve("ToneCurvePV2012Red")
            look.greenCurve = curve("ToneCurvePV2012Green")
            look.blueCurve = curve("ToneCurvePV2012Blue")
        } else if fields["ToneCurveName"]?.text != "Medium Contrast" {
            look.curve = curve("ToneCurve")
        }

        func tint(_ hue: String, _ saturation: String, _ light: String) -> PhotoLook.Tint {
            var tint = PhotoLook.Tint(saturation: amount(value(saturation)), luminance: signed(value(light)))
            if tint.saturation > 0 { tint.hue = value(hue).clamped(to: 0...360) }
            return tint
        }
        look.toning.shadows = tint("SplitToningShadowHue", "SplitToningShadowSaturation", "ColorGradeShadowLum")
        look.toning.midtones = tint("ColorGradeMidtoneHue", "ColorGradeMidtoneSat", "ColorGradeMidtoneLum")
        look.toning.highlights = tint("SplitToningHighlightHue", "SplitToningHighlightSaturation", "ColorGradeHighlightLum")
        look.toning.all = tint("ColorGradeGlobalHue", "ColorGradeGlobalSat", "ColorGradeGlobalLum")
        if !look.toning.isDefault { look.toning.balance = signed(value("SplitToningBalance")) }
        return look
    }

    private static func name(_ hue: MixerHue) -> String {
        switch hue {
        case .red: "Red"
        case .orange: "Orange"
        case .yellow: "Yellow"
        case .green: "Green"
        case .aqua: "Aqua"
        case .blue: "Blue"
        case .purple: "Purple"
        case .magenta: "Magenta"
        }
    }

    /// The points of a curve from 0 to 255, rising; empty for a straight line and for what is no curve. The places are whole
    /// numbers, so there are never more than 256 points.
    private func curve(_ key: String) -> [PhotoLook.CurvePoint] {
        guard let numbers = fields[key]?.numbers, numbers.count.isMultiple(of: 2) else { return [] }
        let range = 0.0...255
        var points: [Double: Double] = [:]
        for index in stride(from: 0, to: numbers.count, by: 2) {
            points[numbers[index].clamped(to: range).rounded()] = numbers[index + 1].clamped(to: range)
        }
        guard points.count > 1, points.contains(where: { abs($0.key - $0.value) >= 0.5 }) else { return [] }
        return points.sorted { $0.key < $1.key }.map { .init(x: $0.key / 255, y: $0.value / 255) }
    }

    // MARK: What Album leaves out

    /// The sliders before 2012 that no slider of Album is like, with the place where they changed nothing.
    private static let olderSliders = [
        (name: "FillLight", plain: 0.0), (name: "HighlightRecovery", plain: 0.0), (name: "Brightness", plain: 50.0),
        (name: "Shadows", plain: 5.0),
    ]

    /// A new file has its profile in `Look`, an older one only in `CameraProfile`.
    private var profileNames: [String] {
        var names: [String] = []
        if let look = fields["Look"], !look.isEmpty { names.append(look.fields["Name"]?.text ?? "") }
        if let camera = fields["CameraProfile"], !camera.isEmpty { names.append(camera.text ?? "") }
        return names
    }

    var missing: [String] {
        var words: [String] = []
        // "Embedded" is the one of a JPEG.
        if !Set(profileNames).isSubset(of: ["Adobe Color", "Adobe Standard", "Adobe Monochrome", "Embedded"]) {
            words.append("an Adobe profile")
        }
        // The last three are the masks of older versions.
        if ["MaskGroupBasedCorrections", "GradientBasedCorrections", "CircularGradientBasedCorrections", "PaintBasedCorrections"]
            .contains(where: { fields[$0]?.isEmpty == false }) {
            words.append("a mask")
        }
        // An entry of only -1 is an unused one.
        if let points = fields["PointColors"], !points.isEmpty, points.numbers?.allSatisfy({ $0 == -1 }) != true {
            words.append("point colour")
        }
        if ["ShadowTint", "RedHue", "RedSaturation", "GreenHue", "GreenSaturation", "BlueHue", "BlueSaturation"]
            .contains(where: { value($0) != 0 }) {
            words.append("camera calibration")
        }
        if fields["WhiteBalance"]?.text != "As Shot", ["Temperature", "Tint"].contains(where: { fields[$0]?.isEmpty == false }) {
            words.append("a fixed white balance")
        }
        if isOlderProcess, Self.olderSliders.contains(where: { (number($0.name) ?? $0.plain) != $0.plain }) {
            words.append("sliders of an old Lightroom version")
        }
        return words
    }
}
