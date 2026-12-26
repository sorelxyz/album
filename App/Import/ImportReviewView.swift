import AppKit
import RollCore
import RollEngine
import SwiftUI

/// The import review of one card, over the whole window: the bar (`ImportTopBar`) above one photo with two piles
/// (`OneByOneView`) or above all photos (`ImportGrid`), and beside both the panel (`ImportSidePanel`) from the top of
/// the window to the bottom.
///
/// Keys: S skips, K keeps, and both go on; ⌘Z takes the last one back, after the edits of the photo that is shown. ← → only look around. After the last photo is the
/// end page: Return imports, ← goes back to the last photo. Space changes between one
/// by one and all; on a video it plays and pauses. I opens the details and E the editor. In the editor `\` shows
/// Before/After and R starts crop mode, as in the library; Return applies the crop or the drawn lines and Esc cancels
/// them. In all photos ⌘A
/// selects. Esc closes the panel or clears the selection. While the photo is alone on black (`FullScreen`), only ← →, Esc,
/// `\` and the Space of a video work.
final class ImportReviewController: NSViewController {
    let cardID: String
    private let environment: AppEnvironment
    let state: ImportReviewState
    private let thumbnails: ReviewThumbnails
    private let editor: ImportPhotoEditor

    /// What the body shows.
    private enum Page {
        case loading, nothingNew, grid, oneByOne
    }

    private var page: Page?
    private var pageView: NSView?
    private var photo: OneByOneView? { pageView as? OneByOneView }
    private var fullScreen: FullScreen { environment.shell.fullScreen }
    private var albumList: NSView?
    private let body = NSView()
    private var loops: [ObservationLoop] = []
    private var loadTask: Task<Void, Never>?

    init(environment: AppEnvironment, cardID: String) {
        self.environment = environment
        self.cardID = cardID
        let thumbnails = ReviewThumbnails(engine: environment.engine, cardID: cardID)
        self.thumbnails = thumbnails
        editor = ImportPhotoEditor(
            engine: environment.engine, cardID: cardID, toasts: environment.toasts, presets: environment.presets,
            unsavedEdits: environment.unsavedEdits
        ) { thumbnails.itemWasEdited($0) }
        state = ImportReviewState(cardID: cardID)
        super.init(nibName: nil, bundle: nil)
        state.mode = DevLaunchOptions.importStartsWithAll ? .grid : .oneByOne
        if let tab = DevLaunchOptions.importPanel {
            state.panelTab = tab
            state.drawerOpen = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    // No `isolated deinit`: the Swift runtime aborts in one that an autorelease pool runs inside a
    // main-actor task. `ImportRootView` owns the key monitor.
    deinit {
        loadTask?.cancel()
    }

    override func loadView() {
        let root = ImportRootView()
        root.onKey = { [weak self] event in self?.handleKey(event) ?? false }
        root.onLeaveWindow = { [weak self] in self?.fullScreen.back() }
        let bar = NSHostingView(rootView: ImportTopBar(
            environment: environment, state: state, editor: editor, actions: topBarActions()))
        bar.sizingOptions = []
        bar.safeAreaRegions = []
        let panel = NSHostingView(rootView: ImportSidePanel(state: state, editor: editor))
        panel.sizingOptions = []
        panel.safeAreaRegions = []
        for view in [body, bar, panel] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        let columnTrailing = body.trailingAnchor.constraint(equalTo: root.trailingAnchor)
        let bodyTop = body.topAnchor.constraint(equalTo: root.topAnchor, constant: Theme.topBarHeight)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: body.trailingAnchor),
            bar.topAnchor.constraint(equalTo: root.topAnchor),
            bar.heightAnchor.constraint(equalToConstant: Theme.topBarHeight),
            body.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            columnTrailing,
            bodyTop,
            body.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            panel.topAnchor.constraint(equalTo: root.topAnchor),
            panel.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            panel.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            panel.widthAnchor.constraint(equalToConstant: Theme.panelWidth),
        ])
        loops.append(ObservationLoop { [weak panel, weak bar, state, fullScreen] in
            let isAlone = fullScreen.isAlone, showsPanel = state.showsPanel && !isAlone
            panel?.isHidden = !showsPanel
            columnTrailing.constant = showsPanel ? -Theme.panelWidth : 0
            bar?.isHidden = isAlone
            bodyTop.constant = isAlone ? 0 : Theme.topBarHeight
        })
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        loops.append(ObservationLoop { [weak self] in
            guard let self else { return }
            let page: Page = switch state.selection {
            case nil: .loading
            case let selection? where selection.items.isEmpty: .nothingNew
            default: state.mode == .grid ? .grid : .oneByOne
            }
            show(page)
        })
        loops.append(ObservationLoop { [weak self] in
            guard let self else { return }
            showAlbumList(state.pickerOpen)
        })
        loops.append(ObservationLoop { [weak self] in
            guard let self else { return }
            let isAlone = fullScreen.isAlone
            guard let photo, photo.isAlone != isAlone else { return }
            photo.isAlone = isAlone
            // A field of the panel had the keys.
            view.window?.makeFirstResponder(nil)
        })
        load()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        DevLaunchOptions.showAlone(fullScreen)
    }

    // MARK: Loading

    private func load() {
        loadTask?.cancel()
        state.loadError = nil
        let engine = environment.engine
        let cardID = cardID
        loadTask = Task { [weak self] in
            do {
                let items = try await engine.reviewItems(cardID: cardID)
                guard let self, !Task.isCancelled else { return }
                let selection = DevLaunchOptions.review(items, state: state)
                if let earlier = environment.leftReview(cardID: cardID) { selection.resume(earlier) }
                environment.keepReview(selection, cardID: cardID)
                state.selection = selection
            } catch {
                guard let self, !Task.isCancelled else { return }
                state.loadError = error.localizedDescription
            }
        }
    }

    // MARK: Pages

    private func show(_ page: Page) {
        guard page != self.page else { return }
        self.page = page
        pageView?.removeFromSuperview()
        let view: NSView
        switch (page, state.selection) {
        case (.nothingNew, _):
            view = hosting(NothingNewPage(
                environment: environment, state: state, clean: { [weak self] in self?.cleanCard() },
                done: { [weak self] in self?.close() }))
        case (.grid, let selection?):
            view = hosting(ImportGrid(
                selection: selection, state: state, thumbnails: thumbnails, card: card,
                open: { [weak self] id in
                    selection.show(id)
                    self?.state.mode = .oneByOne
                },
                clean: { [weak self] in self?.cleanCard() }))
        case (.oneByOne, let selection?):
            let photo = OneByOneView(
                selection: selection, state: state, thumbnails: thumbnails, card: card, editor: editor,
                importNow: { [weak self] in self?.importNow() }, done: { [weak self] in self?.close() })
            photo.fullScreen = fullScreen
            view = photo
        default:
            view = hosting(ImportLoadingPage(state: state) { [weak self] in self?.load() })
        }
        pageView = view
        fill(body, with: view)
    }

    private func showAlbumList(_ visible: Bool) {
        guard visible != (albumList != nil) else { return }
        guard visible, let selection = state.selection else {
            albumList?.removeFromSuperview()
            albumList = nil
            return
        }
        let list = hosting(CardAlbumList(environment: environment, selection: selection) { [weak self] in
            self?.state.pickerOpen = false
        })
        albumList = list
        fill(view, with: list)
    }

    private func hosting(_ content: some View) -> NSView {
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        host.safeAreaRegions = []
        return host
    }

    private func fill(_ parent: NSView, with child: NSView) {
        child.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            child.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            child.topAnchor.constraint(equalTo: parent.topAnchor),
            child.bottomAnchor.constraint(equalTo: parent.bottomAnchor),
        ])
    }

    private var card: CardSummary? {
        environment.cards.first { $0.id == cardID }
    }

    // MARK: Actions

    private func topBarActions() -> ImportTopBar.Actions {
        ImportTopBar.Actions(
            close: { [weak self] in self?.close() },
            setMode: { [weak self] mode in self?.setMode(mode) },
            toggle: { [weak self] tab in
                guard let self else { return }
                state.togglePanel(tab, model: editor.model)
            },
            importNow: { [weak self] in self?.importNow() },
            addToAlbum: { [weak self] in self?.state.pickerOpen = true })
    }

    private func close() {
        environment.route = .library(SearchQuery())
    }

    private func setMode(_ mode: ImportReviewState.Mode) {
        state.pickerOpen = false
        if mode == .grid {
            state.closePanel(model: editor.model)
        } else if let selection = state.selection,
                  let first = selection.items.first(where: { selection.selected.contains($0.id) }) {
            // Open one by one at the first selected photo, when there is one.
            selection.show(first.id)
        }
        state.mode = mode
    }

    /// Starts the import and goes to the library; the circle in the sidebar counts the files.
    func importNow(withoutUnsavedEdits: Bool = false) {
        guard let selection = state.selection, selection.keptCount > 0, !state.starting else { return }
        photo?.video.stop()
        // An edit after the last save would not be in the import: Undo of a reset is over. Undo of a deleted preset is not.
        environment.toasts.dismissEdit()
        state.starting = true
        Task { [weak self, environment, editor, cardID, card] in
            let outcome = await ImportStart.run(
                engine: environment.engine, cardID: cardID, card: card, selection: selection, editor: editor,
                withoutUnsavedEdits: withoutUnsavedEdits)
            self?.state.starting = false
            switch outcome {
            case .started(let session):
                environment.beginImport(session)
                // The user may have gone somewhere else while the import started.
                if environment.route == .importReview(cardID: cardID) { environment.route = .library(SearchQuery()) }
            case .unsavedEdits(let names):
                guard let self else { return environment.toasts.show("Nothing is imported. " + ImportTexts.unsavedEdits(names)) }
                askAboutUnsavedEdits(names)
            case .failed(let message):
                guard let self else { return environment.toasts.show("The import could not start. " + message) }
                showAlert("The import could not start.", message)
            }
        }
    }

    private func askAboutUnsavedEdits(_ names: [String]) {
        showAlert(
            ImportTexts.unsavedEdits(names), "Nothing is imported yet.",
            buttons: [
                AlertButton("Try again") { [weak self] in self?.importNow() },
                AlertButton("Cancel"),
                AlertButton(ImportTexts.importWithout(names.count)) { [weak self] in
                    self?.importNow(withoutUnsavedEdits: true)
                },
            ])
    }

    /// "Clean card": the clean-card sheet for the files on this card that pass the gate.
    private func cleanCard() {
        photo?.video.stop()
        environment.beginImport(ImportSession.cleanOnly(cardID: cardID, card: card))
        environment.route = .backup
    }

    private struct AlertButton {
        var title: String
        var action: @MainActor () -> Void

        init(_ title: String, action: @escaping @MainActor () -> Void = {}) {
            self.title = title
            self.action = action
        }
    }

    private func showAlert(_ message: String, _ information: String, buttons: [AlertButton] = [AlertButton("OK")]) {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = information
        for button in buttons { alert.addButton(withTitle: button.title) }
        func act(_ response: NSApplication.ModalResponse) {
            let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
            if buttons.indices.contains(index) { buttons[index].action() }
        }
        if let window = view.window {
            alert.beginSheetModal(for: window) { response in MainActor.assumeIsolated { act(response) } }
        } else {
            act(alert.runModal())
        }
    }

    // MARK: Keys

    /// The edit that ⌘Z is about; nil while nothing can change.
    var openEdit: EditPanelModel? {
        state.mode == .oneByOne && !state.starting && !fullScreen.isAlone ? editor.model : nil
    }

    /// True when the key was used.
    private func handleKey(_ event: NSEvent) -> Bool {
        guard event.window === view.window, view.window?.attachedSheet == nil, !view.isHiddenOrHasHiddenAncestor else {
            return false
        }
        // Typing in a text field (the name of an album) keeps its keys.
        if view.window?.firstResponder is NSTextView { return false }
        // While the import starts, nothing changes any more.
        guard let selection = state.selection, !selection.items.isEmpty, !state.starting else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control])
        let character = event.charactersIgnoringModifiers?.lowercased()
        let isAlone = fullScreen.isAlone
        if isAlone, !modifiers.isEmpty { return false }
        if modifiers == .command, event.type == .keyDown {
            return handleCommand(character, shift: event.modifierFlags.contains(.shift), selection: selection)
        }
        guard modifiers.isEmpty else { return false }
        let editing = state.mode == .oneByOne && state.drawerOpen && state.panelTab == .edit
        if character == "\\", editing || isAlone, let model = editor.model, case .ready = editor.source, !model.holdsPhoto {
            model.beforeKey(down: event.type == .keyDown, keepsCrop: photo?.isZoomed == true)
            return true
        }
        guard event.type == .keyDown else { return false }
        if isAlone { return handleAlone(event) }
        switch event.keyCode {
        case 49:  // Space
            // Holding the key down plays or pauses once.
            if let photo, photo.video.item != nil {
                if !event.isARepeat { photo.video.toggle() }
                return true
            }
            if !event.isARepeat { setMode(state.mode == .grid ? .oneByOne : .grid) }
            return true
        case 53:  // Esc
            if state.pickerOpen {
                state.pickerOpen = false
            } else if state.mode == .oneByOne, let model = editor.model, model.isCropping {
                model.cancelCrop()
            } else if state.mode == .oneByOne, let model = editor.model, model.isDrawing {
                model.cancelDrawing()
            } else if let edit = openEdit, edit.activePicker != nil {
                edit.picker = nil
            } else if state.mode == .oneByOne, state.drawerOpen {
                state.closePanel(model: editor.model)
            } else if state.mode == .grid, !selection.selected.isEmpty {
                selection.clearSelection()
            } else {
                return false
            }
            return true
        default:
            break
        }
        guard state.mode == .oneByOne else { return false }
        return handlePhotoKey(event, character: character, selection: selection)
    }

    /// The keys that need nothing around the photo. The others do nothing, without a sound.
    private func handleAlone(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 53: fullScreen.back()
        case 123: photo?.look(by: -1)
        case 124: photo?.look(by: 1)
        case 49: if let photo, photo.video.item != nil, !event.isARepeat { photo.video.toggle() }
        default: break
        }
        return true
    }

    private func handleCommand(_ character: String?, shift: Bool, selection: ImportSelection) -> Bool {
        // The message on screen comes first, unless the photo changed after it: it names what ⌘Z takes back.
        if character == "z", !shift, environment.toasts.takesCommandZ(open: openEdit), environment.toasts.undo() { return true }
        // Not the pile either: the button is still down on a slider of this photo.
        if character == "z", openEdit?.isAdjusting == true { return true }
        if character == "z", let edit = openEdit, shift ? edit.canRedo : edit.canUndo {
            if shift { edit.redo() } else { edit.undo() }
            return true
        }
        switch (character, state.mode) {
        case ("z", .oneByOne) where !shift && selection.canUndo && editor.model?.holdsPhoto != true:
            selection.undo()
        case ("a", .grid):
            selection.selectAll()
        default:
            return false
        }
        return true
    }

    private func handlePhotoKey(_ event: NSEvent, character: String?, selection: ImportSelection) -> Bool {
        switch event.keyCode {
        case 123: photo?.look(by: -1)
        case 124: photo?.look(by: 1)
        case 36, 76:  // Return
            guard let model = editor.model, model.holdsPhoto else { return false }
            model.leaveModes()
        case _ where DeleteKey.matches(event):
            guard let model = editor.model, model.isDrawing else { return false }
            model.removeLastLine()
        default:
            switch character {
            // A held key decides once: the next photo needs its own look.
            case "s": if !event.isARepeat { photo?.decide(.skip) }
            case "k": if !event.isARepeat { photo?.decide(.keep) }
            case "i":
                guard selection.current != nil else { return false }
                state.togglePanel(.details, model: editor.model)
            case "e":
                guard editor.model != nil else { return false }
                state.togglePanel(.edit, model: editor.model)
            case "r":
                guard let model = editor.model, case .ready = editor.source, model.canCrop else { return false }
                state.panelTab = .edit
                state.drawerOpen = true
                if model.isCropping { model.applyCrop() } else { model.beginCrop() }
            default: return false
            }
        }
        return true
    }
}

/// The view state of an import review.
@MainActor
@Observable
final class ImportReviewState {
    enum Mode: Equatable {
        case grid, oneByOne
    }

    let cardID: String
    var selection: ImportSelection?
    var loadError: String?
    var mode = Mode.oneByOne
    /// The panel at the right of the one-by-one view: the editor or the details.
    var drawerOpen = false
    var panelTab = PhotoPanelTab.details
    /// The details of the photo on screen; `OneByOneView` loads them.
    var details: InfoDrawerModel?
    /// The add-to-album list for the selected photos.
    var pickerOpen = false
    /// The engine's status of this card: "Clean card" shows when files on it pass the gate.
    var cardStatus: CardImportStatus?
    /// True while "Import" waits for the engine.
    var starting = false { didSet { selection?.isLocked = starting } }

    init(cardID: String) {
        self.cardID = cardID
    }

    /// All photos and the last page have no panel.
    var showsPanel: Bool { drawerOpen && mode == .oneByOne && selection?.current != nil }

    /// The tab on screen; nil while the panel is closed. A video has only details.
    func shownTab(hasEditor: Bool) -> PhotoPanelTab? {
        guard drawerOpen else { return nil }
        return hasEditor ? panelTab : .details
    }

    /// Shows a tab of the panel. Leaving the Edit tab ends crop mode, as Done does, and Before.
    func showTab(_ tab: PhotoPanelTab, model: EditPanelModel?) {
        if tab == .details { endEditing(model) }
        panelTab = tab
    }

    /// I and E: opens the panel on `tab`, changes to it, or closes the panel when it shows it. A
    /// video (no `model`) has only Details.
    func togglePanel(_ tab: PhotoPanelTab, model: EditPanelModel?) {
        if shownTab(hasEditor: model != nil) == tab {
            closePanel(model: model)
        } else {
            showTab(tab, model: model)
            drawerOpen = true
        }
    }

    func closePanel(model: EditPanelModel?) {
        endEditing(model)
        drawerOpen = false
    }

    /// Without the Edit tab the photo shows its edit: no crop mode, no lines and no Before.
    private func endEditing(_ model: EditPanelModel?) {
        model?.leaveModes()
        model?.showBefore(false)
    }
}

/// The root view of the import review: the window background, and the keys while the view is in a
/// window.
private final class ImportRootView: NSView {
    /// True when the key was used.
    var onKey: ((NSEvent) -> Bool)?
    var onLeaveWindow: (() -> Void)?
    private var keyMonitor: Any?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.background.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                let handled = MainActor.assumeIsolated { self?.onKey?(event) ?? false }
                return handled ? nil : event
            }
        } else if window == nil, let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
            onLeaveWindow?()
        }
    }
}
