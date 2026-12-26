import SwiftUI

/// The photo page: the sliders go to their places, and the photo gets lighter and warmer.
struct EditScene: View {
    /// 0 to 1 for each slider that moves.
    @State private var moved: [Slider: Double] = [:]
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    private enum Slider: CaseIterable {
        case exposure, shadows, temperature, vibrance
    }

    private struct Row {
        var glyph: Glyph
        var name: String
        var slider: Slider?
        /// Where the knob starts, and where it ends.
        var from = 0.5
        var to = 0.5
        var text: (Double) -> String = { _ in "0" }
    }

    private static let light: [Row] = [
        Row(glyph: .exposure, name: "Exposure", slider: .exposure, to: 0.63) { signed(1.35 * $0, digits: 2) },
        Row(glyph: .contrast, name: "Contrast"), Row(glyph: .highlights, name: "Highlights"),
        Row(glyph: .shadows, name: "Shadows", slider: .shadows, to: 0.72) { signed(46 * $0, digits: 0) },
        Row(glyph: .whites, name: "Whites"), Row(glyph: .blacks, name: "Blacks"),
    ]
    private static let colour: [Row] = [
        Row(glyph: .temperature, name: "Temperature", slider: .temperature, from: 0.35, to: 0.49) { "\(Int(5200 + 1700 * $0)) K" },
        Row(glyph: .tint, name: "Tint"),
        Row(glyph: .vibrance, name: "Vibrance", slider: .vibrance, to: 0.68) { signed(38 * $0, digits: 0) },
    ]

    private static func signed(_ value: Double, digits: Int) -> String {
        value < 0.005 ? "0" : String(format: "+%.\(digits)f", value)
    }

    private func amount(_ slider: Slider) -> Double { moved[slider] ?? 0 }

    var body: some View {
        ZStack(alignment: .topLeading) {
            bar
            // The photo on itself as light: the dark parts stay dark, as with a longer exposure.
            SamplePhoto.dog.image
                .resizable()
                .overlay { glow(amount(.exposure)) }
                .overlay { glow(0.45 * amount(.shadows)) }
                .compositingGroup()
                .saturation(1 + 0.3 * amount(.vibrance))
                .colorMultiply(Color(red: 1, green: 1 - 0.02 * amount(.temperature), blue: 1 - 0.1 * amount(.temperature)))
                .frame(width: 944, height: 629)
                .position(x: 488, y: 390)
            HStack {
                Text("Edit with AI...").foregroundStyle(Color.rollMuted)
                Spacer(minLength: 0)
                GlyphIcon(.up, size: 18)
                    .foregroundStyle(Color.rollMuted)
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(Color.rollFill2))
            }
            .font(.system(size: 15.5))
            .padding(.leading, 22)
            .padding(.trailing, 5)
            .frame(width: 420, height: 44)
            .background(Capsule().fill(Color.rollFill))
            .position(x: 488, y: 760)
            panel
        }
        .foregroundStyle(Color.rollInk)
        .frame(width: TourFrame.window.width, height: TourFrame.window.height, alignment: .topLeading)
        .task { try? await play() }
    }

    private func glow(_ amount: Double) -> some View { SamplePhoto.dog.image.resizable().opacity(amount).blendMode(.screen) }

    private var bar: some View {
        HStack(spacing: 16) {
            GlyphIcon(.back, size: 20)
            Text("P1050007").fontWeight(.semibold)
            Text("1 of 6,204").foregroundStyle(Color.rollMuted)
            Spacer(minLength: 0)
            ForEach([Glyph.heart, .edit, .info, .out, .trash], id: \.self) { glyph in
                GlyphIcon(glyph, size: 20)
                    .foregroundStyle(glyph == .edit ? Color.rollOnInk : .rollInk)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(glyph == .edit ? Color.rollInk : .clear))
            }
        }
        .font(.system(size: 14))
        .frame(width: 868, height: 32)
        .offset(x: 94, y: 15)
    }

    private var panel: some View {
        ZStack(alignment: .topLeading) {
            Color.rollLine.frame(width: 1)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 16) {
                    Text("Edit").fontWeight(.semibold)
                    Text("Presets").fontWeight(.medium).foregroundStyle(Color.rollMuted)
                }
                .font(.system(size: 18))
                .frame(height: 32)
                HStack(spacing: 6) {
                    mask("Photo", isOn: true)
                    mask("Dog", isOn: false)
                }
                .padding(.top, 18)
                section(.light, "Light", rows: Self.light).padding(.top, 26)
                section(.colour, "Colour", rows: Self.colour).padding(.top, 14)
            }
            .padding(.leading, 22)
            .padding(.trailing, 21)
            .padding(.top, 15)
        }
        .frame(width: 304, height: TourFrame.window.height, alignment: .topLeading)
        .clipped()
        .offset(x: 976)
    }

    private func mask(_ name: String, isOn: Bool) -> some View {
        VStack(spacing: 5) {
            SamplePhoto.dog.image.resizable().scaledToFill().frame(width: 40, height: 40)
                .clipShape(isOn ? AnyShape(Rectangle()) : AnyShape(Ellipse()))
            Text(name).font(.system(size: 11.5, weight: .medium))
        }
        .foregroundStyle(isOn ? Color.rollOnInk : .rollMuted)
        .frame(width: 52, height: 72)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(isOn ? Color.rollInk : .clear))
    }

    private func section(_ glyph: Glyph, _ name: String, rows: [Row]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 11) {
                GlyphIcon(glyph, size: 20)
                Text(name).font(.system(size: 18, weight: .semibold))
                Spacer(minLength: 0)
                Text("Auto").font(.system(size: 13, weight: .medium)).foregroundStyle(Color.rollMuted)
            }
            .frame(height: 34)
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                let part = row.slider.map(amount) ?? 0
                SliderRow(
                    glyph: row.glyph, name: row.name, start: row.from, knob: row.from + (row.to - row.from) * part, part: part,
                    text: row.text)
            }
        }
    }

    private func play() async throws {
        guard !reducesMotion else {
            moved = Dictionary(uniqueKeysWithValues: Slider.allCases.map { ($0, 1) })
            return
        }
        try await SceneClock.pause(1)
        for slider in Slider.allCases {
            withAnimation(Motion.slow.animation) { moved[slider] = 1 }
            try await SceneClock.pause(Motion.slow.seconds + 0.2)
        }
    }
}

/// A slider that counts while it moves.
private struct SliderRow: View, @MainActor Animatable {
    var glyph: Glyph
    var name: String
    var start: Double
    var knob: Double
    /// How much of its way it has gone.
    var part: Double
    var text: (Double) -> String

    var animatableData: AnimatablePair<Double, Double> {
        get { AnimatablePair(knob, part) }
        set { (knob, part) = (newValue.first, newValue.second) }
    }

    private static let width = 255.0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 11) {
                GlyphIcon(glyph, size: 17).foregroundStyle(Color.rollMuted)
                Text(name)
                Spacer(minLength: 0)
                Text(text(part)).monospacedDigit().foregroundStyle(part > 0 ? Color.rollInk : .rollMuted)
            }
            .font(.system(size: 14))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.rollFill2).frame(width: Self.width, height: 3)
                Capsule().fill(Color.rollInk)
                    .frame(width: abs(knob - start) * Self.width, height: 3)
                    .offset(x: min(knob, start) * Self.width)
                Circle().fill(Color.rollInk).frame(width: 15, height: 15).offset(x: knob * Self.width - 7.5)
            }
        }
        .frame(height: 59, alignment: .top)
        .padding(.top, 3)
    }
}
