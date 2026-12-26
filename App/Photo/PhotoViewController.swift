import AppKit
import RollCore
import SwiftUI

/// One photo or video over the whole window: a bar above it, and the edit list or the details at its right.
///
/// ← → and a two-finger swipe go through the search it was opened from, and Esc goes back. `E` and `I` open and close
/// the panel (`PhotoPanel`), and ⌘E "Save as JPG" in it: there Return saves and Esc closes it. `\` shows the photo without its edits, and so does the photo while it is held down. `R` starts
/// crop mode (the whole photo under `CropOverlayView`); Return keeps the crop and Esc drops it, also for the lines that
/// the user draws (`PhotoMarksView`). While a tool of a mask is on, the clicks and drags on the photo are for the mask
/// (`MaskCanvasView`), and Esc, ⌫, Return and the brackets are too. A photo zooms with the trackpad (`ZoomPhotoView`); a video
/// does not zoom, and Space plays and pauses it (`VideoPlayback`). `A`, or a click on the box under the photo, opens the
/// black AI screen (`AIScreenController`). `F` makes a favourite. A double-click shows the photo alone over the full screen
/// (`FullScreen`), where only the keys that need nothing around the photo work. ⌘Z and ⇧⌘Z go through the changes of the
/// photo (`MainWindow`), ⌘C and ⌘V take its edit to other photos (`EditClipboard`), and with a picker of the panel on, a
/// click on the photo picks (`PickerView`).
final class PhotoViewController: NSViewController {
    let environment: AppEnvironment
    private(set) var context: SearchQuery
    let state = PhotoViewState()
    /// The photos of the context, in its order.
    var ids: [Int64] = []
    private var loadTask: Task<Void, Never>?
    private var listTask: Task<Void, Never>?
    private var loadedRevision = -1
    /// The name of the person whose photos these are.
    private var personName: String?

    let imageView = ZoomPhotoView()
    /// The leading, trailing, top and bottom sides of the photo (`PhotoScreen.room`).
    private var imageSides: [NSLayoutConstraint] = []
    private let heart: FavouriteHeart
    var fullScreen: FullScreen { environment.shell.fullScreen }
    /// The page is on its way out (`PhotoPassage`).
    var isLeaving = false
    /// The photo that is on its way to Recently Deleted, or there (`deleteCurrent`).
    var deleting: Int64?
    private(set) lazy var swap = PhotoSwap(page: self)
    /// The photo has another place or size in the window.
    var onPlaceChange: (() -> Void)?
    /// The bar and the edges, and the panel: two views, because the panel leaves to the right for the AI screen.
    private(set) var controlsHost: NSView?
    private(set) var panelHost: PhotoPanelHost?
    /// The panel and the photo go together when it opens and closes.
    private(set) var panelMotion: PhotoPanelMotion?
    private var panelTurns = 0
    /// The box for the AI and the black screen (`App/AI`).
    private(set) lazy var ai = AIScreenController(environment: environment, page: self)
    /// The video of the open asset; it has no item for a photo.
    let video = VideoPlayback()
    private let cropOverlay = CropOverlayView()
    private let marks = PhotoMarksView()
    private let picker = PickerView()
    /// The tools of a mask, over the photo.
    let maskCanvas = MaskCanvasView()
    private let preview = EditPreviewController()
    /// Says again and again that this photo is open: its original leaves this Mac last.
    private var useTask: Task<Void, Never>?

    private var loop: ObservationLoop?
    private var stateLoop: ObservationLoop?
    private var editLoop: ObservationLoop?
    private var cropLoop: ObservationLoop?
    private var exportLoop: ObservationLoop?
    private var namingLoop: ObservationLoop?
    private var aloneLoop: ObservationLoop?

    init(environment: AppEnvironment, assetID: Int64, context: SearchQuery) {
        self.environment = environment
        self.context = context
        heart = FavouriteHeart { [engine = environment.engine, pastes = environment.pastes] in
            try await engine.setFavourite(assetIDs: [$0], isFavourite: $1)
            await pastes.end()
        }
        super.init(nibName: nil, bundle: nil)
        state.assetID = assetID
        if let panel = DevLaunchOptions.photoPanel { state.panel = panel }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override func loadView() {
        let root = PhotoKeyView()
        root.onKey = { [weak self] key in self?.handle(key) ?? false }
        root.onLeaveWindow = { [weak self] in
            self?.closeExport()
            self?.tearDownEdit()
            self?.useTask?.cancel()
            self?.ai.viewLeft()
            self?.fullScreen.back()
            self?.environment.shell.hasRowBelow = false
        }
        root.onLayout = { [weak self] in
            self?.panelMotion?.pageResized()
            self?.requestEditRender()
            self?.updateChevrons()
            self?.updateMarks()
            self?.onPlaceChange?()
        }
        imageView.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(imageView)
        let videoHost = VideoHostView.install(video, over: imageView)
        let host = NSHostingView(rootView: PhotoScreen(
            state: state, fullScreen: fullScreen, video: video, loader: environment.thumbnails, actions: screenActions()))
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(host)
        controlsHost = host
        let panel = PhotoPanelHost(rootView: PhotoScreenPanel(
            state: state, loader: environment.thumbnails, details: screenActions().details))
        panel.sizingOptions = []
        panel.safeAreaRegions = []
        panel.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(panel)
        panelHost = panel
        // Above the controls, over the photo only, so its drags reach it in crop mode.
        cropOverlay.translatesAutoresizingMaskIntoConstraints = false
        cropOverlay.isHidden = true
        root.addSubview(cropOverlay)
        marks.translatesAutoresizingMaskIntoConstraints = false
        marks.isHidden = true
        root.addSubview(marks)
        picker.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(picker)
        maskCanvas.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(maskCanvas)
        panelMotion = PhotoPanelMotion(
            photo: imageView, overlays: [videoHost, cropOverlay, marks, maskCanvas].compactMap(\.self), panel: panel)
        ai.view.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(ai.view)
        imageSides = [
            imageView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: imageView.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: root.topAnchor),
            root.bottomAnchor.constraint(equalTo: imageView.bottomAnchor),
        ]
        placePhoto()
        NSLayoutConstraint.activate(imageSides + [
            host.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            host.topAnchor.constraint(equalTo: root.topAnchor),
            host.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            panel.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            panel.topAnchor.constraint(equalTo: root.topAnchor),
            panel.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            panel.widthAnchor.constraint(equalToConstant: Theme.panelWidth),
            ai.view.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            ai.view.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            ai.view.topAnchor.constraint(equalTo: root.topAnchor),
            ai.view.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            cropOverlay.leadingAnchor.constraint(equalTo: imageView.leadingAnchor),
            cropOverlay.trailingAnchor.constraint(equalTo: imageView.trailingAnchor),
            cropOverlay.topAnchor.constraint(equalTo: imageView.topAnchor),
            cropOverlay.bottomAnchor.constraint(equalTo: imageView.bottomAnchor),
            marks.leadingAnchor.constraint(equalTo: imageView.leadingAnchor),
            marks.trailingAnchor.constraint(equalTo: imageView.trailingAnchor),
            marks.topAnchor.constraint(equalTo: imageView.topAnchor),
            marks.bottomAnchor.constraint(equalTo: imageView.bottomAnchor),
            picker.leadingAnchor.constraint(equalTo: imageView.leadingAnchor),
            picker.trailingAnchor.constraint(equalTo: imageView.trailingAnchor),
            picker.topAnchor.constraint(equalTo: imageView.topAnchor),
            picker.bottomAnchor.constraint(equalTo: imageView.bottomAnchor),
            maskCanvas.leadingAnchor.constraint(equalTo: imageView.leadingAnchor),
            maskCanvas.trailingAnchor.constraint(equalTo: imageView.trailingAnchor),
            maskCanvas.topAnchor.constraint(equalTo: imageView.topAnchor),
            maskCanvas.bottomAnchor.constraint(equalTo: imageView.bottomAnchor),
        ])
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        loop = ObservationLoop { [weak self] in
            guard let self else { return }
            let revision = environment.libraryRevision
            _ = environment.status
            if revision != loadedRevision {
                loadedRevision = revision
                loadList()
            }
            loadAsset()
        }
        stateLoop = ObservationLoop { [weak self] in
            guard let self else { return }
            let image = state.picture
            imageView.zoomEnabled = state.isPhoto && state.edit?.holdsPhoto != true
            imageView.contentSize = EditPreviewController.contentSize(
                for: state.edit, source: state.editSource, image: image, longEdge: state.fullLongEdge)
            imageView.image = image
            let turned = panelTurns != state.panelTurns
            panelTurns = state.panelTurns
            if turned, !ai.isOpen {
                movePanel()
            } else {
                placePhoto()
                if !ai.isOpen, panelMotion?.isRunning != true { showPanel() }
                panelMotion?.follow()
                updateChevrons()
                updateMarks()
                ai.pageChanged()
            }
        }
        imageView.onZoom = { [weak self] in
            self?.requestEditRender()
            self?.updateChevrons()
            self?.updateMarks()
            self?.onPlaceChange?()
        }
        imageView.onSwipe = { [weak self] delta in
            guard let self, state.edit?.holdsPhoto != true, !maskCanvas.pointer.hasMouse else { return }
            step(delta)
        }
        imageView.canHold = { [weak self] in
            guard let self, state.isPhoto, !maskCanvas.pointer.hasMouse, let edit = state.edit, case .ready = state.editSource
            else { return false }
            return edit.activePicker == nil && edit.hasBefore(keepsCrop: !imageView.zoom.isFit)
        }
        imageView.onHold = { [weak self] isDown in
            guard let self else { return }
            state.edit?.showBefore(isDown, keepsCrop: !imageView.zoom.isFit)
        }
        imageView.isControl = { [weak self] in self?.isControl(at: $0) ?? false }
        imageView.canDoubleClick = { [weak self] in
            guard let self else { return false }
            return state.details != nil && state.edit?.holdsPhoto != true && state.edit?.activePicker == nil && !ai.isOpen
                && !maskCanvas.pointer.hasMouse
        }
        imageView.onDoubleClick = { [weak self] in self?.doubleClicked() }
        heart.onFailure = { [weak self] id, message in
            guard let self else { return }
            environment.toasts.show(message)
            if state.details?.asset.id == id { state.details?.asset.isFavourite.toggle() }
        }
        aloneLoop = ObservationLoop { [weak self] in self?.showAlone() }
        preview.onSource = { [weak self] source in
            guard let self else { return }
            let wasOpen = if case .ready = state.editSource { true } else { false }
            state.editSource = source
            guard case .ready(let info) = source else { return }
            state.edit?.sourceSize = info.size
            // The original took the place of the small copy.
            guard !wasOpen else { return }
            if let percent = DevLaunchOptions.photoZoom {
                imageView.zoomForTesting { $0.zoom(to: $0.actualScale * percent / 100, around: CGPoint(x: $0.viewSize.width / 2, y: $0.viewSize.height / 2)) }
            }
            if DevLaunchOptions.photoIsEdited {
                state.edit?.set(\.light.exposure, to: 0.6)
                state.edit?.set(\.light.shadows, to: 35)
            }
            if DevLaunchOptions.photoStartsCrop { _ = handle(.crop) }
            if let edit = state.edit {
                DevLaunchOptions.apply(to: edit)
                DevLaunchOptions.apply(to: maskCanvas, edit) { [weak self] in self?.updateMarks() }
            }
        }
        preview.onOriginal = { [weak self] original in
            guard let self else { return }
            state.original = original
            if case .failed(_, let reason) = original { environment.toasts.show(reason) }
        }
        preview.onImage = { [weak self] image, wholeFrame in
            guard let self else { return }
            state.editImage = image
            state.edit?.frame = image
            state.editImageWholeFrame = wholeFrame
            state.editImageIsShort = preview.isShortOfPixels
        }
        editLoop = ObservationLoop { [weak self] in
            guard let self, let edit = state.edit else { return }
            _ = edit.previewRecipe
            _ = edit.isAdjusting
            _ = edit.isCropping
            _ = state.editSource
            requestEditRender()
        }
        cropOverlay.onDone = { [weak self] in self?.state.edit?.applyCrop() }
        picker.onPick = { [weak self] point in
            guard let edit = self?.state.edit else { return }
            Task { await edit.pick(at: point) }
        }
        maskCanvas.pointer.say = { [toasts = environment.toasts] in toasts.show($0) }
        cropLoop = ObservationLoop { [weak self] in
            guard let self else { return }
            updateCropOverlay()
            updateMarks()
        }
        exportLoop = ObservationLoop { [weak self] in self?.updateExport() }
        namingLoop = ObservationLoop { [weak self] in
            if self?.environment.presets.isNaming == false { self?.takeKeysBack() }
        }
        keepInUse()
    }

    static let useInterval: Duration = .seconds(600)

    private func keepInUse() {
        useTask?.cancel()
        let engine = environment.engine, assetID = state.assetID
        useTask = Task {
            while !Task.isCancelled {
                await engine.noteUse(assetIDs: [assetID])
                try? await Task.sleep(for: Self.useInterval)
            }
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        guard !isLeaving else { return }
        view.window?.makeFirstResponder(view)
        DevLaunchOptions.showAlone(fullScreen)
    }

    /// Shows another asset of the same context (the route changed while this view is up).
    func show(assetID: Int64, context: SearchQuery) {
        if context != self.context {
            self.context = context
            personName = nil
            loadList()
        }
        guard assetID != state.assetID else { return }
        imageView.endHold()
        ai.view.hold.end()
        state.edit?.mask.leave()
        state.assetID = assetID
        imageView.resetZoom()
        video.show(nil)
        state.editImage = nil
        state.editImageWholeFrame = false
        shownIsMissing()
        updatePosition()
        loadAsset()
        keepInUse()
    }

    // MARK: Keys

    func handle(_ key: PhotoKeyView.Key) -> Bool {
        // The black screen lets a key through that it does not use. The page below it is not to be seen.
        if ai.isOpen { return true }
        // Without a sound: the key is known, there is only no place for what it does.
        if state.isAlone, !key.worksAlone { return true }
        if maskCanvas.pointer.handle(key) { return true }
        switch key {
        case .left: step(-1)
        case .right: step(1)
        case .info: state.press(.details)
        case .edit:
            guard state.isPhoto else { return false }
            state.press(.edit)
        case .escape:
            if state.isAlone {
                fullScreen.back()
            } else if let edit = state.edit, edit.isCropping {
                edit.cancelCrop()
            } else if let edit = state.edit, edit.isDrawing {
                edit.cancelDrawing()
            } else if let edit = state.edit, edit.activePicker != nil {
                edit.picker = nil
            } else if state.shownTab == .export {
                state.press(.export)
            } else {
                environment.closePhoto()
            }
        case .beforeDown, .beforeUp:
            guard let edit = state.edit, state.isPhoto, case .ready = state.editSource, !edit.holdsPhoto else { return false }
            edit.beforeKey(down: key == .beforeDown, keepsCrop: !imageView.zoom.isFit)
        case .crop:
            guard let edit = state.edit, state.isPhoto, case .ready = state.editSource, edit.canCrop else { return false }
            state.showEdit()
            if edit.isCropping { edit.applyCrop() } else { edit.beginCrop() }
        case .returnKey:
            if state.shownTab == .export {
                state.export?.save()
                return true
            }
            guard let edit = state.edit, edit.holdsPhoto else { return false }
            edit.leaveModes()
        case .delete:
            // While the user draws, ⌫ takes back the last line and never the photo.
            if let edit = state.edit, edit.isDrawing {
                edit.removeLastLine()
            } else if state.edit?.takesDeleteKey != true {
                deleteCurrent()
            }
        case .ai: ai.open()
        case .favourite: toggleFavourite()
        case .space(let isRepeat): return isRepeat ? video.item != nil : video.toggle()
        // Only for the brush of a mask, above.
        case .brush: return false
        }
        return true
    }

    private func step(_ delta: Int) {
        guard let index = ids.firstIndex(of: state.assetID) else { return }
        let next = index + delta
        guard ids.indices.contains(next) else { return }
        environment.openPhoto(ids[next], context: context)
        fullScreen.hidePointer()
    }

    // MARK: Alone

    /// The photo has its room between the bar, the panel and what is under it, or all of the window.
    private func placePhoto() {
        let room = PhotoScreen.room(isAlone: state.isAlone, tab: state.shownTab, hasRow: state.showsRow)
        let top = state.isAlone ? 0 : Theme.topBarHeight + room.top
        for (side, distance) in zip(imageSides, [room.leading, room.trailing, top, room.bottom]) where side.constant != distance {
            side.constant = distance
        }
        if !isLeaving { environment.shell.hasRowBelow = state.showsRow }
    }

    /// The user opened, changed or closed the panel.
    private func movePanel() {
        panelHost?.isLeaving = state.shownTab == nil
        panelMotion?.run(opens: state.shownTab != nil) {
            placePhoto()
            view.layoutSubtreeIfNeeded()
            updateChevrons()
            updateMarks()
        } done: { [weak self] in self?.showPanel() }
        ai.pageChanged(moves: true)
    }

    /// The panel is there, or it is not: no motion runs.
    private func showPanel() {
        panelHost?.isLeaving = false
        if !ai.isOpen { panelHost?.isHidden = state.shownTab == nil }
        if state.leaving != nil { state.leaving = nil }
    }

    private func isControl(at point: CGPoint) -> Bool {
        let size = imageView.bounds.size
        if video.item != nil {
            let bar = VideoStage.barStrip(in: size, posterSize: state.image?.size, barInset: PhotoScreen.videoBarInset)
            if bar.contains(point.y) { return true }
        }
        guard !state.isAlone, let edge = PhotoEdge.at(x: point.x, width: size.width) else { return false }
        return state.canStep(edge)
    }

    private func doubleClicked() {
        // The first click paused the video. It plays on.
        if video.phase == .paused { video.toggle() }
        fullScreen.doubleClick()
    }

    /// Follows the full screen, which can also end without this page.
    private func showAlone() {
        let isAlone = fullScreen.isAlone
        guard isAlone != state.isAlone else { return }
        state.isAlone = isAlone
        imageView.isAlone = isAlone
        (view as? PhotoKeyView)?.isBlack = isAlone
        placePhoto()
        // A field of the panel had the keys.
        view.window?.makeFirstResponder(view)
    }

    // MARK: Favourite

    private func toggleFavourite() {
        guard let asset = state.details?.asset, let id = asset.id, id == state.assetID else { return }
        state.details?.asset.isFavourite = !asset.isFavourite
        heart.set(id, isFavourite: !asset.isFavourite)
        // The heart in the bar is away.
        if state.isAlone { environment.toasts.show(asset.isFavourite ? "Removed from Favourites" : "Added to Favourites") }
    }

    // MARK: Loading

    private func loadList() {
        listTask?.cancel()
        let catalog = environment.catalog
        let context = context
        let person: Int64? = if case .person(let id)? = context.tokens.first { id } else { nil }
        listTask = Task { [weak self] in
            let (ids, name) = await Task.detached(priority: .userInitiated) {
                (
                    (try? catalog.search(context))?.compactMap(\.id) ?? [],
                    person.flatMap { id in (try? catalog.people())?.first { $0.id == id }?.name }
                )
            }.value
            guard let self, !Task.isCancelled else { return }
            self.ids = ids
            shownIsMissing()
            personName = name
            updatePosition()
        }
    }

    /// Waits for the list, when it does not have this photo yet.
    func listIsRead(with id: Int64) async {
        while !ids.contains(id), let task = listTask {
            await task.value
            // Else it was asked for again meanwhile.
            if task == listTask { return }
        }
    }

    /// An AI edit is not in every list that its original is in (an album): there it stands directly after it. The same for a
    /// photo of a group, after another one of the group.
    private func shownIsMissing() {
        let id = state.assetID, catalog = environment.catalog
        guard !ids.contains(id) else { return }
        let near = [try? catalog.original(of: id).id] + ((try? catalog.group(of: id))?.members ?? [])
        guard let index = near.lazy.compactMap({ $0 }).compactMap({ [ids] in ids.firstIndex(of: $0) }).first else { return }
        ids.insert(state.assetID, at: index + 1)
    }

    private func updatePosition() {
        state.position = ids.firstIndex(of: state.assetID).map { $0 + 1 }
        state.count = ids.count
        state.place = PhotoTitle.place(position: state.position, count: state.count, context: context, personName: personName)
    }

    private func loadAsset() {
        loadTask?.cancel()
        let catalog = environment.catalog
        let loader = environment.thumbnails
        let assetID = state.assetID
        let destinations = environment.status?.destinations
        loadTask = Task { [weak self] in
            let details = await Task.detached(priority: .userInitiated) {
                try? PhotoDetails.load(catalog: catalog, assetID: assetID)
            }.value
            guard let self, !Task.isCancelled, state.assetID == assetID else { return }
            guard var details else {
                state.details = nil
                state.image = nil
                state.drawer = nil
                tearDownEdit()
                video.show(nil)
                return
            }
            let hash = details.asset.contentHash
            details.asset = heart.updated(details.asset)
            state.details = details
            state.drawer = details.drawerModel(destinations: destinations, waits: environment.recovery.waitingReasons[assetID])
            if details.asset.kind == .photo {
                setUpEdit(assetID: assetID, contentHash: hash)
                video.show(nil)
            } else {
                tearDownEdit()
                video.show(.library(assetID: assetID, engine: environment.engine))
            }
            // A small tier from memory first, then the large preview.
            state.image = loader.cachedImage(hash: hash, tier: 512)
            let image = await loader.image(hash: hash, tier: 2560)
            guard !Task.isCancelled, state.assetID == assetID else { return }
            if let image { state.image = image }
        }
    }

    private func updateChevrons() {
        let photo = imageView.zoom.imageFrame, size = imageView.bounds.size
        for edge in PhotoEdge.allCases {
            let tone = ChevronTone.over(imageView.image, photo: photo, chevron: edge.chevronFrame(in: size))
            if state.chevrons[edge] != tone { state.chevrons[edge] = tone }
        }
    }

    // MARK: Actions

    private func screenActions() -> PhotoScreen.Actions {
        PhotoScreen.Actions(
            back: { [weak self] in self?.environment.closePhoto() },
            step: { [weak self] edge in self?.step(edge == .previous ? -1 : 1) },
            press: { [weak self] tab in self?.state.press(tab) },
            favourite: { [weak self] in self?.toggleFavourite() },
            show: { [weak self] in self?.showPicture($0) },
            delete: { [weak self] in self?.deleteCurrent() },
            details: InfoDrawerActions(
                close: { [weak self] in
                    guard let self, let tab = state.shownTab else { return }
                    state.press(tab)
                },
                openPerson: { [weak self] id in self?.environment.route = .person(id) },
                openCollection: { [weak self] name in self?.environment.route = .collection(name) },
                search: { [weak self] token in self?.environment.route = .library(SearchQuery(tokens: [token])) },
                addToAlbum: { [weak self] in
                    guard let self else { return }
                    environment.albumPrompt = AlbumPrompt(assetIDs: [state.assetID])
                },
                showInFinder: { [weak self] in
                    self?.withOriginal { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
                },
                downloadOriginal: { [weak self] in self?.downloadOriginal() },
                openOriginal: { [weak self] in
                    guard let self, let id = state.details?.originalID else { return }
                    showPicture(id)
                },
                setLocation: { [weak self, environment] id, place in
                    Self.setLocation(place, of: id, in: environment, page: self)
                },
                endTyping: { [weak self] in self?.takeKeysBack() }))
    }

    // MARK: Location

    /// The panel shows it at once. A field that goes away with its page says what was typed when the page can be gone.
    private static func setLocation(
        _ place: String, of assetID: Int64, in environment: AppEnvironment, page: PhotoViewController?
    ) {
        let engine = environment.engine, toasts = environment.toasts, pastes = environment.pastes
        let shown = place.isEmpty ? nil : place
        if page?.state.details?.asset.id == assetID { page?.state.details?.asset.place = shown }
        if page?.state.drawer?.assetID == assetID { page?.state.drawer?.place = shown }
        Task { [weak page] in
            do {
                try await engine.setLocation(assetIDs: [assetID], place: shown)
                pastes.end()
            } catch {
                toasts.show(error.localizedDescription)
                page?.loadAsset()
            }
        }
    }

    /// Another picture of the family or of the group.
    private func showPicture(_ id: Int64) {
        guard id != state.assetID else { return }
        environment.openPhoto(id, context: context)
    }

    /// Brings an original that is only in the backup back to its place on this Mac.
    private func downloadOriginal() {
        let assetID = state.assetID, name = PhotoTitle.name(state.details?.asset.originalName ?? "The original")
        guard state.downloading.insert(assetID).inserted else { return }
        withOriginal { [toasts = environment.toasts] url in
            toasts.show("\(name) is on this Mac", action: ToastCenter.Action(title: "Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            })
        } always: { [state] in
            state.downloading.remove(assetID)
        }
    }

    /// Gets the local original from the engine (which downloads it when it is not on this
    /// Mac), then runs `body` with it.
    private func withOriginal(
        _ body: @escaping @MainActor (URL) -> Void, always: @escaping @MainActor () -> Void = {}
    ) {
        let assetID = state.assetID
        let engine = environment.engine
        Task { [weak self] in
            defer { always() }
            do {
                let url = try await engine.originalURL(assetID: assetID)
                guard FileManager.default.fileExists(atPath: url.path) else {
                    self?.showAlert("The original is not available", "It is not at \(url.path).")
                    return
                }
                body(url)
            } catch {
                self?.showAlert("The original is not available", error.localizedDescription)
            }
        }
    }

    // MARK: - Edits

    /// A new edit model and preview for the photo; nothing when it is already the open one.
    private func setUpEdit(assetID: Int64, contentHash: String) {
        if let edit = state.edit, edit.assetID == assetID {
            Task { await edit.loadAgain() }
            return
        }
        if let previous = state.edit {
            Task { await previous.flush() }
        }
        let engine = environment.engine
        let model = EditPanelModel(
            assetID: assetID, service: EngineEditService(engine: engine),
            defaults: DevLaunchOptions.remembersEdit ? .standard : nil,
            tell: { [weak self, toasts = environment.toasts] model, notice in
                toasts.show(notice, of: model) { self?.state.edit?.assetID == assetID ? self?.state.edit : nil }
            },
            onSaved: { [weak self] in self?.environment.thumbnailsChanged(contentHash: contentHash) })
        model.picture = { [weak self] recipe, maxPixel in await self?.preview.picture(recipe, maxPixel: maxPixel) }
        model.maskArea = { [weak self] mask, recipe, maxPixel in
            await self?.preview.area(of: mask, recipe: recipe, maxPixel: maxPixel)
        }
        model.whiteBalance = { [weak self, weak model] place in
            guard let model else { return nil }
            return await self?.preview.whiteBalance(greyAt: place, recipe: model.recipe)
        }
        model.presets = environment.presets
        model.unsavedEdits = environment.unsavedEdits
        model.onStep = { [toasts = environment.toasts, pastes = environment.pastes] in
            toasts.dismissEdit()
            pastes.end()
        }
        state.edit = model
        state.editImage = nil
        state.editImageWholeFrame = false
        state.original = .notNeeded
        Task { await model.load() }
        preview.open(assetID: assetID, engine: engine)
    }

    /// Saves a pending change and stops rendering.
    private func tearDownEdit() {
        if let previous = state.edit {
            Task { await previous.flush() }
        }
        state.edit = nil
        state.editImage = nil
        state.editImageWholeFrame = false
        state.original = .notNeeded
        preview.close()
    }

    /// Asks the preview for the current recipe at the size and zoom the photo is shown.
    private func requestEditRender() {
        guard let edit = state.edit, edit.assetID == state.assetID else { return }
        preview.request(EditPreviewController.request(
            for: edit, source: state.editSource, zoom: imageView.zoom, viewSize: imageView.bounds.size,
            backingScale: view.window?.backingScaleFactor ?? 2))
    }

    /// Shows the crop overlay in crop mode, once the photo view shows a whole-frame render.
    private func updateCropOverlay() {
        let edit = state.edit
        cropOverlay.model = edit
        if let edit, edit.isCropping, state.editImageWholeFrame, state.editImage != nil, let size = edit.sourceSize {
            cropOverlay.content = CropOverlayView.Content(
                crop: edit.recipe.crop, sourceSize: size, interaction: edit.cropInteraction, keepsThirds: edit.keepsThirds)
            cropOverlay.isHidden = false
        } else {
            cropOverlay.content = nil
            cropOverlay.isHidden = true
        }
    }

    /// The thirds lines, the drawn lines and the tag "Original", and the tools of a mask.
    func updateMarks() {
        let edit = state.isPhoto ? state.edit : nil, photo = imageView.zoom.imageFrame, isEditing = state.shownTab == .edit
        marks.show(edit, photo: photo, isEditing: isEditing)
        maskCanvas.show(edit, photo: photo, isEditing: isEditing)
        let picks = !state.isAlone && !ai.isOpen && edit?.activePicker != nil
        picker.show(picks ? photo : nil)
    }

    // MARK: - Undo, copy and paste

    /// The edit that ⌘Z, ⌘C and ⌘V are about; nil while another photo comes, for a video, under the AI screen and alone on
    /// the full screen.
    var openEdit: EditPanelModel? {
        guard state.isPhoto, !state.isAlone, !ai.isOpen, let edit = state.edit, edit.assetID == state.assetID, edit.isLoaded else { return nil }
        return edit
    }

    /// ⌘C. A text field with the focus copies its text: it is asked first.
    @objc func copy(_ sender: Any?) {
        guard let openEdit else { return }
        guard let edit = openEdit.copiedEdit else { return environment.toasts.show(EditNotice.nothingToCopy) }
        environment.editClipboard.recipe = edit
        environment.toasts.show(EditNotice.copiedText)
    }

    /// ⌘V.
    @objc func paste(_ sender: Any?) {
        guard let openEdit, let edit = environment.editClipboard.recipe else { return }
        openEdit.paste(edit)
    }

    // MARK: - Save as JPG

    /// ⌘E.
    @objc func saveAsJPG(_ sender: Any?) {
        guard state.isPhoto, !state.isAlone, !ai.isOpen else { return }
        state.press(.export)
    }

    /// One model for the open photo while the panel shows "Save as JPG".
    private func updateExport() {
        guard state.shownTab == .export else { return closeExport() }
        let assetID = state.assetID
        if state.export?.assetIDs != [assetID], !DevLaunchOptions.keepsExport(state.export) {
            state.export?.close()
            state.export = ExportModel(
                assetIDs: DevLaunchOptions.exportIDs(catalog: environment.catalog) ?? [assetID], environment: environment,
                openEdit: { [weak self] id in
                    guard let edit = self?.state.edit, edit.assetID == id, edit.isLoaded else { return nil }
                    return edit.recipe
                },
                done: { [weak self] in
                    guard let self, state.shownTab == .export else { return }
                    state.press(.export)
                })
            DevLaunchOptions.apply(to: state.export)
        }
        // ⌘Z can change the photo while the panel is open.
        _ = state.edit?.recipe
        state.export?.editChanged()
    }

    private func closeExport() {
        guard let export = state.export else { return }
        export.close()
        state.export = nil
        takeKeysBack()
    }

    /// A field of the panel had the keys.
    private func takeKeysBack() {
        Task { [weak self] in
            guard let self, let window = view.window, window.firstResponder === window || window.firstResponder is NSText
            else { return }
            window.makeFirstResponder(view)
        }
    }

    private func showAlert(_ message: String, _ information: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = information
        alert.addButton(withTitle: "OK")
        if let window = view.window {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }
}

extension PhotoViewController: SavesAsJPG, NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(saveAsJPG(_:)): state.isPhoto && !state.isAlone && !ai.isOpen
        case #selector(copy(_:)): openEdit != nil
        case #selector(paste(_:)): openEdit != nil && environment.editClipboard.recipe != nil
        default: true
        }
    }
}
