import RollCore
import SwiftUI

/// The rows of the Crop part: the shapes, turn and flip, the lines and "Auto", and the three sliders that make a photo
/// straight.
struct CropControls: View {
    var model: EditPanelModel

    private var crop: EditRecipe.Crop { model.recipe.crop }

    private var isTall: Bool {
        model.sourceSize.map { crop.shapeOrientation(sourceSize: $0) } == .portrait
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            shapes
            turns
            if let lines = model.drawnLines { LinesHint(count: lines.lines.count) }
            VStack(spacing: 22) {
                slider(.tilt, "Straighten", crop.angle, .angle, set: model.straighten(to:))
                slider(.persv, "Up and down", crop.vertical, set: model.setVertical)
                slider(.persh, "Left and right", crop.horizontal, set: model.setHorizontal)
            }
            .padding(.top, 4)
        }
    }

    private func slider(
        _ glyph: Glyph, _ title: String, _ value: Double, _ number: EditNumber = .signed, set: @escaping (Double) -> Void
    ) -> some View {
        EditSlider(
            glyph: glyph, title: title, value: value, number: number, isSet: value != 0, origin: 0, set: set, reset: { set(0) },
            editing: { $0 ? model.beginCropInteraction(.straightening) : model.endCropInteraction() })
    }

    // MARK: Shapes

    private var shapes: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 4), spacing: 4) {
            ForEach(Self.shapes(for: crop.aspect), id: \.self) { shape($0) }
        }
        .padding(.horizontal, -6)
    }

    /// Original, Free and the presets; an older edit with another shape shows that one too.
    nonisolated static func shapes(for aspect: CropAspect) -> [CropAspect] {
        let shapes = [.original, .free] + CropAspect.presets
        return shapes.contains { $0.isSameShape(as: aspect) } ? shapes : shapes + [aspect]
    }

    private func shape(_ aspect: CropAspect) -> some View {
        let isOn = crop.aspect.isSameShape(as: aspect)
        return ShapeButton(
            title: aspect.shapeTitle(isTall: isOn ? isTall : nil), size: ShapeButton.size(outline(aspect, isOn: isOn)),
            isOn: isOn
        ) { model.pressShape(aspect) }
    }

    /// Width / height of the outline: the chosen shape as the crop is now, another as its words say.
    private func outline(_ aspect: CropAspect, isOn: Bool) -> Double {
        switch aspect {
        case .ratio(let width, let height) where !isOn: return width / height
        case .ratio(let width, let height):
            let long = max(width, height) / min(width, height)
            return isTall ? 1 / long : long
        case .original:
            guard let size = model.sourceSize else { return 1.5 }
            let turned = crop.turnedSize(sourceSize: size)
            return turned.width / max(1, turned.height)
        case .free: return isTall ? 1 / 1.3 : 1.3
        }
    }

    // MARK: Turn, flip, lines

    private var turns: some View {
        HStack(spacing: 8) {
            IconButton(glyph: .rotl, help: "Turn left") { model.rotate(clockwise: false) }
            IconButton(glyph: .rotr, help: "Turn right") { model.rotate(clockwise: true) }
            IconButton(glyph: .flip, help: "Flip left and right") { model.flip() }
            IconButton(glyph: .flipv, help: "Flip up and down") { model.flipUpsideDown() }
            Spacer(minLength: 0)
            IconButton(glyph: .rules, help: "Draw lines that should be straight", isOn: model.isDrawing) {
                if model.isDrawing { model.endDrawing() } else { model.beginDrawing() }
            }
            Button("Auto") { Task { await model.straightenByLines() } }
                .buttonStyle(.roll(.plain))
                .disabled(model.isFindingLines)
                .help("Find the lines in the photo")
        }
        // The icons stand under the edges of the rows, not their round targets.
        .padding(EdgeInsets(top: 0, leading: -4, bottom: 0, trailing: -6))
    }
}

/// What to do while the user draws lines. VoiceOver says it when it changes.
private struct LinesHint: View {
    var count: Int

    private var text: String {
        switch count {
        case 0: "Draw along two edges that should be straight."
        case 1: "Now a second line."
        default: "Move an end, or draw another line."
        }
    }

    var body: some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(Color.rollMuted)
            .fixedSize(horizontal: false, vertical: true)
            .onAppear { AccessibilityNotification.Announcement(text).post() }
            .onChange(of: text) { _, text in AccessibilityNotification.Announcement(text).post() }
    }
}

/// The pale grid icon of the Crop part: ink while it keeps the thirds lines on the photo.
struct ThirdsButton: View {
    var model: EditPanelModel
    @State private var hovering = false

    var body: some View {
        Button { model.keepsThirds.toggle() } label: {
            GlyphIcon(.thirds)
                .foregroundStyle(Color.rollInk)
                .opacity(model.keepsThirds ? 1 : hovering ? 0.6 : 0.3)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(model.keepsThirds ? "Hide the thirds lines" : "Keep the thirds lines")
        .accessibilityLabel("Thirds lines")
        .accessibilityAddTraits(model.keepsThirds ? .isSelected : [])
    }
}

extension CropAspect {
    /// "3:2" as its words are, or the way round that the crop has now.
    func shapeTitle(isTall: Bool? = nil) -> String {
        guard case .ratio(let width, let height) = self, let isTall, width != height, (width > height) == isTall else {
            return title.replacingOccurrences(of: " × ", with: ":")
        }
        return CropAspect.ratio(width: height, height: width).shapeTitle()
    }
}

/// The outline of a shape over its name; ink when it is the one.
private struct ShapeButton: View {
    var title: String
    var size: CGSize
    var isOn: Bool
    var action: () -> Void

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    /// The outline for a width / height, 22 pt on its long side.
    static func size(_ ratio: Double) -> CGSize {
        ratio >= 1 ? CGSize(width: 22, height: 22 / ratio) : CGSize(width: 22 * ratio, height: 22)
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                RoundedRectangle(cornerRadius: 2)
                    .strokeBorder(lineWidth: 1.7)
                    .frame(width: size.width, height: size.height)
                    .frame(height: 24)
                Text(title).font(.system(size: 11.5)).monospacedDigit().lineLimit(1)
            }
            .padding(EdgeInsets(top: 8, leading: 0, bottom: 6, trailing: 0))
            .frame(maxWidth: .infinity)
            .foregroundStyle(isOn ? Color.rollOnInk : .rollMuted)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isOn ? Color.rollInk : hovering && isEnabled ? .rollFill : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
