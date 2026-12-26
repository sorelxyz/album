import AppKit
import RollCore

/// State of the search: the open panel with its words (tokens) and text, the rows for them, the highlighted row and its
/// photos. The words and the text are a draft: the page changes when the user opens a row.
@MainActor
@Observable
final class SearchModel {
    @ObservationIgnored let environment: AppEnvironment

    private(set) var isOpen = false
    /// The panel is on the screen: from the opening until the end of the closing motion.
    private(set) var isPresented = false
    /// The pill grows into the panel. Without it (Reduce Motion, or no pill in the top bar) the panel fades in.
    private(set) var growsFromPill = false
    /// Every opening and every closing has a number, so that the end of an older motion says nothing about the present one.
    private(set) var turn = 0
    /// The name that is on its way from its row to its place in the bar.
    private(set) var flight: Flight?
    /// The pill in the top bar.
    var pillFrame: CGRect?
    /// Where the names of the rows are in the window (`SearchPanel.space`).
    @ObservationIgnored var titleFrames: [SearchRow.ID: CGRect] = [:]
    /// The open panel lies over the traffic lights.
    var coversTrafficLights = false

    struct Flight: Equatable {
        var target: SearchRow.Target
        /// The name in its row.
        var from: CGRect
    }

    private(set) var tokens: [SearchToken] = []
    private(set) var text = ""
    private(set) var groups: [SearchGroup] = []
    private(set) var highlighted = 0
    private(set) var photos: [SearchPhoto] = []
    /// Said in place of the rows when there are none.
    private(set) var emptyMessage: String?
    private(set) var personNames: [Int64: String] = [:]

    @ObservationIgnored private var listTask: Task<Void, Never>?
    @ObservationIgnored private var photosTask: Task<Void, Never>?
    /// The rows are those of the words and the text in the field.
    @ObservationIgnored private var isCurrent = false
    /// Keys that came before the rows of the last typed letter. They act on those rows, not on the old ones.
    @ObservationIgnored private var waitingSteps = 0
    @ObservationIgnored private var waitingKey: (@MainActor (SearchModel) -> Void)?
    /// Where the pointer was at the last key: rows that move under a resting pointer do not take the highlight.
    @ObservationIgnored private var restingPointer: CGPoint?
    @ObservationIgnored private var routeWhenOpened: Route?

    init(environment: AppEnvironment) {
        self.environment = environment
        refresh()
    }

    var rows: [SearchRow] { groups.flatMap(\.rows) }

    var highlightedRow: SearchRow? {
        let rows = rows
        return rows.indices.contains(highlighted) ? rows[highlighted] : nil
    }

    // MARK: The search of the page

    /// The search that the library shows now; nil when it shows everything, and on other pages.
    var active: SearchQuery? {
        guard case .library(let query) = environment.route, query.isSearch else { return nil }
        return query
    }

    /// The active search as the bar says it: "Photos of Nora in Bucharest".
    var sentence: SearchSentence? {
        active.map { SearchSentence($0, names: personNames) }
    }

    /// The active search has a person whose name is not here yet.
    var needsNames: Bool {
        active?.tokens.contains { if case .person(let id) = $0 { personNames[id] == nil } else { false } } ?? false
    }

    /// The library shows everything again.
    func clear() {
        environment.route = .library(SearchQuery())
    }

    func label(for token: SearchToken) -> String {
        SearchList.label(token, names: personNames)
    }

    // MARK: Open and close

    func open(reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion) {
        guard !isOpen else { return }
        let query = active ?? SearchQuery()
        tokens = query.tokens
        text = query.text
        routeWhenOpened = environment.route
        restingPointer = NSEvent.mouseLocation
        if !isPresented { growsFromPill = pillFrame != nil && !reduceMotion }
        flight = nil
        turn += 1
        isOpen = true
        isPresented = true
        refresh()
    }

    /// Closes the panel; the page stays as it is.
    func close() {
        dropWaitingKeys()
        guard isOpen else { return }
        isOpen = false
        turn += 1
    }

    /// A motion of the panel is over. Only the end of the last one counts: the panel can be open again, or on its way back.
    func motionDidEnd(turn: Int) {
        if turn == self.turn { didClose() }
    }

    /// The closing motion is over.
    func didClose() {
        guard !isOpen, isPresented else { return }
        isPresented = false
        flight = nil
        titleFrames = [:]
        tokens = []
        text = ""
        // The next opening has its rows at once.
        refresh()
    }

    /// Another part of the app opened a page while the panel is open. A page without the top bar has no place for the
    /// closing motion.
    func routeDidChange(to route: Route, hidesTopBar: Bool) {
        guard isPresented, hidesTopBar || (isOpen && route != routeWhenOpened) else { return }
        close()
        if hidesTopBar { didClose() }
    }

    // MARK: Input

    func textDidChange(_ newText: String) {
        guard newText != text else { return }
        text = newText
        restingPointer = NSEvent.mouseLocation
        // A key that still waits was for the text before this letter.
        dropWaitingKeys()
        refresh()
    }

    func moveHighlight(by delta: Int) {
        restingPointer = NSEvent.mouseLocation
        guard isCurrent else {
            waitingSteps += delta
            return
        }
        setHighlight(highlighted + delta)
    }

    /// The pointer is on a row.
    func point(at row: SearchRow, pointer: CGPoint = NSEvent.mouseLocation) {
        guard pointer != restingPointer, let index = rows.firstIndex(of: row) else { return }
        restingPointer = nil
        setHighlight(index)
    }

    /// Return: opens the highlighted row.
    func openHighlighted() {
        whenCurrent { model in
            if let row = model.highlightedRow { model.open(row) }
        }
    }

    /// Tab: the highlighted row becomes a word in the field, and the next row narrows the search.
    func addHighlighted() {
        whenCurrent { model in
            guard case .token(let token) = model.highlightedRow?.target else { return }
            model.tokens.append(token)
            model.text = ""
            model.refresh()
        }
    }

    func remove(_ token: SearchToken) {
        tokens.removeAll { $0 == token }
        refresh()
    }

    /// Backspace in an empty field. Returns false when there is no word to remove.
    func removeLastToken() -> Bool {
        guard text.isEmpty, let last = tokens.last else { return false }
        remove(last)
        return true
    }

    /// The library shows it, also a person or an album: the filter stands in the bar, where it can be closed.
    func open(_ row: SearchRow) {
        let query = query(for: row)
        close()
        environment.route = .library(query)
        flight = flight(of: row)
    }

    /// Nil when the name has no place to go to: the sentence then fades in with all its words.
    private func flight(of row: SearchRow) -> Flight? {
        guard growsFromPill, let from = titleFrames[row.id], let pillFrame, sentence?.place(of: row.target, in: pillFrame) != nil
        else { return nil }
        return Flight(target: row.target, from: from)
    }

    func open(_ photo: SearchPhoto) {
        guard let id = photo.asset.id, let row = highlightedRow else { return }
        environment.openPhoto(id, context: query(for: row))
    }

    /// The words in the field and the row together.
    func query(for row: SearchRow) -> SearchQuery {
        switch row.target {
        case .token(let token): SearchQuery(tokens: tokens + [token])
        case .all(let text): SearchQuery(tokens: tokens, text: text)
        }
    }

    // MARK: Rows and photos

    private func whenCurrent(_ key: @escaping @MainActor (SearchModel) -> Void) {
        if isCurrent { key(self) } else { waitingKey = key }
    }

    private func dropWaitingKeys() {
        waitingKey = nil
        waitingSteps = 0
    }

    private func setHighlight(_ index: Int) {
        let index = min(max(index, 0), max(rows.count - 1, 0))
        guard index != highlighted else { return }
        highlighted = index
        loadPhotos()
    }

    /// Reads the rows again. The old rows stay until the new ones are here. One read runs at a time and the last wins.
    func refresh(keepsHighlight: Bool = false) {
        isCurrent = false
        let query = SearchQuery(tokens: tokens, text: text)
        let catalog = environment.catalog
        let covers = environment.albums.reduce(into: [String: String]()) { $0[$1.name] = $1.coverHashes.first }
        let previous = listTask
        previous?.cancel()
        listTask = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            let list = await SearchList.load(query, catalog: catalog, covers: covers)
            guard let self, !Task.isCancelled else { return }
            show(list, text: query.text, keepsHighlight: keepsHighlight)
        }
    }

    private func show(_ list: SearchList?, text: String, keepsHighlight: Bool) {
        let kept = keepsHighlight ? highlightedRow?.id : nil
        if let list {
            groups = list.groups
            personNames.merge(list.names) { $1 }
        }
        let rows = rows
        emptyMessage = if !rows.isEmpty { nil } else if environment.catalogWaits { LibraryWords.waiting + "." }
            else if text.isEmpty { "No photos yet." } else { "Nothing matches “\(text)”." }
        let start = rows.firstIndex { $0.id == kept } ?? 0
        highlighted = min(max(start + waitingSteps, 0), max(rows.count - 1, 0))
        isCurrent = true
        waitingSteps = 0
        loadPhotos()
        let key = waitingKey
        waitingKey = nil
        key?(self)
    }

    /// Reads the photos of the highlighted row. The old ones stay until the new ones are here.
    private func loadPhotos() {
        let previous = photosTask
        previous?.cancel()
        guard let row = highlightedRow else {
            photos = []
            return
        }
        let query = query(for: row)
        let catalog = environment.catalog, loader = environment.thumbnails
        photosTask = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else { return }
            let photos = await SearchPhoto.load(query, catalog: catalog, loader: loader)
            guard let self, !Task.isCancelled else { return }
            self.photos = photos ?? []
        }
    }

    // MARK: Test support

    /// For tests and pictures: waits until the rows and the photos are here.
    func settle() async {
        while true {
            let list = listTask, photos = photosTask
            await list?.value
            await photos?.value
            if list == listTask, photos == photosTask { return }
        }
    }
}
