import AppKit
import RollCore
import RollEngine
import SwiftUI

/// The one-by-one view of the import review: the photo on the plain background and the two piles in the bottom
/// corners. A photo goes on a pile with its key, with a click on the pile, or thrown with the mouse. ← → and a
/// two-finger swipe only look around.
///
/// The panel beside it (`ImportSidePanel`) has the editor (`ImportPhotoEditor`) and the details of the card file. A
/// video has only details. A photo zooms with the trackpad (`ZoomPhotoView`). A double-click shows it alone over the full
/// screen (`FullScreen`); there the user only looks around. While the picker of the mixer is on, a click on the photo picks
/// (`PickerView`).
final class OneByOneView: NSView {
    /// The bar of a playing video, above the bottom of the picture.
    static let videoBarInset: CGFloat = 14

    private let selection: ImportSelection
    private let state: ImportReviewState
    private let thumbnails: ReviewThumbnails
    private let card: CardSummary?
    private let editor: ImportPhotoEditor
    private let shown = OneByOneState()
    private let imageView = ZoomPhotoView()
    private let cropOverlay = CropOverlayView()
    private let marks = PhotoMarksView()
    private let picker = PickerView()
    private let flight = FlightView()
    /// The video of the current file, played from the card; it has no item for a photo.
    let video = VideoPlayback()

    /// The double-click goes there.
    weak var fullScreen: FullScreen?
    /// The photo is alone on black: no piles, and nobody throws it.
    var isAlone = false {
        didSet {
            guard isAlone != oldValue else { return }
            dropGrab()
            imageView.alphaValue = 1
            imageView.isAlone = isAlone
            pilesHost?.isHidden = isAlone
            layer?.backgroundColor = isAlone ? .black : nil
            place()
            updateMarks()
        }
    }

    private var pilesHost: NSView?
    /// The leading, trailing and bottom sides of the photo.
    private var imageSides: [NSLayoutConstraint] = []
    private var pilesHeight: NSLayoutConstraint?
    private var loops: [ObservationLoop] = []
    private var loadTask: Task<Void, Never>?
    private var loadedID: String?
    private var swipe = SwipeSteps()
    private var grab: Grab?

    /// The mouse holds the photo.
    private struct Grab {
        var start: CGPoint
        /// The photo that the user took.
        var id: String
        var thrown = PhotoThrow(offset: .zero)
        /// The copy that follows the pointer, once this is a drag and not a click.
        var copy: CALayer?
    }

    init(
        selection: ImportSelection, state: ImportReviewState, thumbnails: ReviewThumbnails, card: CardSummary?,
        editor: ImportPhotoEditor, importNow: @escaping () -> Void, done: @escaping () -> Void
    ) {
        self.editor = editor
        self.selection = selection
        self.state = state
        self.thumbnails = thumbnails
        self.card = card
        super.init(frame: .zero)
        wantsLayer = true
        build(importNow: importNow, done: done)
        observe()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    private func build(importNow: @escaping () -> Void, done: @escaping () -> Void) {
        let video = video
        let selection = selection
        let overlay = PhotoOverlayHost(rootView: PhotoOverlay(
            selection: selection, state: state, shown: shown, video: video, importNow: importNow, done: done))
        // On a poster the mouse is free to throw; `mouseUp` plays the video.
        overlay.takesClicks = { selection.isAtEnd || (video.item != nil && video.phase != .poster) }
        let piles = NSHostingView(rootView: PilesHost(
            selection: selection, shown: shown, thumbnails: thumbnails) { [weak self] in self?.decide($0) })
        for host in [overlay, piles] as [NSView & HostSizing] {
            host.sizingOptions = []
            host.safeAreaRegions = []
        }
        cropOverlay.isHidden = true
        cropOverlay.onDone = { [weak self] in self?.editor.model?.applyCrop() }
        imageView.setAccessibilityElement(true)
        imageView.setAccessibilityRole(.image)

        marks.isHidden = true
        // A throw starts with the same press.
        imageView.moveEndsHold = true
        imageView.canHold = { [weak self] in
            guard let self, let model = editor.model, case .ready = editor.source, video.item == nil else { return false }
            return model.activePicker == nil && model.hasBefore(keepsCrop: isZoomed)
        }
        imageView.onHold = { [weak self] isDown in
            guard let self else { return }
            editor.hold(isDown, keepsCrop: isZoomed)
        }

        imageView.isControl = { [weak self] point in
            guard let self, video.item != nil else { return false }
            return VideoStage.barStrip(
                in: imageView.bounds.size, posterSize: shown.image?.size, barInset: Self.videoBarInset).contains(point.y)
        }
        imageView.canDoubleClick = { [weak self] in
            guard let self else { return false }
            return selection.current != nil && !state.starting && editor.model?.holdsPhoto != true
                && editor.model?.activePicker == nil
        }
        picker.onPick = { [weak self] place in
            guard let model = self?.editor.model else { return }
            Task { await model.pick(at: place) }
        }
        imageView.onDoubleClick = { [weak self] in
            guard let self else { return }
            // The first click paused the video. It plays on.
            if video.phase == .paused { video.toggle() }
            fullScreen?.doubleClick()
        }
        pilesHost = piles

        for view in [imageView, overlay, piles, cropOverlay, marks, picker, flight] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        VideoHostView.install(video, over: imageView)

        imageSides = [
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            trailingAnchor.constraint(equalTo: imageView.trailingAnchor),
            bottomAnchor.constraint(equalTo: imageView.bottomAnchor),
        ]
        let pilesHeight = piles.heightAnchor.constraint(equalToConstant: 0)
        self.pilesHeight = pilesHeight
        NSLayoutConstraint.activate(imageSides + [
            imageView.topAnchor.constraint(equalTo: topAnchor),
            piles.leadingAnchor.constraint(equalTo: leadingAnchor),
            piles.bottomAnchor.constraint(equalTo: bottomAnchor),
            piles.trailingAnchor.constraint(equalTo: trailingAnchor),
            pilesHeight,
            flight.leadingAnchor.constraint(equalTo: leadingAnchor),
            flight.trailingAnchor.constraint(equalTo: trailingAnchor),
            flight.topAnchor.constraint(equalTo: topAnchor),
            flight.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        for view in [overlay, cropOverlay, marks, picker] as [NSView] {
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: imageView.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: imageView.trailingAnchor),
                view.topAnchor.constraint(equalTo: imageView.topAnchor),
                view.bottomAnchor.constraint(equalTo: imageView.bottomAnchor),
            ])
        }
        place()
    }

    private func observe() {
        loops.append(ObservationLoop { [weak self] in
            guard let self else { return }
            _ = selection.current
            loadCurrent()
        })
        loops.append(ObservationLoop { [weak self] in self?.showImage() })
        loops.append(ObservationLoop { [weak self] in
            guard let self, let model = editor.model else { return }
            _ = (model.previewRecipe, model.isAdjusting, model.isCropping, model.isLoaded, editor.source)
            _ = (state.drawerOpen, state.panelTab, editor.image != nil)
            requestRender()
        })
        loops.append(ObservationLoop { [weak self] in self?.updateCropOverlay() })
        loops.append(ObservationLoop { [weak self] in self?.updateMarks() })
        imageView.onZoom = { [weak self] in
            self?.requestRender()
            self?.updateMarks()
        }
    }

    var isZoomed: Bool { !imageView.zoom.isFit }

    // MARK: Layout

    /// Gives the photo and the piles their room.
    private func place() {
        let layout = PilesLayout(size: bounds.size)
        let below = PilesLayout.bottom + layout.stack.height + PilesLayout.gap
        let room = isAlone ? [0, 0, 0] : [PilesLayout.side, PilesLayout.side, below]
        for (side, distance) in zip(imageSides, room) where side.constant != distance { side.constant = distance }
        // With room above for the turned photos.
        pilesHeight?.constant = below
        if shown.layout != layout { shown.layout = layout }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        place()
    }

    override func layout() {
        super.layout()
        requestRender()
        updateMarks()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        // Back to all photos or out of the review: save a pending change.
        if newWindow == nil {
            loadTask?.cancel()
            editor.leave()
        }
    }

    // MARK: Piles

    /// ← →, a swipe: another photo. Alone there is always one: the end page waits until the piles are back.
    func look(by delta: Int) {
        selection.move(by: delta)
        if isAlone, selection.current == nil { selection.move(by: -delta) }
        fullScreen?.hidePointer()
    }

    /// Puts the current photo on a pile and goes on; the photo flies there.
    func decide(_ pile: ImportSelection.Pile) {
        guard let current = selection.current, !state.starting else { return }
        let copy = grab?.copy ?? imageView.image.map { flight.lift($0, frame: photoFrame(of: $0)) }
        grab = nil
        shown.pull = nil
        video.stop()
        let id = current.id
        if let copy {
            shown.flying.insert(id)
            flight.land(
                copy, in: shown.layout.stackFrame(pile),
                reducedMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            ) { [weak self] in self?.shown.flying.remove(id) }
        }
        selection.decide(pile)
        loadCurrent()
    }

    /// The picture as it is on screen, y down.
    private func photoFrame(of image: CGImage) -> CGRect {
        let zone = shown.layout.photo
        let scale = min(zone.width / CGFloat(max(image.width, 1)), zone.height / CGFloat(max(image.height, 1)))
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        return CGRect(x: zone.midX - size.width / 2, y: zone.midY - size.height / 2, width: size.width, height: size.height)
    }

    // MARK: Mouse

    /// y down, from the top left.
    private func point(_ event: NSEvent) -> CGPoint {
        let point = convert(event.locationInWindow, from: nil)
        return CGPoint(x: point.x, y: bounds.height - point.y)
    }

    /// The photo takes the mouse here, also with the first click on a window behind others.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit?.isDescendant(of: imageView) == true ? self : hit
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        grab = nil
        let point = point(event)
        guard let id = selection.current?.id, imageView.zoom.isFit, editor.model?.holdsPhoto != true,
              video.item == nil || video.phase == .poster,
              isAlone || (imageView.image.map(photoFrame) ?? shown.layout.photo).contains(point)
        else { return }
        grab = Grab(start: point, id: id)
    }

    /// Ends a drag without a decision.
    private func dropGrab() {
        grab?.copy?.removeFromSuperlayer()
        grab = nil
        shown.pull = nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isAlone, var grab else { return }
        let point = point(event)
        grab.thrown = PhotoThrow(offset: CGSize(width: point.x - grab.start.x, height: point.y - grab.start.y))
        if grab.copy == nil, grab.thrown.isDrag, let image = imageView.image {
            grab.copy = flight.lift(image, frame: photoFrame(of: image))
            imageView.alphaValue = 0
        }
        if let copy = grab.copy { flight.move(copy, grab.thrown) }
        shown.pull = grab.thrown.target.map { ($0, grab.thrown.pull) }
        self.grab = grab
    }

    override func mouseUp(with event: NSEvent) {
        // A key or a swipe during the drag brought another photo: nobody threw that one.
        guard let grab, grab.id == selection.current?.id else { return dropGrab() }
        // Also without a copy: the picture of a slow card may not be there yet.
        if !state.starting, let pile = grab.thrown.landing { return decide(pile) }
        self.grab = nil
        shown.pull = nil
        guard let copy = grab.copy else {
            // The second click of a double-click would stop what the first one started.
            if video.item != nil, !grab.thrown.isDrag, event.clickCount == 1 { video.toggle() }
            return
        }
        flight.putBack(copy) { [weak self] in
            // Another drag may have started meanwhile.
            guard let self, self.grab?.copy == nil else { return }
            imageView.alphaValue = 1
        }
    }

    // MARK: Swipe

    override func scrollWheel(with event: NSEvent) {
        guard event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty, imageView.zoom.isFit,
              editor.model?.holdsPhoto != true
        else { return }
        let step = swipe.scroll(
            CGSize(width: event.scrollingDeltaX, height: event.scrollingDeltaY), began: event.phase == .began,
            at: event.timestamp)
        if step != 0 { look(by: step) }
    }

    // MARK: Zoom and edit

    private func showImage() {
        let image = editor.image ?? shown.image
        imageView.zoomEnabled = editor.model != nil && editor.model?.holdsPhoto != true
        imageView.contentSize = EditPreviewController.contentSize(
            for: editor.model, source: editor.source, image: image, longEdge: ImportPhotoEditor.assumedLongEdge)
        imageView.image = image
        updateMarks()
    }

    private func requestRender() {
        let image = imageView.image, shown = max(image?.width ?? 0, image?.height ?? 0)
        // The preview of the card is too small for a large screen.
        let isSoft = isAlone && image != nil && imageView.zoom.fitLongEdgePixels > shown
        editor.requestRender(
            editing: isSoft || (state.drawerOpen && state.panelTab == .edit), zoom: imageView.zoom,
            viewSize: imageView.bounds.size, backingScale: window?.backingScaleFactor ?? 2, shownLongEdge: shown)
    }

    /// The crop overlay shows once a whole-frame render is on screen.
    private func updateCropOverlay() {
        let model = editor.model
        cropOverlay.model = model
        if let model, model.isCropping, editor.imageIsWholeFrame, editor.image != nil, let size = model.sourceSize {
            cropOverlay.content = CropOverlayView.Content(
                crop: model.recipe.crop, sourceSize: size, interaction: model.cropInteraction,
                keepsThirds: model.keepsThirds)
            cropOverlay.isHidden = false
        } else {
            cropOverlay.content = nil
            cropOverlay.isHidden = true
        }
    }

    /// The thirds lines, the drawn lines, the tag "Original", and the place for a picker's click.
    private func updateMarks() {
        marks.show(
            editor.model, photo: imageView.zoom.imageFrame,
            isEditing: !isAlone && state.drawerOpen && state.panelTab == .edit)
        let picks = !isAlone && !state.starting && editor.model?.activePicker != nil
        picker.show(picks ? imageView.zoom.imageFrame : nil)
    }

    // MARK: Loading

    private func loadCurrent() {
        let item = selection.current
        guard item?.id != loadedID else { return }
        loadTask?.cancel()
        loadedID = item?.id
        dropGrab()
        imageView.endHold()
        imageView.alphaValue = 1
        imageView.resetZoom()
        editor.show(item)
        video.show(item.flatMap { $0.kind == .video ? .onCard($0, cardID: state.cardID) : nil })
        imageView.setAccessibilityLabel(item.map(label))
        guard let item else {
            shown.image = nil
            state.details = nil
            showImage()
            return
        }
        let thumbnails = thumbnails
        let card = card
        let timeZone = selection.timeZone
        // A small image from memory first, then the large one.
        shown.image = thumbnails.cachedImage(itemID: item.id, maxPixel: 512)
        state.details = .card(
            item: item, card: card, properties: thumbnails.properties(itemID: item.id), timeZone: timeZone)
        showImage()
        loadTask = Task { [weak self] in
            let image = await thumbnails.image(itemID: item.id, maxPixel: 2048)
            guard let self, !Task.isCancelled, loadedID == item.id else { return }
            if let image { shown.image = image }
            state.details = .card(
                item: item, card: card, properties: thumbnails.properties(itemID: item.id), timeZone: timeZone)
            // Load the neighbours so the next photo is there at once.
            for delta in [1, -1] {
                if let next = selection.neighbour(delta) {
                    _ = await thumbnails.image(itemID: next.id, maxPixel: 2048)
                }
            }
        }
    }

    /// For VoiceOver: "P1000003.RW2, 3 of 25".
    private func label(_ item: ReviewItem) -> String {
        "\(item.fileName), \(ImportTexts.place(selection.place, of: selection.roundCount, again: selection.again))"
    }
}

/// The two settings of every `NSHostingView` that this view makes.
@MainActor
private protocol HostSizing: AnyObject {
    var sizingOptions: NSHostingSizingOptions { get set }
    var safeAreaRegions: SafeAreaRegions { get set }
}

extension NSHostingView: HostSizing {}

/// The SwiftUI layer over the photo. It takes clicks only when it has something to click.
private final class PhotoOverlayHost<Content: View>: NSHostingView<Content> {
    var takesClicks: () -> Bool = { false }

    override func hitTest(_ point: NSPoint) -> NSView? {
        takesClicks() ? super.hitTest(point) : nil
    }
}

// MARK: - SwiftUI parts

/// Over the photo: the video controls, or the last page.
private struct PhotoOverlay: View {
    var selection: ImportSelection
    var state: ImportReviewState
    var shown: OneByOneState
    var video: VideoPlayback
    var importNow: () -> Void
    var done: () -> Void

    var body: some View {
        ZStack {
            if selection.isAtEnd {
                ImportEndPage(selection: selection, state: state, importNow: importNow, done: done)
            } else if video.item != nil {
                VideoStage(playback: video, posterSize: shown.image?.size, barInset: OneByOneView.videoBarInset)
                    .opacity(shown.pull == nil ? 1 : 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct PilesHost: View {
    var selection: ImportSelection
    var shown: OneByOneState
    var thumbnails: ReviewThumbnails
    var decide: (ImportSelection.Pile) -> Void

    var body: some View {
        PhotoPiles(selection: selection, state: shown, thumbnails: thumbnails, layout: shown.layout, decide: decide)
            .padding(.bottom, PilesLayout.bottom)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }
}
