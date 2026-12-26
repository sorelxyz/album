import CoreGraphics
import Observation
import RollCore

/// How the user points at a part of the photo.
enum MaskTool: CaseIterable, Hashable {
    case click, brush, linear, radial
}

/// The choice in the row of masks. The masks themselves are in the recipe (`EditRecipe.masks`).
@MainActor
@Observable
final class MaskState {
    nonisolated static let brushRange = 0.01...0.5
    static let plainBrush = 0.08
    static let plainSoftness = 0.5

    /// The mask whose tools the panel shows; nil: "All", the whole photo.
    var selected: EditMask.ID? {
        didSet { if selected != oldValue { choices += 1 } }
    }
    /// How many times `selected` changed.
    @ObservationIgnored private(set) var choices = 0
    /// What a click or a drag on the photo does; nil: nothing, the photo zooms and shows Before as always.
    var tool: MaskTool?
    /// The mask whose area the photo shows (the pointer is on its square).
    var shown: EditMask.ID?
    /// The width of the brush, as a part of the photo's long edge.
    var brushSize = MaskState.plainBrush
    /// The edge of the next radial.
    var softness = MaskState.plainSoftness
    /// "Size" moves: the photo shows the brush.
    var isSizing = false
    /// "Soft edge" moves: the photo shows the area, and not only after it.
    var isShaping = false
    /// The button is down on the photo with a tool (`MaskPointer`): a stroke or a gradient is on its way, and no step goes back
    /// under it.
    @ObservationIgnored var isPressed = false
    /// Nobody can click on anything in this photo.
    var nothingStandsOut = false
    /// The pictures of the row. They are here and not in the row, because the row stays when the next photo comes.
    let squares = MaskSquares()

    /// Back to "All": the photo is as without masks.
    func leave() {
        if tool != nil { tool = nil }
        if selected != nil { selected = nil }
        if shown != nil { shown = nil }
    }
}

extension EditPanelModel {
    /// The panel has the row of masks: only the photo view, which sets `picture` of an area.
    var hasMasks: Bool { maskArea != nil }

    var selectedMask: EditMask? { recipe.masks.first { $0.id == mask.selected } }

    var canAddMask: Bool { recipe.masks.count < EditMask.most }

    /// Changes the selected mask as one step; nothing without one.
    func changeMask(_ body: (inout EditMask) -> Void) {
        change { recipe in
            guard let index = recipe.masks.firstIndex(where: { $0.id == mask.selected }) else { return }
            body(&recipe.masks[index])
        }
    }

    /// The tools are on and there is no mask yet: the next click or drag makes one.
    var isMakingMask: Bool { mask.tool != nil && mask.selected == nil }

    func pressPlus() {
        guard canAddMask, !isMakingMask else { return mask.leave() }
        mask.selected = nil
        mask.tool = mask.nothingStandsOut ? .brush : .click
    }

    /// The tool that is on already goes away.
    func pressTool(_ tool: MaskTool) { mask.tool = mask.tool == tool ? nil : tool }

    /// A square; nil is "All". A gradient has its handles at once. For the others no tool is on, so that nobody paints by
    /// accident.
    func selectMask(_ id: EditMask.ID?) {
        mask.selected = id
        mask.tool = selectedMask?.parts.reversed().lazy.compactMap {
            switch $0.shape {
            case .linear: MaskTool.linear
            case .radial: .radial
            case .picture, .brush: nil
            }
        }.first
    }

    func deleteMask() {
        guard let id = selectedMask?.id else { return }
        change { $0.masks.removeAll { $0.id == id } }
        tookAwayAt = .now
        mask.selected = nil
        mask.shown = nil
    }

    /// Its tools are at zero again. Its area stays.
    func resetMask() {
        changeMask { mask in
            var plain = EditMask(id: mask.id, parts: mask.parts)
            plain.isInverted = mask.isInverted
            mask = plain
        }
    }

    /// The softness of the radials in the selected mask, or of the next one.
    var softness: Double {
        selectedMask?.parts.reversed().lazy.compactMap { part in
            if case .radial(let edge) = part.shape { edge.softness } else { nil }
        }.first ?? mask.softness
    }

    func setSoftness(_ softness: Double) {
        mask.softness = softness
        changeMask { mask in
            for index in mask.parts.indices {
                guard case .radial(var edge) = mask.parts[index].shape else { continue }
                edge.softness = softness
                mask.parts[index].shape = .radial(edge)
            }
        }
    }
}
