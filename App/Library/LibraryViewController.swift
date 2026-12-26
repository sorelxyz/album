import AppKit
import RollCore
import RollEngine
import SwiftUI

/// A library page: a headline that stays, one justified grid of photos below it, and the time line at the right.
///
/// It shows the results of one `SearchQuery` (the whole library, a search, an album or a person), re-queries when the
/// engine reports changed assets, zooms with pinch and the − and + keys, and opens the photo view on a click. The check
/// on a photo, ⌘-click and ⇧-click choose photos for the bar at the bottom of the window (`+Actions`).
final class LibraryViewController: NSViewController {
    private(set) var query: SearchQuery
    /// The library itself, and not the page of a person or an album: the bar at the top says the query.
    let isFilter: Bool

    let environment: AppEnvironment
    let layout = LibraryLayout()
    let scrollView = NSScrollView()
    let gridView = LibraryGridView()
    var content = LibraryContent()
    var selection = GridSelection()
    /// The tile under the pointer.
    var hovered: GridHit?
    /// The photo that is held down (`LibraryGridView.holdTime`).
    var held: Int?
    /// The selection box while it is drawn (`+Box`).
    var box: GridBox?
    let boxView = GridBoxView()
    let dragSource = AssetDragSource()

    private let headlineHost = NSHostingView(rootView: PageHeadline(title: ""))
    private(set) var headline = Headline()
    /// The line of the shown content. It counts every photo, so `show` makes it once and not each scroll event.
    private var pageHeadline = Headline()
    let timeline = TimelineModel()
    private var timelineHost: TimelineHost?
    private var emptyHost: NSHostingView<EmptyState>?
    /// The library before its first photo. It has no headline: the logo is alone.
    private var firstPhotosHost: NSHostingView<EmptyLibraryView>?

    private var loop: ObservationLoop?
    /// The photo that is on its way between its tile and its page.
    var away: Int64? {
        didSet {
            guard away != oldValue else { return }
            for case let cell as PhotoCell in gridView.visibleItems() {
                guard let item = gridView.indexPath(for: cell)?.item, content.assets.indices.contains(item) else { continue }
                cell.isAway = away != nil && content.assets[item].id == away
            }
        }
    }
    /// The photos with a dot.
    let notSafeYet = NotSafeYet()
    private var dotsLoop: ObservationLoop?
    /// Why photos wait for their files, as the visible tiles say it.
    private var shownReasons: [Int64: WaitingPhoto.Reason] = [:]
    private var loadTask: Task<Void, Never>?
    private var loadedRevision = -1
    private var loadedCatalog: ObjectIdentifier?
    private var loadedError: String?
    private var scrollToTop = false
    /// The user changed the photos of this page: when the engine tells of it, the photos glide to their new places.
    var glidesNext = false
    private var prefetchScheduled = false

    /// The size of the visible area that the grid is laid out for.
    private var placedSize = NSSize.zero
    /// The photo at the top of the view. It stays there when the window or the sidebar changes the width.
    private(set) var topAnchor: Anchor?
    private var isPlacing = false
    /// A jump of the time line: while its row is at the top, the headline says the month that was asked for. Two months
    /// can share a row.
    private var jumped: (row: Int, run: Int)?

    var pinch: PinchState?
    /// Where the row height is kept. Tests set their own.
    var zoomStore = UserDefaults.standard
    /// Tests answer it themselves.
    var confirmPaste: @MainActor (Int, NSWindow?, @escaping @MainActor () -> Void) -> Void = PasteConfirmation.ask
    private var devStateApplied = false
    /// The page has something to show for the first time (`MainWindowController.setContent`).
    var onFirstContent: (() -> Void)?

    init(environment: AppEnvironment, query: SearchQuery, isFilter: Bool = false) {
        self.environment = environment
        self.query = query
        self.isFilter = isFilter
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    var page: LibraryPage { LibraryPage(query) }

    /// Shows the results of another query (the search changed) from the top.
    func setQuery(_ newQuery: SearchQuery) {
        guard newQuery != query else { return }
        query = newQuery
        scrollToTop = true
        clearSelection()
        reload(environment.catalog)
    }

    // MARK: View

    /// The height of a `PageHeadline`. Fixed, so that the photos do not move when the words arrive.
    private static let headlineHeight: CGFloat = 49

    override func loadView() {
        let root = LibraryPageView()
        root.gridView = gridView
        layout.rowHeight = environment.libraryRowHeight

        gridView.collectionViewLayout = layout
        gridView.dataSource = self
        gridView.prefetchDataSource = self
        gridView.isSelectable = false
        gridView.backgroundColors = [.clear]
        gridView.focusRingType = .none
        gridView.register(PhotoCell.self, forItemWithIdentifier: PhotoCell.identifier)
        gridView.actions = self
        gridView.setAccessibilityLabel("Photos")

        scrollView.documentView = gridView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = false
        gridView.addGestureRecognizer(NSMagnificationGestureRecognizer(target: self, action: #selector(handlePinch(_:))))

        boxView.isHidden = true
        boxView.wantsLayer = true
        headlineHost.sizingOptions = []
        headlineHost.safeAreaRegions = []
        for view in [scrollView, headlineHost] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        root.addSubview(boxView, positioned: .above, relativeTo: scrollView)
        NSLayoutConstraint.activate([
            headlineHost.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            headlineHost.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -LibraryTimeline.width),
            headlineHost.topAnchor.constraint(equalTo: root.topAnchor),
            headlineHost.heightAnchor.constraint(equalToConstant: Self.headlineHeight),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: headlineHost.bottomAnchor),
            scrollView.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])

        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(visibleAreaChanged),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        timeline.jump = { [weak self] in self?.jump(toMonth: $0) }
        timeline.scrub = { [weak self] in self?.scroll(toPosition: $0) }
        view = root
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        loop = ObservationLoop { [weak self] in self?.followEnvironment() }
        dotsLoop = ObservationLoop { [weak self] in
            guard let self else { return }
            notSafeYet.follow(environment)
            showDots()
        }
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        focusGrid()
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        let size = scrollView.contentView.bounds.size
        guard size != placedSize else { return }
        place(keeping: size.width == placedSize.width ? nil : topAnchor)
    }

    /// Makes the grid the key view, so the keys reach it.
    func focusGrid() {
        view.window?.makeFirstResponder(gridView)
    }

    private func followEnvironment() {
        let revision = environment.libraryRevision
        let catalog = environment.catalog
        let rowHeight = environment.libraryRowHeight
        let catalogError = environment.catalogError
        if revision != loadedRevision || ObjectIdentifier(catalog) != loadedCatalog || catalogError != loadedError {
            loadedRevision = revision
            loadedError = catalogError
            loadedCatalog = ObjectIdentifier(catalog)
            reload(catalog)
        }
        if rowHeight != layout.rowHeight, pinch == nil {
            applyRowHeight(rowHeight, anchor: anchorAtViewportCentre())
        }
        let reasons = environment.recovery.waitingReasons
        if reasons != shownReasons {
            shownReasons = reasons
            for case let cell as PhotoCell in gridView.visibleItems() {
                guard let item = gridView.indexPath(for: cell)?.item, content.assets.indices.contains(item) else { continue }
                let asset = content.assets[item]
                cell.say(asset, waits: asset.id.flatMap { reasons[$0] }, isAway: content.isAway(asset))
            }
        }
    }

    /// The dots of the tiles on screen follow the backup.
    private func showDots() {
        let photos = notSafeYet.photos
        for case let cell as PhotoCell in gridView.visibleItems() {
            guard let item = gridView.indexPath(for: cell)?.item, content.assets.indices.contains(item) else { continue }
            cell.show(dot: photos.contains(content.assets[item].id), animated: true)
        }
    }

    // MARK: Data

    private func reload(_ catalog: Catalog) {
        loadTask?.cancel()
        let query = query
        loadTask = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try LibraryContent.load(query, from: catalog) }
            }.value
            guard let self, !Task.isCancelled else { return }
            switch result {
            case .success(let content):
                self.show(content)
            case .failure(let error):
                self.show(LibraryContent())
                self.showEmpty("The library could not be read", error.localizedDescription)
            }
        }
    }

    func show(_ newContent: LibraryContent) {
        var newContent = newContent
        newContent.setOpen(content.groups.open)
        let glides = glidesNext && !scrollToTop
        glidesNext = false
        if !scrollToTop, newContent.hasSameTiles(as: content) {
            refresh(newContent)
        } else if glides {
            glide { replace(with: newContent) }
        } else {
            replace(with: newContent)
        }
        if !devStateApplied, !newContent.assets.isEmpty, view.window != nil {
            devStateApplied = true
            DispatchQueue.main.async { DevLaunchOptions.apply(to: self) }
        }
    }

    /// Shows other photos. The photo at the top of the view and the chosen photos stay, both by asset id: a refresh
    /// (`.assetsChanged`: a face scan, an edit, a delete) does not move the user. A photo that went into a closed group is where
    /// the group is.
    func replace(with newContent: LibraryContent) {
        var anchor = scrollToTop ? nil : topAnchor
        if let old = anchor, content.assets.indices.contains(old.item) {
            let asset = content.assets[old.item], group = newContent.group(of: asset)
            anchor?.item = newContent.assets.firstIndex { $0.id == asset.id }
                ?? group.flatMap { group in newContent.assets.firstIndex { newContent.group(of: $0)?.id == group.id } }
                ?? min(old.item, newContent.assets.count - 1)
        }
        content = newContent
        pageHeadline = .page(query, content: newContent, isFilter: isFilter)
        scrollToTop = false
        showTiles(keeping: newContent.assets.isEmpty ? nil : anchor, scrollsToTop: anchor == nil)
        showWhenEmpty()
    }

    /// The same tiles: no tile is made again, so nothing blinks and a motion goes on. Only what stands on them can differ, and
    /// the picture after an edit.
    private func refresh(_ newContent: LibraryContent) {
        content = newContent
        pageHeadline = .page(query, content: newContent, isFilter: isFilter)
        for case let cell as PhotoCell in gridView.visibleItems() {
            guard let item = gridView.indexPath(for: cell)?.item, content.assets.indices.contains(item) else { continue }
            let asset = content.assets[item]
            cell.say(asset, waits: asset.id.flatMap { shownReasons[$0] }, isAway: content.isAway(asset))
            cell.mark(asset)
            cell.refresh(environment.thumbnails)
        }
        followScroll()
        selectionChanged()
        schedulePrefetch()
        showWhenEmpty()
    }

    private func showWhenEmpty() {
        if !content.assets.isEmpty {
            emptyHost?.isHidden = true
            showsFirstPhotos = false
        } else if let catalogError = environment.catalogError {
            showEmpty("The library could not be read", catalogError)
        } else if environment.catalogWaits {
            showEmpty(LibraryWords.waiting, nil)
        } else if page == .library {
            emptyHost?.isHidden = true
            showsFirstPhotos = true
        } else {
            let words = LibraryWords.empty(query, names: content.personNames)
            showEmpty(words.title, words.message)
        }
        onFirstContent?()
        onFirstContent = nil
    }

    /// The tiles of `content` changed. The chosen photos stay chosen when they still show.
    func showTiles(keeping anchor: Anchor?, scrollsToTop: Bool = false) {
        let hadPointer = hovered != nil
        (hovered, held) = (nil, nil)
        selection.keep(Set(content.assets.compactMap(\.id)))
        layout.aspects = content.aspects
        layout.tall = content.tall
        gridView.reloadData()
        if scrollsToTop { scroll(toY: 0) }
        place(keeping: anchor)
        if hadPointer { hover(at: view.window?.mouseLocationOutsideOfEventStream) }
        selectionChanged()
        schedulePrefetch()
    }

    /// The words that stand in place of the photos; nil while photos show.
    var emptyTitle: String? {
        showsFirstPhotos ? EmptyLibraryView.title : emptyHost.flatMap { $0.isHidden ? nil : $0.rootView.title }
    }

    private func showEmpty(_ title: String, _ message: String?) {
        showsFirstPhotos = false
        let state = EmptyState(title: title, message: message)
        if let emptyHost {
            emptyHost.rootView = state
            emptyHost.isHidden = false
            return
        }
        let host = NSHostingView(rootView: state)
        add(host, below: scrollView.topAnchor)
        emptyHost = host
    }

    /// The logo goes away with its page, so it does not turn behind the photos.
    private var showsFirstPhotos = false {
        didSet {
            guard showsFirstPhotos != oldValue else { return }
            headlineHost.isHidden = showsFirstPhotos
            firstPhotosHost?.removeFromSuperview()
            firstPhotosHost = nil
            guard showsFirstPhotos else { return }
            let host = NSHostingView(rootView: EmptyLibraryView())
            host.safeAreaRegions = []
            // In the middle of the window, not of the page below the top bar.
            add(host, below: view.topAnchor, offset: -Theme.topBarHeight)
            firstPhotosHost = host
        }
    }

    private func add<Content>(_ host: NSHostingView<Content>, below top: NSLayoutYAxisAnchor, offset: CGFloat = 0) {
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            host.topAnchor.constraint(equalTo: top, constant: offset),
            host.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor),
        ])
    }

    // MARK: Place

    /// A point of a photo that stays at a point of the view when the grid is laid out again.
    struct Anchor {
        var item: Int
        /// The point inside the photo, as a fraction of its height.
        var unitY: CGFloat
        /// The point in the visible area, from its top.
        var viewY: CGFloat
    }

    /// Lays the grid out for the size of the view, with room for the time line when the page needs one.
    func place(keeping anchor: Anchor?) {
        isPlacing = true
        defer { isPlacing = false }
        let size = scrollView.bounds.size
        // The length of the grid without a layout: full rows of `rowHeight`.
        let rows = content.length * layout.rowHeight / max(Double(size.width - LibraryTimeline.width), 100)
        let showsTimeline = LibraryTimeline.isUseful(
            months: content.months.count, contentHeight: rows * (layout.rowHeight + Double(Theme.gap)),
            viewHeight: Double(size.height))
        // The time line says where you are; the scroller would lie on it.
        scrollView.hasVerticalScroller = !showsTimeline
        layout.insets.right = showsTimeline ? LibraryTimeline.width : Theme.pageTrailing
        layout.arrange()
        jumped = nil
        placedSize = scrollView.contentView.bounds.size
        if let anchor { restore(anchor) }
        placeTimeline(visible: showsTimeline)
        topAnchor = anchor ?? anchorAtViewportTop()
        followScroll()
        anchorBox()
    }

    private func placeTimeline(visible: Bool) {
        guard visible else {
            timelineHost?.isHidden = true
            return
        }
        let height = Double(layout.photosHeight)
        // Beside a tall favourite, a photo of the lower line can be a little higher than the one before it.
        var position = 0.0
        let positions = content.months.map { month in
            position = max(position, Double(layout.frame(of: month.range.lowerBound)?.minY ?? 0) / height)
            return position
        }
        let made = LibraryTimeline(months: content.months.map(\.month), positions: positions)
        if made != timeline.timeline { timeline.timeline = made }
        if let timelineHost {
            timelineHost.isHidden = false
            return
        }
        let host = TimelineHost(rootView: TimelineBar(model: timeline))
        host.scrollView = scrollView
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host)
        NSLayoutConstraint.activate([
            host.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.widthAnchor.constraint(equalToConstant: LibraryTimeline.width),
            host.topAnchor.constraint(equalTo: view.topAnchor),
            host.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        timelineHost = host
    }

    func anchorAtViewportCentre() -> Anchor? {
        let visible = scrollView.documentVisibleRect
        return anchor(at: CGPoint(x: visible.midX, y: visible.midY))
    }

    private func anchorAtViewportTop() -> Anchor? {
        let visible = scrollView.documentVisibleRect
        guard visible.minY > 0 else { return nil }
        return anchor(at: CGPoint(x: visible.minX + 1, y: visible.minY + 1))
    }

    /// The photo nearest a point of the grid, and where the point is.
    func anchor(at point: CGPoint) -> Anchor? {
        guard let item = layout.item(nearest: point), let frame = layout.frame(of: item) else { return nil }
        return Anchor(
            item: item, unitY: min(max((point.y - frame.minY) / max(frame.height, 1), 0), 1),
            viewY: point.y - scrollView.contentView.bounds.minY)
    }

    private func restore(_ anchor: Anchor) {
        guard let frame = layout.frame(of: anchor.item) else { return }
        scroll(toY: frame.minY + anchor.unitY * frame.height - anchor.viewY)
    }

    func scroll(toY y: CGFloat) {
        let clip = scrollView.contentView
        let height = layout.collectionViewContentSize.height
        if gridView.frame.height != max(height, clip.bounds.height) {
            gridView.setFrameSize(NSSize(width: gridView.frame.width, height: max(height, clip.bounds.height)))
        }
        clip.scroll(to: NSPoint(x: 0, y: min(max(y, 0), max(0, height - clip.bounds.height))))
        scrollView.reflectScrolledClipView(clip)
    }

    // MARK: Scrolling

    @objc private func visibleAreaChanged() {
        guard !isPlacing else { return }
        guard scrollView.contentView.bounds.width == placedSize.width else {
            // The width changed (also when a scroller that always shows comes or goes). `viewDidLayout` lays the grid
            // out for it around `topAnchor`, the photo at the top from before.
            view.needsLayout = true
            return
        }
        topAnchor = anchorAtViewportTop()
        followScroll()
        schedulePrefetch()
        hoverAfterScroll()
        updateBox()
    }

    /// The headline and the time line follow the photos at the top of the view.
    private func followScroll() {
        let visible = scrollView.documentVisibleRect
        guard let row = layout.row(at: visible.minY + 30),
              let firstRun = layout.firstItem(below: visible.minY + 30).flatMap(content.monthRun)
        else {
            setHeadline(pageHeadline)
            return
        }
        if let jumped, jumped.row != row { self.jumped = nil }
        let run = jumped?.run ?? firstRun
        if timeline.current != run { timeline.current = run }
        guard page == .library else {
            setHeadline(pageHeadline)
            return
        }
        let shown = layout.items(in: CGRect(x: 0, y: visible.minY + 30, width: 1, height: max(visible.height - 30, 1)))
        setHeadline(.live(content, run: run, visible: shown))
    }

    private func setHeadline(_ new: Headline) {
        guard new != headline else { return }
        headline = new
        headlineHost.rootView = PageHeadline(title: new.title, detail: new.detail)
    }

    /// A click in the time line: the first photos of the month come to the top.
    func jump(toMonth run: Int) {
        guard content.months.indices.contains(run), let frame = layout.frame(of: content.months[run].range.lowerBound)
        else { return }
        scroll(toY: frame.minY)
        let top = scrollView.documentVisibleRect.minY + 30
        if let row = layout.row(at: top) { jumped = (row, run) }
        followScroll()
    }

    func scroll(toPosition position: Double) {
        scroll(toY: layout.photosHeight * position)
    }

    // MARK: Prefetch

    /// Scrolling asks for a prefetch at most every 120 ms.
    private func schedulePrefetch() {
        guard !prefetchScheduled else { return }
        prefetchScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            self?.prefetchAroundVisibleArea()
        }
    }

    /// Loads thumbnails one screen above and below the visible area (at utility priority;
    /// the loader drops older prefetches that are no longer near).
    private func prefetchAroundVisibleArea() {
        prefetchScheduled = false
        let visible = scrollView.documentVisibleRect
        let near = layout.items(in: visible.insetBy(dx: 0, dy: -visible.height)).clamped(to: content.assets.indices)
        let scale = view.window?.backingScaleFactor ?? 2
        let tier = ThumbnailLoader.tier(forPixels: CGFloat(layout.rowHeight) * 1.8 * scale)
        environment.thumbnails.prefetch(near.map { item in
            let isTall = content.assets[item].isFavourite && !content.tall.isEmpty
            return (content.assets[item].contentHash, isTall ? ThumbnailLoader.tier(forPixels: pixelSize(of: item)) : tier)
        })
    }
}

// MARK: - Data source

extension LibraryViewController: NSCollectionViewDataSource, NSCollectionViewPrefetching {
    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        content.assets.count
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: PhotoCell.identifier, for: indexPath)
        guard let cell = item as? PhotoCell, content.assets.indices.contains(indexPath.item) else { return item }
        let asset = content.assets[indexPath.item]
        cell.configure(
            asset: asset, loader: environment.thumbnails, pixelSize: pixelSize(of: indexPath.item),
            waits: asset.id.flatMap { environment.recovery.waitingReasons[$0] }, isAway: content.isAway(asset))
        cell.onPress = { [weak self] in self?.gridClicked(asset, onCheck: false, modifiers: []) }
        cell.onChoose = { [weak self] in self?.gridClicked(asset, onCheck: true, modifiers: []) }
        cell.onHeart = { [weak self] in self?.toggleFavourite(id: asset.id) }
        cell.onNumber = { [weak self] in self?.toggleGroup(of: asset) }
        cell.show(number: content.numbers[indexPath.item])
        cell.show(dot: notSafeYet.photos.contains(asset.id), animated: false)
        cell.isAway = away != nil && asset.id == away
        show(cell, item: indexPath.item, animated: false)
        return cell
    }

    /// The long edge of a tile in pixels. A tile that is two rows high asks for a little less than it has: at the usual row
    /// height the 1024 px picture is sharp enough there, and the next one is 2560 px and takes six times the memory.
    func pixelSize(of item: Int) -> CGFloat {
        let frame = layout.frame(of: item) ?? .zero
        let size = max(frame.width, frame.height) * (view.window?.backingScaleFactor ?? 2)
        return frame.height > layout.rowHeight * 1.5 ? size * 0.8 : size
    }

    func collectionView(_ collectionView: NSCollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        // The collection view's own prefetch hint joins the throttled prefetch of the area.
        schedulePrefetch()
    }
}

/// The page: a press on the headline goes to the grid, so a selection box can begin there too.
final class LibraryPageView: NSView {
    weak var gridView: LibraryGridView?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        return hit is NSHostingView<PageHeadline> ? self : hit
    }

    override func mouseDown(with event: NSEvent) { gridView?.mouseDown(with: event) }
    override func mouseDragged(with event: NSEvent) { gridView?.mouseDragged(with: event) }
    override func mouseUp(with event: NSEvent) { gridView?.mouseUp(with: event) }
}
