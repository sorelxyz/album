import Foundation

/// The presets that every Album has. They are code, not rows of the catalog: nobody can delete them.
///
/// Their numbers come from the design mockup, whose looks worked on the finished picture as `PhotoLook` does. Its contrast,
/// its fade and the light of its two colours are one curve here.
public enum AlbumPresets {
    /// The heading of the group.
    public static let group = "Album"

    public static let all: [Preset] = [
        preset(1, "Soft", saturation: -12, curve: [0.131, 0.325, 0.52, 0.716, 0.914], shadows: (234, 8), highlights: (37, 17)),
        preset(2, "Film", saturation: -16, curve: [0.098, 0.289, 0.532, 0.777, 0.976], shadows: (186, 19), highlights: (44, 40)),
        preset(3, "Warm", saturation: 4, curve: [0.022, 0.267, 0.524, 0.784, 1], shadows: (38, 23), highlights: (43, 57)),
        preset(4, "Cool", saturation: -14, curve: [0.019, 0.252, 0.504, 0.756, 0.989], shadows: (214, 31), highlights: (206, 29)),
        preset(5, "Rich", saturation: 26, curve: [0, 0.207, 0.501, 0.794, 1], highlights: (30, 7)),
        // The mockup had weights for red, green and blue. These are the same greys for a colour of half saturation.
        preset(6, "Black and white", curve: [0.013, 0.247, 0.502, 0.756, 0.99], grey: [13, 3, -4, -13, -9, -1, 14, 16]),
        preset(7, "Hard black and white", curve: [0, 0.18, 0.5, 0.82, 1], grey: [31, 17, 8, -12, -20, -17, 5, 24]),
    ]

    /// `curve`: the light at 0, a quarter, a half, three quarters and 1. The colours are hue and saturation. `number` makes the
    /// id: never give one to another preset, because an edit knows the preset that it uses by its id.
    private static func preset(
        _ number: UInt8, _ name: String, saturation: Double = 0, curve: [Double], shadows: (Double, Double) = (0, 0),
        highlights: (Double, Double) = (0, 0), grey: [Double]? = nil
    ) -> Preset {
        var values = PresetValues()
        values.saturation = saturation
        values.look.curve = curve.enumerated().map { PhotoLook.CurvePoint(x: Double($0.offset) / 4, y: $0.element) }
        values.look.toning.shadows = .init(hue: shadows.0, saturation: shadows.1)
        values.look.toning.highlights = .init(hue: highlights.0, saturation: highlights.1)
        values.look.blackAndWhite = grey.map { .init(bands: $0) }
        let id = UUID(uuid: (0xA1, 0xB0, 0, 0, 0, 0, 0x40, 0, 0x80, 0, 0, 0, 0, 0, 0, number))
        return Preset(id: id, name: name, group: group, values: values, createdAt: Date(timeIntervalSince1970: 0))
    }
}
