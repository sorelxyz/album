import CoreGraphics
import Foundation
import RollCore
import RollIngest

/// What the pointer and the keys do with the tool of a mask that is on. It knows points of the canvas and the edit, and no
/// view: `MaskCanvasView` gives it the events and draws what it says.
///
/// - A click makes a mask of the thing under it, or selects the mask that the thing has. ⇧ adds the thing to the selected
///   mask, ⌥ takes it away.
/// - A drag paints, or draws a gradient. It makes a mask, or adds to the selected one; with ⌥ it takes away. The edit gets
///   it when the button goes up: one step.
/// - "Adds" is what the user sees: with "Everything else" on, a stroke makes the outside larger.
@MainActor
final class MaskPointer {
    enum Draft: Equatable {
        case stroke(BrushStroke, adds: Bool)
        /// `index`: the part of the selected mask that a handle changes; nil for a new gradient.
        case edge(EditMask.Shape, adds: Bool, index: Int?)
    }

    /// What the button that is down now does.
    private enum Hold {
        case click(CGPoint, adds: Bool, takesAway: Bool)
        case stroke
        case edge(from: CGPoint)
        case handle(MaskHandle, of: EditMask.Shape, from: CGPoint)
    }

    /// What a click beside the things says. The promise is only for a Mac that can still get macOS 27: there, an Album that was
    /// made without its finder finds the same things as before.
    static func findsOnly(isMacOS27: Bool) -> String {
        isMacOS27 ? "Click finds people, animals and large objects." : "With macOS 27, you can click on anything."
    }
    static let isMacOS27 = if #available(macOS 27, *) { true } else { false }
    static let full = "A photo can have \(EditMask.most) masks"
    /// How near the pointer takes a handle, and the line between two.
    private static let reach = 14.0
    private static let lineReach = 8.0
    /// A new point of a stroke, as a part of the brush: the text of the edit stays short.
    private static let strokeStep = 0.06

    var makeFinder: () -> any ThingFinder = ThingFinders.make
    var isMacOS27 = MaskPointer.isMacOS27
    /// Shows a message.
    var say: ((String) -> Void)?
    /// Something that the canvas draws is another one now.
    var onChange: (() -> Void)?

    private(set) weak var model: EditPanelModel?
    private(set) var places: MaskPlaces?
    private var isEditing = false
    private(set) var draft: Draft?
    private var hold: Hold? {
        didSet { model?.mask.isPressed = hold != nil }
    }
    /// The thing under the pointer, with Click.
    private(set) var hovered: MaskPicture?
    private var things: MaskThings?
    /// The clicks one after the other: each one needs the finder.
    private(set) var clicks: Task<Void, Never>?
    /// How many of `MaskState.choices` are of a click or a drag here, and not of the user in the row or with a key.
    private var ownChoices = 0
    /// The photos whose user read `findsOnly`.
    private var told: Set<Int64> = []

    /// A tool is on: clicks and drags on the photo belong to it.
    var hasMouse: Bool {
        guard let model, isEditing, places != nil else { return false }
        return model.mask.tool != nil && !model.holdsPhoto
    }

    /// - Parameters:
    ///   - photo: where the photo is drawn on the canvas.
    ///   - isEditing: the Edit part is on the screen.
    func use(_ model: EditPanelModel?, photo: CGRect, isEditing: Bool) {
        if model !== self.model {
            // First: the edit of the photo before must know that nothing is pressed any more.
            drop()
            self.model = model
            (things, hovered, ownChoices) = (nil, nil, 0)
        }
        self.isEditing = isEditing
        guard let model else { return places = nil }
        // Crop mode and the lines have the whole photo and the whole panel.
        if model.holdsPhoto { model.mask.leave() }
        // Undo or "Reset" took the mask away.
        if model.mask.selected != nil, model.selectedMask == nil { model.mask.selected = nil }
        let crop = model.previewRecipe.crop
        places = model.sourceSize.flatMap { size in
            photo.isEmpty ? nil : MaskPlaces(photo: photo, crop: crop.enabled ? crop : EditRecipe.Crop(), sourceSize: size)
        }
        if !hasMouse { drop() }
        if hasMouse, model.mask.tool == .click {
            look(model)
        } else {
            leaveThing()
        }
    }

    private func drop() { (draft, hold) = (nil, nil) }

    // MARK: Things

    /// Opens the finder the first time that Click is on.
    private func look(_ model: EditPanelModel) {
        guard things == nil else { return }
        let things = MaskThings(
            finder: makeFinder(), photo: { [weak model] in await model?.picture?(EditRecipe(), MaskThings.longEdge) },
            onNothing: { [weak model] in
                model?.mask.nothingStandsOut = true
                if model?.mask.tool == .click { model?.mask.tool = .brush }
            })
        self.things = things
        Task { [weak self] in
            // Until there is a picture. A finder that failed waits for the next click instead.
            while await things.open() == nil, things.waitsForPicture, self?.things === things {
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    private func leaveThing() {
        things?.follow(nil) { _ in }
        hovered = nil
    }

    /// The pointer without its button; nil when it left the canvas.
    func move(to point: CGPoint?) {
        guard hasMouse, model?.mask.tool == .click, let places, let point, places.photo.contains(point) else {
            guard hovered != nil else { return leaveThing() }
            leaveThing()
            onChange?()
            return
        }
        things?.follow(places.place(at: point)) { [weak self, weak things] thing in
            guard let self, things === self.things, hovered != thing else { return }
            hovered = thing
            onChange?()
        }
    }

    private func select(_ id: EditMask.ID, in mask: MaskState) {
        let before = mask.choices
        mask.selected = id
        ownChoices += mask.choices - before
    }

    private var userChoices: Int { (model?.mask.choices ?? 0) - ownChoices }

    /// - Parameter choices: `userChoices` when the button went up. The user can choose another mask before the finder answers:
    ///   the click was not for that one.
    private func click(at place: CGPoint, adds: Bool, takesAway: Bool, choices: Int) async {
        guard let model, let things, let found = await things.open() else { return }
        let thing = found ? await things.thing(at: place) : nil
        guard model === self.model else { return }
        guard let thing else {
            if !things.finder.findsAnything, told.insert(model.assetID).inserted { say?(Self.findsOnly(isMacOS27: isMacOS27)) }
            return
        }
        let masks = model.recipe.masks
        // Away from the main thread: it reads every picture of the masks.
        let having = await Task.detached(priority: .userInitiated) { MaskThings.masks(masks, with: thing) }.value
        guard model === self.model, hasMouse, model.mask.tool == .click, choices == userChoices else { return }
        if let selected = model.selectedMask, adds || takesAway {
            // The last word about this thing in the mask is the same already.
            guard having[selected.id] != (adds != selected.isInverted) else { return }
            add(.picture(thing), adds: adds)
        } else if takesAway {
            return
        } else if let mask = masks.first(where: { having[$0.id] == true && $0.id == model.mask.selected })
            ?? masks.first(where: { having[$0.id] == true }) {
            select(mask.id, in: model.mask)
        } else {
            make(.picture(thing))
        }
    }

    // MARK: Button

    func press(at point: CGPoint, adds: Bool = false, takesAway: Bool = false) {
        drop()
        guard hasMouse, let model, let places, let tool = model.mask.tool else { return }
        let place = places.place(at: point)
        let canDraw = !takesAway || model.selectedMask != nil
        switch tool {
        case .click:
            if places.photo.contains(point) { hold = .click(point, adds: adds, takesAway: takesAway) }
        case .brush:
            guard canDraw else { return }
            hold = .stroke
            draft = .stroke(BrushStroke(points: [place], size: model.mask.brushSize), adds: !takesAway)
        case .linear, .radial:
            if let (index, handle, shape) = handle(at: point) {
                hold = .handle(handle, of: shape, from: point)
                draft = .edge(shape, adds: true, index: index)
            } else if canDraw {
                hold = .edge(from: point)
                draft = .edge(edge(from: place, to: place), adds: !takesAway, index: nil)
            }
        }
        onChange?()
    }

    func drag(to point: CGPoint) {
        guard let places, let draft, let hold else { return }
        let place = places.place(at: point)
        switch (hold, draft) {
        case (.stroke, .stroke(var stroke, let adds)):
            guard let last = stroke.points.last, places.way(from: last, to: place).length >= stroke.size * Self.strokeStep
            else { return }
            stroke.add(place)
            self.draft = .stroke(stroke, adds: adds)
        case (.edge(let start), .edge(_, let adds, let index)):
            self.draft = .edge(edge(from: places.place(at: start), to: place), adds: adds, index: index)
        case (.handle(let handle, let shape, let start), .edge(_, let adds, let index)):
            // The dot keeps its distance to the pointer, so it does not jump.
            var from = places.place(at: start), to = place
            if case .side = handle, let dot = places.handles(of: shape).first(where: { $0.handle == handle })?.point {
                from = places.place(at: dot)
                to = places.place(at: CGPoint(x: dot.x + point.x - start.x, y: dot.y + point.y - start.y))
            }
            self.draft = .edge(places.moved(shape, handle, from: from, to: to), adds: adds, index: index)
        default: return
        }
        onChange?()
    }

    func release(at point: CGPoint) {
        drag(to: point)
        guard let places, let hold else { return }
        let draft = draft
        drop()
        switch (hold, draft) {
        case (.click(let start, let adds, let takesAway), _):
            guard !Self.isMove(start, point) else { break }
            let place = places.place(at: start), earlier = clicks, choices = userChoices
            clicks = Task { [weak self] in
                await earlier?.value
                await self?.click(at: place, adds: adds, takesAway: takesAway, choices: choices)
            }
        case (.stroke, .stroke(let stroke, let adds)):
            if isOnPhoto(stroke.points, radius: stroke.size / 2) { add(.brush(stroke), adds: adds) }
        case (.edge(let start), .edge(let shape, let adds, _)):
            guard Self.isMove(start, point) else { break }
            if case .radial(let edge) = shape, !isOnPhoto([edge.centre], radius: edge.radiusX) { break }
            add(shape, adds: adds)
        case (.handle(_, _, let start), .edge(let shape, _, let index?)):
            guard Self.isMove(start, point) else { break }
            model?.changeMask { if $0.parts.indices.contains(index) { $0.parts[index].shape = shape } }
        default: break
        }
        onChange?()
    }

    private static func isMove(_ start: CGPoint, _ end: CGPoint) -> Bool {
        hypot(end.x - start.x, end.y - start.y) >= PhotoHold.slop
    }

    /// Something of it is on the part of the photo that is shown. A mask that nobody can see would only be in the way.
    private func isOnPhoto(_ centres: [CGPoint], radius: Double) -> Bool {
        guard let places else { return false }
        let reach = radius * places.longEdge, room = places.photo.insetBy(dx: -reach, dy: -reach)
        return centres.contains { room.contains(places.point(of: $0)) }
    }

    /// The gradient that a drag draws.
    private func edge(from start: CGPoint, to end: CGPoint) -> EditMask.Shape {
        guard let places, let model, model.mask.tool == .radial else { return .linear(LinearEdge(from: start, to: end)) }
        let radius = places.way(from: start, to: end).length
        return .radial(RadialEdge(centre: start, radiusX: radius, radiusY: radius, softness: model.softness))
    }

    private func handle(at point: CGPoint) -> (index: Int, handle: MaskHandle, shape: EditMask.Shape)? {
        guard let places else { return nil }
        var best: (index: Int, handle: MaskHandle, shape: EditMask.Shape)?, distance = Self.reach
        for (index, shape) in edges {
            for (handle, dot) in places.handles(of: shape) {
                let way = hypot(dot.x - point.x, dot.y - point.y)
                if way <= distance { (best, distance) = ((index, handle, shape), way) }
            }
        }
        if best != nil { return best }
        return edges.first { _, shape in
            guard case .linear = shape else { return false }
            let line = places.outline(of: shape)
            return Self.distance(point, line[0], line[1]) <= Self.lineReach
        }.map { ($0.index, .line, $0.shape) }
    }

    private static func distance(_ point: CGPoint, _ start: CGPoint, _ end: CGPoint) -> Double {
        let way = CGVector(dx: end.x - start.x, dy: end.y - start.y), length = way.dx * way.dx + way.dy * way.dy
        guard length > 0 else { return hypot(point.x - start.x, point.y - start.y) }
        let along = min(max(((point.x - start.x) * way.dx + (point.y - start.y) * way.dy) / length, 0), 1)
        return hypot(point.x - start.x - along * way.dx, point.y - start.y - along * way.dy)
    }

    // MARK: The edit

    /// A part for the selected mask, or a new mask.
    private func add(_ shape: EditMask.Shape, adds: Bool) {
        guard model?.selectedMask != nil else { return make(shape) }
        model?.changeMask { $0.parts.append(EditMask.Part(shape, adds: adds != $0.isInverted)) }
    }

    private func make(_ shape: EditMask.Shape) {
        guard let model else { return }
        guard model.canAddMask else {
            say?(Self.full)
            return
        }
        let mask = EditMask(parts: [EditMask.Part(shape)])
        model.change { $0.masks.append(mask) }
        if model.recipe.masks.last?.id == mask.id { select(mask.id, in: model.mask) }
    }

    // MARK: What the canvas shows

    /// The selected mask with the gradient that is drawn now, or the new mask.
    private var draftMask: EditMask? {
        guard case .edge(let shape, let adds, let index) = draft else { return nil }
        guard var mask = model?.selectedMask else { return EditMask(parts: [EditMask.Part(shape)]) }
        if let index, mask.parts.indices.contains(index) {
            mask.parts[index].shape = shape
        } else {
            mask.parts.append(EditMask.Part(shape, adds: adds != mask.isInverted))
        }
        return mask
    }

    /// The mask whose outside is dark now; nil shows the photo as it is. `afterChange`: its area was changed a moment ago.
    func area(afterChange: Bool) -> EditMask? {
        guard let model, isEditing, places != nil, !model.holdsPhoto, !model.showsBefore else { return nil }
        // First, so that the loop of the photo view always follows it.
        let shown = model.mask.shown
        if let draftMask { return draftMask }
        if let shown = model.recipe.masks.first(where: { $0.id == shown }) { return shown }
        if model.mask.isShaping { return model.selectedMask }
        // The user looks at what the slider does to the photo.
        if model.isAdjusting { return nil }
        if afterChange, let selected = model.selectedMask { return selected }
        return hovered.map { EditMask(parts: [EditMask.Part(.picture($0))]) }
    }

    /// The gradients that have their handles on the photo, with their places in the mask.
    var edges: [(index: Int, shape: EditMask.Shape)] {
        guard hasMouse, let tool = model?.mask.tool, tool == .linear || tool == .radial else { return [] }
        return ((draftMask ?? model?.selectedMask)?.parts ?? []).enumerated().compactMap { index, part in
            switch part.shape {
            case .linear, .radial: (index, part.shape)
            case .picture, .brush: nil
            }
        }
    }

    // MARK: Keys

    /// True when the key was for a mask.
    func handle(_ key: PhotoKeyView.Key) -> Bool {
        guard let model, !model.holdsPhoto else { return false }
        let mask = model.mask
        switch key {
        // The next photo would drop the tool, and a stroke that is not done.
        case .left, .right: return hasMouse
        case .escape:
            guard isEditing, mask.tool != nil || mask.selected != nil else { return false }
            drop()
            if mask.tool != nil { mask.tool = nil } else { mask.selected = nil }
        case .returnKey:
            guard isEditing, mask.tool != nil else { return false }
            drop()
            mask.tool = nil
        case .delete:
            // The photo is never meant here. A mask that nobody sees (the photo is alone on the screen) stays too.
            guard mask.tool != nil || model.selectedMask != nil else { return false }
            drop()
            if isEditing { model.deleteMask() }
        case .brush(let larger):
            guard hasMouse, mask.tool == .brush else { return false }
            let size = mask.brushSize * (larger ? 1.2 : 1 / 1.2)
            mask.brushSize = min(max(size, MaskState.brushRange.lowerBound), MaskState.brushRange.upperBound)
        default: return false
        }
        onChange?()
        return true
    }
}
