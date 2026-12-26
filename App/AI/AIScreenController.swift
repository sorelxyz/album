import AppKit
import RollCore

/// What the black screen needs from the photo page under it.
@MainActor
protocol AIPage: AnyObject {
    /// The shown photo; nil for a video, and before the photo is there.
    var aiPhotoID: Int64? { get }
    /// What the page is on, also while it still loads.
    var aiAssetID: Int64 { get }
    /// False in crop mode: the photo has the mouse there.
    var aiCanOpen: Bool { get }
    /// Edit is open: the box is under the photo.
    var aiShowsBox: Bool { get }
    /// The box is there and the photo has an edit: the button for the original is beside it.
    var aiShowsHold: Bool { get }
    /// The photo shows without its edit now.
    var aiShowsOriginal: Bool { get }
    /// The area of the photo and the photo in it, in the page (y down). The photo is larger than its area in a zoom.
    var aiStage: CGRect { get }
    var aiPhotoFrame: CGRect { get }
    var aiPicture: CGImage? { get }
    /// The whole photo in pixels.
    var aiPictureSize: CGSize { get }
    var aiPanelIsOpen: Bool { get }
    /// The panel moves away with this layer.
    var aiPanelLayer: CALayer? { get }

    /// The user leaves the page: modes end, and the edit is saved.
    func aiWillOpen() -> Task<Void, Never>?
    /// The button beside the box is down (true), then up.
    func aiShowOriginal(_ isShown: Bool)
    func aiShowPhoto(_ isShown: Bool)
    /// The bar and the panel.
    func aiShowControls(_ isShown: Bool)
    /// Another photo of the same family, or the same one again.
    func aiGo(to assetID: Int64)
    func aiTakeKeyboard()
    /// The page shows this photo, as sharp as it can be here.
    func aiShows(_ assetID: Int64) -> Bool
}

/// The black AI screen over the photo page, and the box under the photo that opens it.
///
/// The way in and the way out are one movement (`AIMotion`): the box, the photo, the panel and the black go from their
/// places on one screen to those on the other. The page keeps its own views; the photo on the black screen takes the
/// place of the page's photo at the start, and gives it back at the end, at the same place and with the same picture.
@MainActor
final class AIScreenController {
    enum Phase { case page, opening, black, closing }

    private let environment: AppEnvironment
    private weak var page: (any AIPage)?
    private(set) var phase = Phase.page
    private(set) var session: AISession?
    private(set) var view: AIScreenView!
    private var canvas: AICanvasView { view.canvas }
    private var box: AIBoxView { view.box }

    /// The photo that the page shows, as far as this screen knows.
    private var pageID: Int64?
    /// The movement that runs now; the end of an older one does nothing.
    private var movement = 0
    private var hadRow = false
    private var placedSize = CGSize.zero
    /// Where the box is, or goes to, while the page shows.
    private var placedPage: AIMotion.Frame?
    private var loop: ObservationLoop?
    private var monitor: Any?
    private var handOver: Task<Void, Never>?
    private var devMotion: Double?
    var reducesMotion: () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    // Pictures
    let sharp = EditPreviewController()
    /// The picture that `sharp` has open.
    private var sharpID: Int64?
    private var pictures: [Int64: CGImage] = [:]
    private var pictureTask: Task<Void, Never>?
    /// The picture on the screen; an answer waits until its picture is loaded.
    private var visibleID: Int64?
    private var longEdges: [Int64: Int] = [:]
    private var recipes: [Int64: EditRecipe] = [:]
    private var recipeTask: Task<Void, Never>?

    var isOpen: Bool { phase == .opening || phase == .black }

    init(environment: AppEnvironment, page: any AIPage) {
        self.environment = environment
        self.page = page
        view = AIScreenView { [weak self] in self?.close() }
        view.onLayout = { [weak self] in
            // A layout in the middle of the movement that changes nothing must not end it.
            guard let self, view.bounds.size != placedSize else { return }
            placeStill()
        }
        view.onAppearance = { [weak self] in
            self?.box.appearanceChanged()
            self?.view.hold.appearanceChanged()
        }
        view.hold.onHold = { [weak self] in self?.page?.aiShowOriginal($0) }
        box.onOpen = { [weak self] in self?.open() }
        box.send.action = { [weak self] in self?.pressSend() }
        canvas.onStroke = { [weak self] in self?.paint($0) }
        sharp.onImage = { [weak self] image, _ in self?.sharpPictureIsHere(image) }
        // As on the photo page: a mark while the original comes, and a sentence when it does not.
        sharp.onOriginal = { [weak self] original in
            self?.view.isGettingOriginal = original == .coming
            if case .failed(_, let reason) = original { self?.environment.toasts.show(reason) }
        }
        fieldDelegate.changed = { [weak self] text in
            self?.session?.text = text
            self?.box.textChanged()
        }
        box.field.delegate = fieldDelegate
    }

    private let fieldDelegate = FieldDelegate()

    private final class FieldDelegate: NSObject, NSTextFieldDelegate {
        var changed: ((String) -> Void)?

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            changed?(field.stringValue)
        }
    }

    // MARK: - The page

    /// The page shows something else, or its panel opened or closed. `moves`: the user did that, and the box goes with the
    /// panel and the photo.
    func pageChanged(moves: Bool = false) {
        guard let page else { return }
        if isOpen, let id = page.aiPhotoID, id != pageID, let session {
            pageID = id
            if session.picture(id) != nil { session.show(id) } else { leave() }
        }
        if phase == .page {
            placeOnPage(moves: moves)
            environment.shell.messagePlace = page.aiShowsBox ? .aboveBox : .bottom
            applyDevState()
        }
    }

    private func placeOnPage(moves: Bool) {
        guard let page else { return }
        view.hold.isOn = page.aiShowsOriginal
        let frame = pageFrame(), last = placedPage
        // Something else on the page changed: the box stays in its place, or on its way.
        let boxStays = frame.box == last?.box && frame.boxOpacity == last?.boxOpacity, sizeStays = view.bounds.size == placedSize
        if boxStays, sizeStays, frame.hold == last?.hold { return }
        guard last != nil, sizeStays, !reducesMotion() else { return placeStill() }
        placedPage = frame
        if moves {
            LayerMotion.run(view.pageParts, .move) { view.placeOnPage(frame) }
        } else if boxStays {
            LayerMotion.run(view.holdParts, frame.hold > 0 ? .appear : .vanish) { view.placeOnPage(frame) }
        } else {
            placeStill()
        }
    }

    private func pageFrame() -> AIMotion.Frame {
        guard let page else { return blackFrame() }
        let window = view.bounds.size
        let width = window.width - (page.aiPanelIsOpen ? Theme.panelWidth : 0)
        return AIMotion.Frame(
            stage: page.aiStage, photo: page.aiPhotoFrame, box: AIScreenLayout.box(in: CGSize(width: width, height: window.height)),
            boxOpacity: page.aiShowsBox ? 1 : 0, hold: page.aiShowsHold ? 1 : 0, close: AIScreenLayout.lastIcon(barWidth: width),
            panelOffset: 0, black: 0, tint: 0, late: 0)
    }

    private func blackFrame() -> AIMotion.Frame {
        let layout = AIScreenLayout(window: view.bounds.size)
        let stage = layout.photoArea(hasRow: session?.hasRow ?? false)
        canvas.zoom.setViewSize(stage.size)
        return AIMotion.Frame(
            stage: stage, photo: canvas.zoom.imageFrame.offsetBy(dx: stage.minX, dy: stage.minY), box: layout.box,
            close: layout.close, panelOffset: page?.aiPanelIsOpen == true ? Theme.panelWidth : 0, black: 1, tint: 1, late: 1)
    }

    // MARK: - The movement

    private func place(_ frame: AIMotion.Frame) {
        view.place(frame)
        page?.aiPanelLayer?.setValue(frame.panelOffset, forKeyPath: "transform.translation.x")
    }

    private var parts: [LayerMotion.Part] {
        view.parts + (page?.aiPanelLayer.map { [LayerMotion.Part($0, "transform.translation.x")] } ?? [])
    }

    /// Everything is in its place without a movement: the window has another size, or a picture another shape.
    private func placeStill() {
        guard view.bounds.width > 0 else { return }
        placedSize = view.bounds.size
        LayerMotion.stop(parts)
        LayerMotion.still {
            switch phase {
            case .page, .closing:
                let frame = pageFrame()
                placedPage = frame
                place(frame)
            case .opening, .black: place(devMotion.map(frozenFrame) ?? blackFrame())
            }
        }
    }

    private func frozenFrame(_ time: Double) -> AIMotion.Frame {
        pageFrame().toward(blackFrame(), at: time)
    }

    private func move(to frame: AIMotion.Frame, then done: @escaping @MainActor () -> Void) {
        movement += 1
        let this = movement
        let end: @MainActor () -> Void = { [weak self] in
            guard let self, movement == this else { return }
            done()
        }
        if reducesMotion() {
            // Nothing moves: the whole page fades from the one screen to the other.
            let fade = CATransition()
            fade.type = .fade
            fade.duration = AIMotion.fadeDuration
            view.superview?.layer?.add(fade, forKey: "ai")
            LayerMotion.stop(parts)
            LayerMotion.still { place(frame) }
            Task {
                try? await Task.sleep(for: .seconds(AIMotion.fadeDuration))
                end()
            }
        } else {
            let isBack = frame.black == 0
            LayerMotion.run(
                parts, duration: AIMotion.duration * DevLaunchOptions.aiSlowness,
                timing: { pace in
                    let curve = pace == .tint ? AIMotion.tint : AIMotion.curve
                    let span = pace == .late ? AIMotion.late : 0...1
                    return isBack
                        ? .init(curve: curve.reversed.timing, span: (1 - span.upperBound)...(1 - span.lowerBound))
                        : .init(curve: curve.timing, span: span)
                }, change: { place(frame) }, done: end)
        }
    }

    // MARK: Opening

    /// A click on the box, or A.
    func open() {
        guard !isOpen, let page, page.aiCanOpen, let id = page.aiPhotoID, let picture = page.aiPicture else { return }
        guard let session = environment.ai.open(assetID: id, editIsSaved: page.aiWillOpen()) else { return }
        handOver?.cancel()
        let wasClosing = phase == .closing
        self.session = session
        pageID = id
        hadRow = session.hasRow
        pictures = [id: picture]
        recipes = [:]
        visibleID = id
        view.window?.layoutIfNeeded()
        if !wasClosing {
            // The photo of this screen lies exactly over the one of the page, with the same picture.
            canvas.show(picture, size: page.aiPictureSize)
            canvas.zoom.fit()
            placeStill()
            canvas.showsPhoto = true
            page.aiShowPhoto(false)
        } else {
            canvas.zoom.fit()
        }
        phase = .opening
        view.isActive = true
        view.show(session, loader: environment.thumbnails)
        environment.shell.messagePlace = .top
        box.write(session.text)
        box.becomeField(true)
        watchKeys()
        takeKeyboard()
        Task { await session.lookForKey() }
        loop = ObservationLoop { [weak self] in self?.sessionChanged() }
        if let devMotion {
            LayerMotion.still { place(frozenFrame(devMotion)) }
            return
        }
        move(to: blackFrame()) { [weak self] in self?.opened() }
    }

    private func opened() {
        phase = .black
        page?.aiShowControls(false)
        dressWindow(black: true)
        makeSharp()
        loadPictures()
    }

    /// The window draws a line at its edge, and its buttons, for a light or a dark window. The page keeps its colours.
    private func dressWindow(black: Bool) {
        guard let window = view.window, let content = window.contentView else { return }
        content.appearance = black ? content.effectiveAppearance : nil
        window.appearance = black ? NSAppearance(named: .darkAqua) : nil
    }

    // MARK: Closing

    /// The close icon, or Esc: the same movement back. The page shows the picture that was shown last.
    func close() {
        guard isOpen, let session, let page else { return }
        let id = session.shownID
        session.peekID = nil
        session.holdsOriginal = false
        showPicture(of: id)
        endSession()
        phase = .closing
        dressWindow(black: false)
        if id != page.aiPhotoID { page.aiGo(to: id) }
        pageID = id
        page.aiShowControls(true)
        environment.shell.messagePlace = page.aiShowsBox ? .aboveBox : .bottom
        page.aiTakeKeyboard()
        var frame = pageFrame()
        if !page.aiShows(id) {
            // The page still loads the picture: it will fill its area.
            frame.photo = AIScreenLayout.fit(canvas.zoom.contentSize, in: frame.stage)
        }
        box.show(.first, fades: AIMotion.duration)
        move(to: frame) { [weak self] in self?.closed(id) }
    }

    /// The page's own photo takes the place back, as soon as it has the picture.
    private func closed(_ id: Int64) {
        handOver?.cancel()
        handOver = Task { [weak self] in
            for _ in 0..<60 {
                guard let self, let page = self.page, !page.aiShows(id), page.aiAssetID == id else { break }
                try? await Task.sleep(for: .milliseconds(16))
                if Task.isCancelled { return }
            }
            guard let self, phase == .closing else { return }
            showPage()
        }
    }

    private func showPage() {
        phase = .page
        box.clear()
        view.show(nil, loader: environment.thumbnails)
        page?.aiShowPhoto(true)
        canvas.showsPhoto = false
        LayerMotion.still { canvas.show(nil, size: nil) }
        pictures = [:]
        visibleID = nil
        placeStill()
    }

    /// The page goes away, or shows a photo of another family: no movement.
    func leave() {
        guard phase != .page else { return }
        movement += 1
        handOver?.cancel()
        if isOpen { endSession() }
        dressWindow(black: false)
        page?.aiShowControls(true)
        box.show(.first)
        showPage()
        environment.shell.messagePlace = page?.aiShowsBox == true ? .aboveBox : .bottom
    }

    /// The view left the window.
    func viewLeft() {
        leave()
        environment.shell.messagePlace = .bottom
    }

    private func endSession() {
        loop?.cancel()
        loop = nil
        pictureTask?.cancel()
        recipeTask?.cancel()
        closeSharp()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        view.isActive = false
        canvas.canPaint = false
        canvas.isWorking = false
        canvas.showsTag = false
        canvas.show(MaskPainting(aspect: 1), visible: false)
        box.send.show(.quiet)
        box.field.isLocked = false
        box.becomeField(false)
        if let session { environment.ai.close(session) }
        session = nil
    }

    // MARK: - The session

    /// Runs after every change of the session.
    private func sessionChanged() {
        guard let session, isOpen else { return }
        let isWorking = session.isWorking
        box.write(session.text)
        box.field.isLocked = isWorking
        box.send.show(isWorking ? .stop : session.canSend ? .send : .quiet)
        box.show(session.question, fades: phase == .black ? 0.15 : AIMotion.duration)
        box.textChanged()
        box.showExtras(
            session.question == .needsKey ? AIBoxExtras(content: .settings) { [weak self] in self?.openSettings() }
                : !session.mask.isEmpty && !isWorking ? AIBoxExtras(content: .clear) { [weak session] in session?.clearMask() }
                : AIBoxExtras())
        canvas.isWorking = isWorking && !session.isPeeking
        canvas.show(session.mask, visible: !session.isPeeking)
        canvas.canPaint = session.canPaint
        canvas.showsTag = session.showsOriginalTag
        canvas.setAccessibilityLabel(name(of: session.visibleID))
        if session.visibleID != visibleID { showPicture(of: session.visibleID) }
        if session.hasRow != hadRow {
            hadRow = session.hasRow
            // The photo makes room for the row, once.
            if phase == .black { move(to: blackFrame()) { [weak self] in self?.makeSharp() } }
            if phase == .opening, devMotion == nil { move(to: blackFrame()) { [weak self] in self?.opened() } }
        }
        say(session.state)
    }

    private var said = AISession.State.resting

    /// For VoiceOver.
    private func say(_ state: AISession.State) {
        guard state != said else { return }
        let was = said
        said = state
        switch state {
        case .working: announce("The AI works")
        case .failed(let text): announce(text)
        case .resting: if was == .working, let session { announce(name(of: session.shownID)) }
        }
    }

    private func announce(_ text: String) {
        NSAccessibility.post(element: view as Any, notification: .announcementRequested, userInfo: [
            .announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    private func name(of id: Int64) -> String {
        guard let session, let index = session.pictures.firstIndex(where: { $0.id == id }) else { return "Photo" }
        let first = session.pictures.first?.prompt == nil ? 0 : 1
        return FamilyRow.Picture.name(index + first, prompt: session.pictures[index].prompt)
    }

    private func pressSend() {
        guard let session else { return }
        if session.isWorking { session.stop() } else { session.send() }
    }

    private func openSettings() {
        leave()
        environment.shell.opensAISettings = true
        environment.route = .settings
    }

    // MARK: - Pictures

    /// Shows a picture of the family: what is in memory at once, else as soon as it is loaded. Until then the last one
    /// stays, so there is never nothing.
    private func showPicture(of id: Int64) {
        guard let session, let picture = session.picture(id) else { return }
        pictureTask?.cancel()
        let loader = environment.thumbnails, hash = picture.contentHash
        if let image = pictures[id] ?? loader.cachedImage(hash: hash, tier: 2560) {
            put(image, of: id)
            return
        }
        if let small = loader.cachedImage(hash: hash, tier: 512), session.isPeeking { put(small, of: id) }
        pictureTask = Task { [weak self] in
            let image = await loader.image(hash: hash, tier: 2560)
            guard let self, !Task.isCancelled, let image, self.session?.visibleID == id else { return }
            put(image, of: id)
        }
    }

    private func put(_ image: CGImage, of id: Int64) {
        // The answer of the AI comes softly over its start picture; a look at another picture is at once.
        let isAnswer = phase == .black && visibleID != id && !reducesMotion() && session?.isPeeking == false && said == .working
        visibleID = id
        let old = canvas.zoom
        canvas.show(image, size: size(of: image, id: id), fades: isAnswer)
        if canvas.zoom != old, phase == .black { placeStill() }
        if phase == .black { makeSharp() }
    }

    /// The whole picture in pixels, for the zoom.
    private func size(of image: CGImage, id: Int64) -> CGSize {
        if longEdges[id] == nil, let asset = try? environment.catalog.asset(id: id) {
            longEdges[id] = max(asset.pixelWidth ?? 0, asset.pixelHeight ?? 0)
        }
        return EditPreviewController.contentSize(for: nil, source: .loading, image: image, longEdge: longEdges[id] ?? 0) ?? .zero
    }

    /// The other pictures of the row, so that a look at them is at once.
    private func loadPictures() {
        guard let session else { return }
        environment.thumbnails.prefetch(hashes: session.pictures.suffix(8).map(\.contentHash), tier: 2560)
    }

    /// Makes the shown picture as sharp as the screen, from its file: for a large window and for a zoom.
    private func makeSharp() {
        guard phase == .black, let session, !session.isPeeking, visibleID == session.shownID else { return }
        let id = session.shownID, engine = environment.engine
        // Nobody needs the original of the picture before.
        if let sharpID, sharpID != id { closeSharp() }
        let zoom = canvas.zoom
        let edge = zoom.isFit ? zoom.fitLongEdgePixels : zoom.sharpLongEdgePixels
        // The picture is sharp enough. Only an original that is still asked for has to know that nobody needs it any more.
        if let image = canvas.picture, max(image.width, image.height) >= edge, sharpID != id || !sharp.isGettingOriginal { return }
        guard let recipe = recipes[id] else {
            recipeTask?.cancel()
            recipeTask = Task { [weak self] in
                let recipe = (try? await engine.edit(assetID: id)) ?? nil
                guard let self, !Task.isCancelled else { return }
                recipes[id] = recipe ?? EditRecipe()
                makeSharp()
            }
            return
        }
        sharpID = id
        sharp.open(assetID: id, engine: engine)
        // In steps, so that a small change of the window makes no new picture.
        sharp.request(EditPreviewController.Request(
            recipe: recipe, maxPixel: Int((Double(edge) / 64).rounded(.up)) * 64, isZoomed: !zoom.isFit))
    }

    private func closeSharp() {
        sharp.close()
        sharpID = nil
        view.isGettingOriginal = false
    }

    private func sharpPictureIsHere(_ image: CGImage) {
        guard phase == .black, let session, !session.isPeeking, visibleID == session.shownID else { return }
        if let old = canvas.picture, old.width > image.width { return }
        // Another shape is a picture that changed meanwhile.
        if let old = canvas.picture, abs(Double(old.width) / Double(old.height) - Double(image.width) / Double(image.height)) > 0.01 {
            return
        }
        canvas.show(image, size: nil)
        if canvas.zoom.isFit { pictures[session.shownID] = image }
    }

    // MARK: - Painting, zoom and keys

    private func paint(_ stroke: AICanvasView.Stroke) {
        switch stroke {
        case .begin(let point, let brush, let erases): session?.beginStroke(at: point, brush: brush, erases: erases)
        case .move(let point): session?.moveStroke(to: point)
        case .end: session?.endStroke()
        }
    }

    private func zoom(_ change: (inout PhotoZoom) -> Void) {
        guard phase == .black else { return }
        let old = canvas.zoom
        change(&canvas.zoom)
        guard canvas.zoom != old else { return }
        placeStill()
        makeSharp()
    }

    private func takeKeyboard() {
        guard let window = view.window else { return }
        if session?.hasKey == false {
            window.makeFirstResponder(view)
        } else if box.field.editor == nil {
            window.makeFirstResponder(box.field)
            box.moveCaretToEnd()
        }
    }

    private func watchKeys() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp, .flagsChanged, .magnify, .smartMagnify, .scrollWheel]
        ) { [weak self] event in
            let used = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return used ? nil : event
        }
    }

    /// True when the event was used.
    func handle(_ event: NSEvent) -> Bool {
        guard isOpen, let session, let window = view.window, event.window === window, window.attachedSheet == nil
        else { return false }
        switch event.type {
        case .keyDown: return keyDown(event, session)
        case .keyUp:
            guard event.charactersIgnoringModifiers == "\\", session.holdsOriginal else { return false }
            session.holdsOriginal = false
            return true
        case .flagsChanged:
            canvas.setErases(event.modifierFlags.contains(.option))
            return false
        default: return gesture(event)
        }
    }

    private func keyDown(_ event: NSEvent, _ session: AISession) -> Bool {
        // An input method still makes a word: Return and Esc are its keys.
        if box.field.editor?.hasMarkedText() == true { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control])
        let characters = event.charactersIgnoringModifiers
        if modifiers == .command {
            let centre = CGPoint(x: canvas.stage.width / 2, y: canvas.stage.height / 2)
            switch characters {
            case "z": return takeBack(session)
            case "+", "=": zoom { $0.zoom(by: 1.5, around: centre) }
            case "-", "_": zoom { $0.zoom(by: 1 / 1.5, around: centre) }
            case "0": zoom { $0.fit() }
            default: return false
            }
            return true
        }
        guard !modifiers.contains(.command), !modifiers.contains(.control) else { return false }
        let isTyping = view.window?.firstResponder is NSText
        switch event.keyCode {
        case 53:
            close()
            return true
        case 36, 76:
            // A button of the row can have the keyboard.
            guard isTyping else { return false }
            session.send()
            return true
        case 123, 124:
            guard session.text.isEmpty, modifiers.isEmpty else { return false }
            session.step(event.keyCode == 123 ? -1 : 1)
            return true
        default: break
        }
        // These are letters for a question too: they work with the pointer on the photo, or without the field.
        if canvas.isPointerOnPhoto || !isTyping {
            switch characters {
            case "[": canvas.brush /= 1.2
            case "]": canvas.brush *= 1.2
            case "\\": if !event.isARepeat { session.holdsOriginal = true }
            default: return typed(isTyping)
            }
            return true
        }
        return typed(isTyping)
    }

    /// Letters always go into the box.
    private func typed(_ isTyping: Bool) -> Bool {
        let responder = view.window?.firstResponder
        if !isTyping, responder === view || responder === view.window { takeKeyboard() }
        return false
    }

    /// ⌘Z: the last stroke, the AI edit that was deleted, or else the typing.
    private func takeBack(_ session: AISession) -> Bool {
        switch session.lastChange {
        case .stroke where session.mask.canUndo && !session.isWorking:
            session.undoStroke()
            return true
        case .trash: return environment.toasts.undo()
        default: return false
        }
    }

    private func gesture(_ event: NSEvent) -> Bool {
        let point = canvas.convert(event.locationInWindow, from: nil)
        guard canvas.stage.contains(point) else { return false }
        let place = CGPoint(x: point.x - canvas.stage.minX, y: point.y - canvas.stage.minY)
        switch event.type {
        case .magnify: zoom { $0.zoom(by: 1 + event.magnification, around: place) }
        case .smartMagnify: zoom { $0.toggle(at: place) }
        case .scrollWheel:
            // A mouse wheel counts lines, a trackpad points.
            let unit: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
            if !canvas.zoom.isFit {
                zoom { $0.pan(by: CGSize(width: event.scrollingDeltaX * unit, height: event.scrollingDeltaY * unit)) }
            } else if event.momentumPhase.isEmpty {
                // Up is larger, whichever way the page scrolls.
                let up = (event.isDirectionInvertedFromDevice ? -1 : 1) * event.scrollingDeltaY * unit
                canvas.brush *= exp(up * 0.006)
            }
        default: return false
        }
        return true
    }

    // MARK: - Pictures for the developer

    private var didDevState = false

    private func applyDevState() {
        guard !didDevState, let state = DevLaunchOptions.aiState, let page, page.aiCanOpen, page.aiPicture != nil else { return }
        didDevState = true
        devMotion = DevLaunchOptions.aiMotion
        Task {
            try? await Task.sleep(for: .milliseconds(1_200))
            open()
            guard let session else { return }
            try? await Task.sleep(for: .milliseconds(700))
            DevLaunchOptions.apply(to: session)
            if state == .painted { canvas.movePointer(to: CGPoint(x: canvas.photoFrame.midX * 1.4, y: canvas.photoFrame.midY)) }
            if DevLaunchOptions.aiLeaves {
                try? await Task.sleep(for: .seconds(0.8 + AIMotion.duration * DevLaunchOptions.aiSlowness))
                close()
            }
        }
    }
}
