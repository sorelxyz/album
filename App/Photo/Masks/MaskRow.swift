import RollCore
import SwiftUI

/// All, a square for each mask, and a plus, at the top of the edit list. Under them the four tools, while a mask is made or
/// chosen.
struct MaskRow: View {
    var model: EditPanelModel
    var source: EditPreviewController.SourceState
    var isMacOS27 = MaskPointer.isMacOS27

    /// The photo changes with every step of a slider. The squares wait for the end.
    private static let pause: Duration = .milliseconds(150)
    private static let gap: CGFloat = 2

    private var mask: MaskState { model.mask }
    private var squares: MaskSquares { mask.squares }
    /// There is a photo to draw the areas on.
    private var isReady: Bool { if case .ready = source { true } else { false } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: Self.gap) {
                    tiles
                    plus
                }
                HStack(alignment: .top, spacing: Self.gap) {
                    ScrollViewReader { scroll in
                        ScrollView(.horizontal) { tiles }
                            .scrollIndicators(.never)
                            .onChange(of: mask.selected, initial: true) { _, id in if let id { scroll.scrollTo(id) } }
                    }
                    plus
                }
            }
            // The pictures stand under the edge of the rows, not their ground.
            .padding(.horizontal, -MaskTile.inset)
            if mask.tool != nil || mask.selected != nil { tools }
        }
        .padding(.bottom, 32)
        // Crop mode has the photo, and its own words at the bottom.
        .disabled(model.holdsPhoto)
        .task(id: MaskSquares.Key(model, isReady: isReady)) {
            guard isReady, (try? await Task.sleep(for: Self.pause)) != nil else { return }
            await squares.update(model)
        }
    }

    private var tiles: some View {
        HStack(alignment: .top, spacing: Self.gap) {
            MaskTile(
                title: "All", help: "The whole photo", picture: squares.all, isOn: mask.selected == nil && mask.tool == nil
            ) { model.selectMask(nil) } hover: { _ in }
            ForEach(Array(model.recipe.masks.enumerated()), id: \.element.id) { index, item in
                MaskTile(
                    title: "Mask \(index + 1)", help: "Mask \(index + 1)", picture: squares.pictures[item.id],
                    isOn: mask.selected == item.id, delete: mask.selected == item.id ? { model.deleteMask() } : nil
                ) { model.selectMask(item.id) } hover: { hovers(item.id, $0) }
                    .id(item.id)
            }
        }
    }

    /// The pointer can be on the next square before it leaves the last one.
    private func hovers(_ id: EditMask.ID, _ isOver: Bool) {
        if isOver { mask.shown = id } else if mask.shown == id { mask.shown = nil }
    }

    private var plus: some View {
        IconButton(
            glyph: .plus, help: model.canAddMask ? "New mask" : MaskPointer.full, isOn: model.isMakingMask,
            action: model.pressPlus)
            .disabled(!model.canAddMask)
            .padding(.top, MaskTile.inset + (MaskTile.side - 32) / 2)
            .padding(.leading, 4)
    }

    // MARK: Tools

    private var tools: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                ForEach(MaskTool.allCases, id: \.self) { tool in
                    IconButton(glyph: tool.glyph, help: help(tool), isOn: mask.tool == tool) { model.pressTool(tool) }
                        .disabled(isPale(tool))
                }
            }
            .padding(.leading, -6)
            switch mask.tool {
            case .brush: size
            case .radial: softEdge
            case .click, .linear, nil: EmptyView()
            }
        }
    }

    private func isPale(_ tool: MaskTool) -> Bool { tool == .click && mask.nothingStandsOut }

    func help(_ tool: MaskTool) -> String {
        isPale(tool) ? "Nothing stands out in this photo. \(MaskPointer.findsOnly(isMacOS27: isMacOS27))" : tool.name
    }

    private var size: some View {
        let isPlain = mask.brushSize == MaskState.plainBrush
        return EditSlider(
            glyph: .brush, title: "Size", value: mask.brushSize * 100, number: .brush, isSet: !isPlain,
            origin: MaskState.brushRange.lowerBound * 100, set: { mask.brushSize = $0 / 100 },
            reset: { mask.brushSize = MaskState.plainBrush }, editing: { mask.isSizing = $0 })
            .help("Size ([ and ])")
    }

    private var softEdge: some View {
        let id = mask.selected
        func set(_ softness: Double) {
            // An entry can end after another mask was chosen.
            if mask.selected == id { model.setSoftness(softness) }
        }
        return EditSlider(
            glyph: .radial, title: "Soft edge", value: model.softness * 100, number: .amount,
            isSet: model.softness != MaskState.plainSoftness, origin: 0,
            set: { set($0 / 100) }, reset: { set(MaskState.plainSoftness) },
            editing: { isMoving in
                mask.isShaping = isMoving
                if isMoving { model.beginAdjusting() } else { model.endAdjusting() }
            })
            .id(id)
    }
}

private extension MaskTool {
    var name: String {
        switch self {
        case .click: "Click"
        case .brush: "Brush"
        case .linear: "Linear"
        case .radial: "Radial"
        }
    }

    var glyph: Glyph {
        switch self {
        case .click: .click
        case .brush: .brush
        case .linear: .linear
        case .radial: .radial
        }
    }
}

/// A square over its name; the chosen one is on ink, like the shapes of the Crop part, with a bin at its corner.
private struct MaskTile: View {
    static let side: CGFloat = 40
    static let inset: CGFloat = 6

    var title: String
    var help: String
    var picture: CGImage?
    var isOn: Bool
    /// Nil: there is no bin.
    var delete: (() -> Void)?
    var action: () -> Void
    var hover: (Bool) -> Void

    @State private var hovering = false
    /// The last click that chose it.
    @State private var clicked: TimeInterval?
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button {
            clicked = ProcessInfo.processInfo.systemUptime
            action()
        } label: {
            VStack(spacing: 5) {
                Group {
                    if let picture {
                        Image(decorative: picture, scale: 1).resizable()
                    } else {
                        Rectangle().fill(Color.rollFill2)
                    }
                }
                .frame(width: Self.side, height: Self.side)
                // What is faded is as pale on the ink of the chosen one.
                .background(Color.rollBackground)
                Text(title).font(.system(size: 11.5)).monospacedDigit().lineLimit(1).fixedSize()
                    .frame(width: Self.side)
            }
            .padding(Self.inset)
            .foregroundStyle(isOn ? Color.rollOnInk : .rollMuted)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isOn ? Color.rollInk : hovering && isEnabled ? .rollFill : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityActions { if let delete { Button(MaskBin.words, action: delete) } }
        .overlay(alignment: .topTrailing) {
            if let delete {
                MaskBin {
                    // It came under the pointer with the click that chose the mask: a double-click there deletes nothing.
                    if let clicked, ProcessInfo.processInfo.systemUptime - clicked < NSEvent.doubleClickInterval { return }
                    delete()
                }
            }
        }
        .opacity(isEnabled ? 1 : 0.35)
        .onHover {
            hovering = $0
            hover($0 && isEnabled)
        }
        .onDisappear { hover(false) }
    }
}

/// Deletes the chosen mask. The way back is Undo.
private struct MaskBin: View {
    static let words = "Delete mask"

    var action: () -> Void

    var body: some View {
        Button(action: action) {
            GlyphIcon(.trash, size: 13)
                .foregroundStyle(Color.rollOnInk)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.rollInk))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(Self.words)
        .accessibilityLabel(Self.words)
    }
}
