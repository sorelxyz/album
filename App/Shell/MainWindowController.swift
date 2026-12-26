import AppKit
import RollCore
import SwiftUI

/// The one main window: the sidebar at the left, the top bar with the search field, and the page of the current route
/// below it. The photo view and the importer cover the whole window.
@MainActor
final class MainWindowController: NSWindowController {
    private let environment: AppEnvironment
    private let search: SearchModel
    private var shell: ShellState { environment.shell }

    private let shellView = ShellView()
    private let contentContainer = NSView()
    private var contentLeading: NSLayoutConstraint?
    private var contentTop: NSLayoutConstraint?
    private var sidebarWidth: NSLayoutConstraint?
    private let sidebarHost: NSHostingView<Sidebar>
    private let topBarHost: NSHostingView<TopBar>
    private let tipHost: SidebarTipHost
    private var circleLoop: ObservationLoop?
    private let toastHost: NSHostingView<ToastView>
    private var messageBottom: NSLayoutConstraint?
    private var messageTop: NSLayoutConstraint?
    private var messageLoop: ObservationLoop?
    /// The bar of the chosen photos.
    private var bottomBar: BottomBar?
    private var bottomBarLoop: ObservationLoop?
    private var albumListHost: NSHostingView<AlbumList>?
    private var shareSheetHost: NSHostingView<ShareSheet>?
    private var shareSheetPrompt: SharePrompt?
    private var shareSheetLoop: ObservationLoop?
    private var exportHost: NSHostingView<ExportSidePanel>?
    private var exportModel: ExportModel?
    private var exportLoop: ObservationLoop?
    /// The right edges of the page and the top bar: they make room for "Save as JPG".
    private var besideExport: [NSLayoutConstraint] = []
    private var searchHost: NSHostingView<SearchPanel>?
    private var approvalHost: NSHostingView<HelperApprovalBanner>?
    private var failureHost: NSHostingView<EngineFailureBanner>?
    private var approvalLoop: ObservationLoop?
    private var failureLoop: ObservationLoop?
    private var failureReason: String?

    private enum ContentKey: Equatable {
        case library, collection(String), person(Int64), collections, people
        case importReview(String), backup, settings
        case recentlyDeleted
    }

    private var contentKey: ContentKey?
    private var contentController: NSViewController?
    private var photoController: PhotoViewController?
    /// The way of the open photo into its page, or of the last one out of it.
    private var passage: PhotoPassage?
    private var routeLoop: ObservationLoop?
    private var sidebarLoop: ObservationLoop?
    private var albumListLoop: ObservationLoop?
    private var searchLoop: ObservationLoop?
    private var searchRouteLoop: ObservationLoop?
    private var searchRequestLoop: ObservationLoop?
    private var searchRequest = 0
    private var firstRunLoop: ObservationLoop?
    private var firstRunHost: StartHost?
    private var firstRunHostKind: SetupOverlay?
    /// The bar of a Mac that only shows the library, and its question.
    private var recoveryShell: RecoveryShell?

    /// What covers the window: the first run, or only the recovery step of new keys made in
    /// the settings (it covers the sidebar, so the user cannot leave the unconfirmed key). The pages that bring a library
    /// back are in front of the first run that opened them.
    private enum SetupOverlay: Equatable {
        case firstRun, recovery
        case bringBack(ObjectIdentifier)
    }
    /// The drop highlight while files are dragged over the window, and the looking state after a drop.
    private var dropHost: NSHostingView<DropHighlight>?
    private var dragging = false
    private var lookingLoop: ObservationLoop?

    init(environment: AppEnvironment) {
        self.environment = environment
        search = SearchModel(environment: environment)
        sidebarHost = NSHostingView(rootView: Sidebar(environment: environment))
        topBarHost = NSHostingView(rootView: TopBar(environment: environment, search: search))
        tipHost = SidebarTipHost(rootView: SidebarTipView(environment: environment))
        toastHost = NSHostingView(rootView: ToastView(center: environment.toasts))

        let size = DevLaunchOptions.windowSize ?? CGSize(width: 1200, height: 800)
        let window = MainWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.toasts = environment.toasts
        window.pastes = environment.pastes
        window.title = AppName.full
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        // Room for five icons above the circle in the closed sidebar.
        window.minSize = NSSize(width: 720, height: 540)
        window.backgroundColor = Theme.background
        window.isMovableByWindowBackground = false
        window.titlebarSeparatorStyle = .none
        window.toolbarStyle = .unified
        super.init(window: window)
        window.undoTarget = { [weak self] in self?.undoTarget ?? .window }
        if let open = DevLaunchOptions.sidebarOpen { shell.sidebarOpen = open }

        buildViews()
        window.contentView = shellView
        window.setContentSize(size)
        window.center()
        if DevLaunchOptions.windowSize == nil { window.setFrameAutosaveName("RollMainWindow") }

        routeLoop = ObservationLoop { [weak self] in
            guard let self else { return }
            apply(environment.route)
        }
        sidebarLoop = ObservationLoop { [weak self] in
            guard let self else { return }
            placeSidebar(width: shell.sidebarWidth)
        }
        circleLoop = ObservationLoop { [weak self] in
            guard let self else { return }
            shell.followBackup(environment.backupWords)
        }
        albumListLoop = ObservationLoop { [weak self] in
            guard let self else { return }
            setAlbumList(environment.albumPrompt)
        }
        shareSheetLoop = ObservationLoop { [weak self] in
            guard let self else { return }
            setShareSheet(environment.sharing.prompt)
        }
        exportLoop = ObservationLoop { [weak self] in
            guard let self else { return }
            setExportPanel(environment.photosToExport)
        }
        messageLoop = ObservationLoop { [weak self] in
            guard let self else { return }
            placeMessage(shell.messagePlace, aboveRow: shell.hasRowBelow, onBlack: shell.fullScreen.isAlone)
        }
        bottomBarLoop = ObservationLoop { [weak self] in
            guard let self else { return }
            let isUnderPhoto = if case .photo = environment.route { true } else { false }
            bottomBar?.show(shell.bottomBar)
            bottomBar?.pushesMessage(shell.bottomBar != nil && !isUnderPhoto)
        }
        installSearch()
        firstRunLoop = ObservationLoop { [weak self] in
            guard let self else { return }
            updateFirstRun()
        }
        approvalLoop = ObservationLoop { [weak self] in
            guard let self else { return }
            setApprovalBanner(visible: environment.helperNeedsApproval)
        }
        failureLoop = ObservationLoop { [weak self] in
            guard let self else { return }
            setFailureBanner(reason: environment.engineFailure ?? environment.helperProblem)
        }
        trafficLights = TrafficLights(window: window)
        shell.fullScreen.attach(window)
        lightsLoop = ObservationLoop { [weak self] in self?.showTrafficLights() }
        installDropTarget()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    // MARK: Views

    private func buildViews() {
        // Back to front: the page, the top bar, the sidebar, then what floats over them.
        for view in [contentContainer, topBarHost, sidebarHost, tipHost, toastHost] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            shellView.addSubview(view)
        }
        contentContainer.clipsToBounds = true
        // The SwiftUI content must never resize the window, and the title bar must not push it down.
        for host in [sidebarHost, topBarHost, tipHost, toastHost] as [any ShellHost] {
            host.sizingOptions = host === toastHost ? [.intrinsicContentSize] : []
            host.safeAreaRegions = []
        }

        let width = shell.sidebarWidth
        let leading = contentContainer.leadingAnchor.constraint(equalTo: shellView.leadingAnchor, constant: width)
        let top = contentContainer.topAnchor.constraint(equalTo: shellView.topAnchor, constant: Theme.topBarHeight)
        let sidebar = sidebarHost.widthAnchor.constraint(equalToConstant: width)
        (contentLeading, contentTop, sidebarWidth) = (leading, top, sidebar)
        // A banner pushes the message up (`keepToastAbove`).
        let toastBottom = toastHost.bottomAnchor.constraint(equalTo: shellView.bottomAnchor, constant: -22)
        toastBottom.priority = .defaultHigh
        besideExport = [contentContainer, topBarHost].map { $0.trailingAnchor.constraint(equalTo: shellView.trailingAnchor) }
        messageBottom = toastBottom
        messageTop = toastHost.topAnchor.constraint(equalTo: shellView.topAnchor, constant: (Theme.topBarHeight - ToastView.height) / 2)
        NSLayoutConstraint.activate(besideExport + [
            leading, top, sidebar,
            contentContainer.bottomAnchor.constraint(equalTo: shellView.bottomAnchor),

            sidebarHost.leadingAnchor.constraint(equalTo: shellView.leadingAnchor),
            sidebarHost.topAnchor.constraint(equalTo: shellView.topAnchor),
            sidebarHost.bottomAnchor.constraint(equalTo: shellView.bottomAnchor),

            tipHost.leadingAnchor.constraint(equalTo: shellView.leadingAnchor),
            tipHost.trailingAnchor.constraint(equalTo: shellView.trailingAnchor),
            tipHost.topAnchor.constraint(equalTo: shellView.topAnchor),
            tipHost.bottomAnchor.constraint(equalTo: shellView.bottomAnchor),

            topBarHost.leadingAnchor.constraint(equalTo: sidebarHost.trailingAnchor),
            topBarHost.topAnchor.constraint(equalTo: shellView.topAnchor),
            topBarHost.heightAnchor.constraint(equalToConstant: Theme.topBarHeight),

            toastHost.centerXAnchor.constraint(equalTo: shellView.centerXAnchor),
            toastBottom,
        ])
        bottomBar = BottomBar(in: shellView, over: contentContainer, below: toastHost)
        recoveryShell = RecoveryShell(environment: environment, root: shellView, topBar: topBarHost, contentTop: top)
    }

    private func placeMessage(_ place: ShellState.MessagePlace, aboveRow: Bool, onBlack: Bool) {
        let room = place == .aboveBox ? AIScreenLayout.roomForPageBox + 8 : aboveRow ? PhotoScreen.roomForRow + 8 : 22
        messageBottom?.constant = -room
        messageBottom?.isActive = place != .top
        messageTop?.isActive = place == .top
        toastHost.appearance = place == .top || onBlack ? NSAppearance(named: .darkAqua) : nil
    }

    // MARK: Sidebar

    /// Opens or closes the sidebar: the page moves with it.
    private func placeSidebar(width: CGFloat) {
        guard let sidebarWidth, sidebarWidth.constant != width else { return }
        Motion.move.animate {
            sidebarWidth.animator().constant = width
            if showsSidebar { contentLeading?.animator().constant = width }
        }
    }

    // MARK: Routes

    private var showsSidebar = true
    private var trafficLights: TrafficLights?
    private var lightsLoop: ObservationLoop?

    private func apply(_ route: Route) {
        // While an import of this card is backing up (or its clean-card sheet is open), the
        // card tab shows the backup screen (also when a drop came after its copy: its session was parked). After a
        // cancel, and when photos are left that the user did not skip, it opens the review.
        if case .importReview(let cardID) = route, environment.cardShowsBackup(cardID) {
            environment.route = .backup
            return
        }
        if case .photo(let assetID, let context) = route {
            showPhoto(assetID: assetID, context: context)
            return
        }
        hidePhoto()
        let key = contentKey(for: route)
        if key != contentKey {
            setContent(makeContent(for: route), key: key)
            if case .person(let id) = route { shell.pageActions = AnyView(PersonActions(environment: environment, personID: id)) }
            if case .collection(let name) = route { shell.pageActions = AnyView(AlbumActions(environment: environment, album: name)) }
        } else if case .library(let query) = route, let library = contentController as? LibraryViewController {
            library.setQuery(query)
        }

        let full = if case .importReview = route { true } else { false }
        setChrome(visible: !full)
    }

    /// The sidebar and the top bar are away in the importer. There, and on the page of a photo (`cover`), the traffic lights
    /// are three grey dots.
    private func setChrome(visible: Bool) {
        // `placeSidebar` moves the page when the sidebar opens or closes: a second change here would make it jump.
        if visible != showsSidebar { contentLeading?.constant = visible ? shell.sidebarWidth : 0 }
        showsSidebar = visible
        sidebarHost.isHidden = !visible
        topBarHost.isHidden = !visible
        tipHost.isHidden = !visible
        recoveryShell?.place(showsTopBar: visible)
        if !visible { shell.hideTip() }
        showTrafficLights()
    }

    /// The traffic lights are always in front, so the open search dims them with the page, or takes them away when its
    /// panel is over them.
    private func showTrafficLights() {
        let fullScreen = shell.fullScreen
        trafficLights?.look = TrafficLights.look(
            showsSidebar: showsSidebar && photoController == nil, isCovered: search.isPresented && search.coversTrafficLights,
            isAlone: fullScreen.isAlone, isFull: fullScreen.isFull, isMoving: fullScreen.isMoving,
            isOnBlack: shell.messagePlace == .top)
        trafficLights?.isDimmed = search.isOpen
    }

    private func contentKey(for route: Route) -> ContentKey {
        switch route {
        case .library, .photo: .library
        case .collection(let name): .collection(name)
        case .person(let id): .person(id)
        case .collections: .collections
        case .people: .people
        case .importReview(let cardID): .importReview(cardID)
        case .backup: .backup
        case .settings: .settings
        case .recentlyDeleted: .recentlyDeleted
        }
    }

    private func makeContent(for route: Route) -> NSViewController {
        switch route {
        case .library(let query), .photo(_, let query):
            return library(query: query, isFilter: true)
        case .collection(let name):
            return library(query: SearchQuery(tokens: [.collection(name)]))
        case .person(let id):
            return library(query: SearchQuery(tokens: [.person(id)]))
        case .collections:
            return hosting(CollectionsView(environment: environment))
        case .people:
            return hosting(PeopleView(environment: environment))
        case .importReview(let cardID):
            return ImportReviewController(environment: environment, cardID: cardID)
        case .backup:
            return hosting(BackupProgressView(environment: environment))
        case .settings:
            return hosting(SettingsView(environment: environment))
        case .recentlyDeleted:
            return hosting(RecentlyDeletedView(environment: environment))
        }
    }

    private func library(query: SearchQuery, isFilter: Bool = false) -> LibraryViewController {
        LibraryViewController(environment: environment, query: query, isFilter: isFilter)
    }

    private func hosting(_ view: some View) -> NSViewController {
        let controller = NSHostingController(rootView: view)
        // The window sets its own size; the SwiftUI content must not change it, and it starts below the title bar.
        controller.sizingOptions = []
        controller.safeAreaRegions = []
        return controller
    }

    /// The old page goes at once, so that no click and no key can reach it. The next one fades in where it stands.
    private func setContent(_ controller: NSViewController, key: ContentKey) {
        let isFirst = contentController == nil
        contentController?.view.removeFromSuperview()
        contentController = controller
        contentKey = key
        // The next page sets its own actions.
        shell.pageActions = nil
        shell.bottomBar = nil
        closeExportPanel()
        let view = controller.view
        view.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            view.topAnchor.constraint(equalTo: contentContainer.topAnchor),
            view.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
        ])
        guard !isFirst else { return }
        if let library = controller as? LibraryViewController {
            // It is empty until its photos are read.
            library.onFirstContent = { [weak view] in view.map(Self.fadeIn) }
        } else {
            Self.fadeIn(view)
        }
    }

    /// Only on the layer: the view is there at once for clicks and keys, and nothing can leave it invisible.
    private static func fadeIn(_ page: NSView) {
        page.wantsLayer = true
        page.layer?.add(Motion.appear.layer("opacity", from: 0, to: 1), forKey: fadeKey)
    }

    static let fadeKey = "appear"

    private func showPhoto(assetID: Int64, context: SearchQuery) {
        if let photoController {
            photoController.show(assetID: assetID, context: context)
            return
        }
        closeExportPanel()
        // Keep the grid below (hidden) so Esc returns to the same place.
        if contentController == nil {
            setContent(library(query: context), key: .library)
        }
        let controller = PhotoViewController(environment: environment, assetID: assetID, context: context)
        photoController = controller
        let before = passage, passage = PhotoPassage(page: controller, in: shellView)
        self.passage = passage
        let view = controller.view
        view.translatesAutoresizingMaskIntoConstraints = false
        shellView.addSubview(view, positioned: .below, relativeTo: toastHost)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: shellView.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: shellView.trailingAnchor),
            view.topAnchor.constraint(equalTo: shellView.topAnchor),
            view.bottomAnchor.constraint(equalTo: shellView.bottomAnchor),
        ])
        // The page has the keys at once. The photo grows out of its tile below it.
        window?.makeFirstResponder(view)
        shell.hideTip()
        showTrafficLights()
        passage.open(from: grid(showing: context), after: before) { [weak self] in self?.cover(true) }
    }

    /// The page goes back over the grid, which has the keys at once.
    private func hidePhoto() {
        guard let photoController, let passage else { return }
        self.photoController = nil
        cover(false)
        (contentController as? LibraryViewController)?.focusGrid()
        // Another page can come in the place of the grid: a person, an album or a search from the details.
        let library = contentKey(for: environment.route) == contentKey ? grid(showing: photoController.context) : nil
        passage.close(to: library) { [weak self, weak passage] in
            if self?.passage === passage { self?.passage = nil }
        }
    }

    /// The grid below, when it shows these photos.
    private func grid(showing query: SearchQuery) -> LibraryViewController? {
        (contentController as? LibraryViewController).flatMap { $0.query == query ? $0 : nil }
    }

    /// The page of a photo is over everything. What is below keeps its place and its size, so that the grid is as it was.
    private func cover(_ covers: Bool) {
        for view in [contentContainer, sidebarHost, topBarHost, tipHost] as [NSView] { view.isHidden = covers }
        bottomBar?.isCovered = covers
        recoveryShell?.cover(covers)
        // The pointer can be on an icon since the photo opened, and a view that is away does not tell when it leaves.
        if covers { shell.hideTip() }
    }

    // MARK: First run

    /// Shows the first run over the whole window when the engine has no keys or destinations
    /// (once its setup state is known), until the user finishes it or chooses "Set up later".
    /// Not while the helper waits for approval: the engine cannot answer yet.
    private func updateFirstRun() {
        let holdsKey = environment.keysSetup.holdsUnconfirmedKey
        if !environment.showsFirstRun, !environment.firstRunPostponed, !holdsKey, environment.opensFirstRun {
            environment.showsFirstRun = true
        }
        let flow = environment.recovery.flow
        let kind: SetupOverlay? = flow.map { .bringBack(ObjectIdentifier($0)) }
            // Its pages are about what is missing, so it waits until the engine said that.
            ?? (environment.showsFirstRun && environment.setup != nil ? .firstRun : (holdsKey ? .recovery : nil))
        let previous = firstRunHost
        if kind != firstRunHostKind { firstRunHost = nil }
        firstRunHostKind = kind
        if let kind, firstRunHost == nil {
            let host: StartHost
            switch kind {
            case .firstRun: host = StartHost(FirstRunView(environment: environment))
            case .recovery: host = StartHost(RecoveryOverlay(model: environment.keysSetup, engine: environment.engine))
            case .bringBack:
                guard let flow else { return }
                host = StartHost(RecoveryView(environment: environment, flow: flow))
            }
            host.translatesAutoresizingMaskIntoConstraints = false
            shellView.addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: shellView.leadingAnchor),
                host.trailingAnchor.constraint(equalTo: shellView.trailingAnchor),
                host.topAnchor.constraint(equalTo: shellView.topAnchor),
                host.bottomAnchor.constraint(equalTo: shellView.bottomAnchor),
            ])
            if previous != nil { host.fadeIn() }
            firstRunHost = host
        }
        if let previous, previous !== firstRunHost { previous.leave(isCovered: firstRunHost != nil) }
    }

    /// A message, with its Undo, is above a banner and not under it.
    private func keepToastAbove(_ banner: NSView) -> NSLayoutConstraint {
        toastHost.bottomAnchor.constraint(lessThanOrEqualTo: banner.topAnchor, constant: -10)
    }

    // MARK: Helper approval

    /// One line at the bottom while macOS waits for the user to allow the helper in Login Items.
    private func setApprovalBanner(visible: Bool) {
        if visible, approvalHost == nil {
            let host = NSHostingView(rootView: HelperApprovalBanner(environment: environment))
            host.sizingOptions = [.intrinsicContentSize]
            host.safeAreaRegions = []
            host.translatesAutoresizingMaskIntoConstraints = false
            shellView.addSubview(host)
            NSLayoutConstraint.activate([
                host.centerXAnchor.constraint(equalTo: contentContainer.centerXAnchor),
                host.bottomAnchor.constraint(equalTo: shellView.bottomAnchor, constant: -16),
                keepToastAbove(host),
            ])
            bottomBar?.keep(above: host)
            approvalHost = host
        } else if !visible, let approvalHost {
            approvalHost.removeFromSuperview()
            self.approvalHost = nil
        }
    }

    /// The reason at the bottom of the window when the engine could not start, or when the helper did not
    /// start (`AppEnvironment.helperProblem`).
    private func setFailureBanner(reason: String?) {
        guard reason != failureReason else { return }
        failureHost?.removeFromSuperview()
        failureHost = nil
        failureReason = reason
        guard let reason else { return }
        let host = NSHostingView(rootView: EngineFailureBanner(reason: reason))
        host.sizingOptions = [.intrinsicContentSize]
        host.safeAreaRegions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        shellView.addSubview(host)
        NSLayoutConstraint.activate([
            host.centerXAnchor.constraint(equalTo: contentContainer.centerXAnchor),
            host.bottomAnchor.constraint(equalTo: shellView.bottomAnchor, constant: -16),
            host.widthAnchor.constraint(lessThanOrEqualTo: contentContainer.widthAnchor, constant: -40),
            keepToastAbove(host),
        ])
        bottomBar?.keep(above: host)
        failureHost = host
    }

    // MARK: Add to album

    /// The add-to-album list over the whole window.
    private func setAlbumList(_ prompt: AlbumPrompt?) {
        guard let prompt else {
            guard let host = albumListHost else { return }
            host.removeFromSuperview()
            albumListHost = nil
            if let photoController {
                window?.makeFirstResponder(photoController.view)
            } else {
                (contentController as? LibraryViewController)?.focusGrid()
            }
            return
        }
        guard albumListHost == nil else {
            albumListHost?.rootView = AlbumList(environment: environment, prompt: prompt)
            return
        }
        let host = NSHostingView(rootView: AlbumList(environment: environment, prompt: prompt))
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        shellView.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: shellView.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: shellView.trailingAnchor),
            host.topAnchor.constraint(equalTo: shellView.topAnchor),
            host.bottomAnchor.constraint(equalTo: shellView.bottomAnchor),
        ])
        albumListHost = host
    }

    // MARK: Share

    /// The share sheet over the whole window.
    private func setShareSheet(_ prompt: SharePrompt?) {
        guard prompt != shareSheetPrompt else { return }
        shareSheetPrompt = prompt
        shareSheetHost?.removeFromSuperview()
        shareSheetHost = nil
        guard let prompt else {
            (contentController as? LibraryViewController)?.focusGrid()
            return
        }
        let host = NSHostingView(rootView: ShareSheet(environment: environment, prompt: prompt))
        // ⌘K waits until it closes.
        host.identifier = WindowPanels.identifier
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        shellView.addSubview(host, positioned: .below, relativeTo: toastHost)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: shellView.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: shellView.trailingAnchor),
            host.topAnchor.constraint(equalTo: shellView.topAnchor),
            host.bottomAnchor.constraint(equalTo: shellView.bottomAnchor),
        ])
        shareSheetHost = host
        // The grid below must not take the keys.
        window?.makeFirstResponder(host)
    }

    // MARK: Save as JPG

    /// The panel at the right for chosen photos of the library, from the top to the bottom of the window. The page and
    /// its bar move over, so the photos and the icon that closes it stay in view.
    private func setExportPanel(_ assetIDs: [Int64]) {
        guard assetIDs != exportModel?.assetIDs ?? [] else { return }
        exportModel?.close()
        exportModel = nil
        guard !assetIDs.isEmpty else {
            exportHost?.removeFromSuperview()
            exportHost = nil
            placeBesideExport()
            if photoController == nil { (contentController as? LibraryViewController)?.focusGrid() }
            return
        }
        let close: () -> Void = { [weak self] in self?.closeExportPanel() }
        let model = ExportModel(assetIDs: assetIDs, environment: environment) { [weak self] in
            // A save that ends after other photos were chosen leaves their panel alone.
            if self?.environment.photosToExport == assetIDs { close() }
        }
        exportModel = model
        let panel = ExportSidePanel(model: model, close: close)
        guard exportHost == nil else {
            exportHost?.rootView = panel
            return
        }
        let host = NSHostingView(rootView: panel)
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        shellView.addSubview(host, positioned: .below, relativeTo: tipHost)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: topBarHost.trailingAnchor),
            host.widthAnchor.constraint(equalToConstant: Theme.panelWidth),
            host.topAnchor.constraint(equalTo: shellView.topAnchor),
            host.bottomAnchor.constraint(equalTo: shellView.bottomAnchor),
        ])
        exportHost = host
        shellView.layoutSubtreeIfNeeded()
        placeBesideExport()
    }

    private func placeBesideExport() {
        Motion.move.animate {
            for edge in besideExport { edge.animator().constant = exportHost == nil ? 0 : -Theme.panelWidth }
        }
    }

    private func closeExportPanel() {
        if !environment.photosToExport.isEmpty { environment.photosToExport = [] }
    }

    // MARK: Search

    private func installSearch() {
        searchLoop = ObservationLoop { [weak self] in
            guard let self else { return }
            setSearchPanel(open: search.isOpen, presented: search.isPresented)
            showTrafficLights()
        }
        searchRouteLoop = ObservationLoop { [weak self] in
            guard let self else { return }
            let route = environment.route
            let hidesTopBar = switch route {
            case .photo, .importReview: true
            default: false
            }
            search.routeDidChange(to: route, hidesTopBar: hidesTopBar)
        }
        searchRequestLoop = ObservationLoop { [weak self] in
            guard let self, environment.searchFocusRequest != searchRequest else { return }
            searchRequest = environment.searchFocusRequest
            search.open()
        }
        if let steps = DevLaunchOptions.searchSteps { DevLaunchOptions.run(steps, in: search) }
    }

    /// The open search over the whole window. It stays for its closing motion, but the page has the keyboard at once.
    private func setSearchPanel(open: Bool, presented: Bool) {
        if !open, let searchHost, let responder = window?.firstResponder as? NSView, responder.isDescendant(of: searchHost) {
            if let library = contentController as? LibraryViewController {
                library.focusGrid()
            } else {
                window?.makeFirstResponder(nil)
            }
        }
        guard presented else {
            searchHost?.removeFromSuperview()
            searchHost = nil
            return
        }
        guard searchHost == nil else { return }
        let host = SearchPanelHost(rootView: SearchPanel(environment: environment, model: search))
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        shellView.addSubview(host, positioned: .below, relativeTo: toastHost)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: shellView.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: shellView.trailingAnchor),
            host.topAnchor.constraint(equalTo: shellView.topAnchor),
            host.bottomAnchor.constraint(equalTo: shellView.bottomAnchor),
        ])
        searchHost = host
        // The field takes the keyboard now, so that no letter after ⌘K is lost.
        shellView.layoutSubtreeIfNeeded()
    }

    // MARK: - Import cancel and drag-in

    /// Photos and videos dragged from Finder onto the window import without the review.
    private func installDropTarget() {
        shellView.registerForDraggedTypes([.fileURL])
        shellView.dropTarget = ShellView.DropTarget(
            accepts: { [weak self] in self?.environment.acceptsFileDrops ?? false },
            highlight: { [weak self] on in
                self?.dragging = on
                self?.updateDropOverlay()
            },
            perform: { [weak self] urls in self?.importDropped(urls) })
        lookingLoop = ObservationLoop { [weak self] in
            guard let self else { return }
            _ = environment.lookingForDroppedFiles
            updateDropOverlay()
        }
    }

    /// A flat panel over the content while files are dragged over the window ("Drop to import"), and while the app
    /// looks for the photos and videos in a drop ("Looking for photos and videos…").
    private func updateDropOverlay() {
        let looking = environment.lookingForDroppedFiles
        let visible = dragging || looking
        let mode: DropHighlight.Mode = looking ? .looking : .dragging
        if visible, let dropHost {
            if dropHost.rootView.mode != mode { dropHost.rootView = DropHighlight(mode: mode) }
        } else if visible {
            let host = NSHostingView(rootView: DropHighlight(mode: mode))
            host.sizingOptions = []
            host.translatesAutoresizingMaskIntoConstraints = false
            shellView.addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
                host.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
                host.topAnchor.constraint(equalTo: contentContainer.topAnchor),
                host.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
            ])
            dropHost = host
        } else if !visible, let dropHost {
            dropHost.removeFromSuperview()
            self.dropHost = nil
        }
    }

    private func importDropped(_ urls: [URL]) {
        let environment = environment
        Task { [weak self] in
            let problem = await environment.importDroppedFiles(urls) { count in
                await self?.confirmLargeDrop(count) ?? false
            }
            guard let problem else { return }
            let alert = NSAlert()
            alert.messageText = "The import could not start."
            alert.informativeText = problem
            alert.addButton(withTitle: "OK")
            if let window = self?.window {
                alert.beginSheetModal(for: window) { _ in }
            } else {
                alert.runModal()
            }
        }
    }

    /// "Import 4,210 files?" with Import and Cancel.
    private func confirmLargeDrop(_ count: Int) async -> Bool {
        let alert = NSAlert()
        alert.messageText = BackupTexts.largeDropTitle(count)
        alert.informativeText = BackupTexts.largeDropMessage
        alert.addButton(withTitle: "Import")
        alert.addButton(withTitle: "Cancel")
        guard let window else { return alert.runModal() == .alertFirstButtonReturn }
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    // MARK: Commands

    /// What ⌘Z is about on this page: the open photo, or what the window did last.
    private var undoTarget: MainWindow.UndoTarget {
        if let photoController { return .photo(photoController.openEdit) }
        if let review = contentController as? ImportReviewController { return .photo(review.openEdit) }
        return .window
    }

    /// ⌘K and ⌘F: opens the search over the page. It leaves the photo view and the importer, which have no top bar.
    /// The add-to-album list closes: it would stay over the search, and the grid below would get its keys. The first run
    /// and a person's panel stay, and the search does not open.
    func focusSearch() {
        guard firstRunHost == nil, let content = window?.contentView, !WindowPanels.isOpen(in: content) else { return }
        environment.albumPrompt = nil
        if case .photo = environment.route { environment.closePhoto() }
        if case .importReview = environment.route { environment.route = .library(SearchQuery()) }
        environment.focusSearch()
    }
}

/// Edit → Undo and ⌘Z take back the action of the message on screen, on every page and with any focus, then the last
/// change of the photo that is open, or else the last paste in the library. A change that is newer than the message comes
/// before it. While the user types, they undo the typing.
/// ⇧⌘Z does the same without the message and the paste.
final class MainWindow: NSWindow {
    enum UndoTarget {
        case window
        /// A photo is open; nil: there is nothing to change now. What was done on the page below it stays.
        case photo(EditPanelModel?)
    }

    weak var toasts: ToastCenter?
    weak var pastes: PasteHistory?
    var undoTarget: () -> UndoTarget = { .window }

    private var isTyping: Bool { firstResponder is NSText }
    private var undoesMessage: Bool {
        guard !isTyping, let toasts else { return false }
        return if case .photo(let edit) = undoTarget() { toasts.takesCommandZ(open: edit) } else { toasts.takesCommandZ(open: nil) }
    }
    private var undoesPaste: Bool {
        if !isTyping, case .window = undoTarget() { pastes?.canUndo == true } else { false }
    }

    /// `NSWindow` has this action already, but does not declare it.
    @objc(undo:) func undoLast(_ sender: Any?) {
        if undoesMessage {
            toasts?.undo()
        } else if !isTyping, case .photo(let edit) = undoTarget() {
            edit?.undo()
        } else if undoesPaste {
            pastes?.undo()
        } else {
            (firstResponder?.undoManager ?? undoManager)?.undo()
        }
    }

    /// Also an action that `NSWindow` has already.
    @objc(redo:) func redoLast(_ sender: Any?) {
        if !isTyping, case .photo(let edit) = undoTarget() {
            edit?.redo()
        } else {
            (firstResponder?.undoManager ?? undoManager)?.redo()
        }
    }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let undoes = menuItem.action == #selector(undoLast(_:)), redoes = menuItem.action == #selector(redoLast(_:))
        if undoes, undoesMessage || undoesPaste { return true }
        if undoes || redoes, !isTyping, case .photo(let edit) = undoTarget() {
            return (undoes ? edit?.canUndo : edit?.canRedo) ?? false
        }
        return super.validateMenuItem(menuItem)
    }
}

/// The root view of the window: the background colour of the current appearance. It is also the drop target for
/// files from Finder (`dropTarget`).
private final class ShellView: NSView {
    /// What a drop of files does: whether the window takes it now, the highlight, and the import.
    struct DropTarget {
        var accepts: () -> Bool
        var highlight: (Bool) -> Void
        var perform: ([URL]) -> Void
    }

    var dropTarget: DropTarget?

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

    // MARK: Drop of files

    /// The file URLs on the dragging pasteboard.
    private static func fileURLs(_ info: any NSDraggingInfo) -> [URL] {
        let objects = info.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true])
        return (objects as? [URL]) ?? []
    }

    private func operation(_ info: any NSDraggingInfo) -> NSDragOperation {
        guard let dropTarget, dropTarget.accepts(), !Self.fileURLs(info).isEmpty else {
            dropTarget?.highlight(false)
            return []
        }
        dropTarget.highlight(true)
        return .copy
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { operation(sender) }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation { operation(sender) }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) { dropTarget?.highlight(false) }

    override func draggingEnded(_ sender: any NSDraggingInfo) { dropTarget?.highlight(false) }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        dropTarget?.accepts() == true
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        dropTarget?.highlight(false)
        let urls = Self.fileURLs(sender)
        guard let dropTarget, dropTarget.accepts(), !urls.isEmpty else { return false }
        dropTarget.perform(urls)
        return true
    }
}

/// The panel while files are dragged over the window. After the drop it says that the app looks for the photos and
/// videos (a large folder takes a moment).
struct DropHighlight: View {
    enum Mode: Equatable {
        case dragging, looking
    }

    var mode: Mode = .dragging

    var body: some View {
        VStack(spacing: 6) {
            Text(mode == .looking ? "Looking for photos and videos" : "Drop to import")
                .font(.system(size: 30, weight: .bold))
                .tracking(-1.05)
            Text("They are copied to this Mac and backed up.")
                .font(.system(size: 13.5))
                .foregroundStyle(Color.rollMuted)
        }
        .foregroundStyle(Color.rollInk)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .rollPanel()
        .padding(EdgeInsets(top: 0, leading: 12, bottom: 14, trailing: 14))
        .allowsHitTesting(false)
        .accessibilityElement(children: .combine)
    }
}

/// The parts of `NSHostingView` that the shell sets on views of different types.
@MainActor
private protocol ShellHost: NSView {
    var sizingOptions: NSHostingSizingOptions { get set }
    var safeAreaRegions: SafeAreaRegions { get set }
}

extension NSHostingView: ShellHost {}
