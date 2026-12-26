import RollCore
import RollEngine
import SwiftUI
import UniformTypeIdentifiers

/// The sidebar: the main tabs, the albums (open), and the circle, the settings and the open button at the bottom.
/// Closed it is a column of big icons under the traffic lights; open it shows words, counts and the albums.
struct Sidebar: View {
    enum Tab: Hashable {
        case library, people, albums, recentlyDeleted
        case card(String)
        case album(String)
        case backup, settings
    }

    var environment: AppEnvironment
    @State private var deletedCount = 0
    /// Files that can go now from a place with a delete lock: the page of the deleted photos has the button for them.
    @State private var hasRemovals = false

    /// How far the list of the albums is scrolled.
    @State private var scroll: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduced

    private var shell: ShellState { environment.shell }
    private var open: Bool { shell.showsOpenSidebar }

    var body: some View {
        GeometryReader { proxy in
            let selected = Self.tab(for: Self.page(for: environment.route, under: environment.photoReturnRoute), open: open)
            let layout = rows(in: proxy.size.height)
            ZStack(alignment: .topLeading) {
                SidebarMarker(tab: selected, place: selected.flatMap(place(of:)), layout: layout, scroll: scroll)

                VStack(spacing: layout.gap) {
                    row(.glyph(.library), "Library", .library, selected, layout)
                    row(.glyph(.people), "People", .people, selected, layout)
                    row(.glyph(.albums), "Albums", .albums, selected, layout)
                    ForEach(environment.cards, id: \.id) { card in
                        row(.glyph(card.newCount > 0 ? .cardDot : .card), CardTexts.tab(card), .card(card.id), selected, layout,
                            count: card.newCount)
                    }
                    if showsDeleted {
                        row(.glyph(.trash), "Recently deleted", .recentlyDeleted, selected, layout, count: deletedCount)
                    }
                }
                .padding(.horizontal, layout.inset)
                .offset(y: layout.tabsTop)

                albums(selected)
                    .frame(height: layout.albumsHeight)
                    .offset(y: layout.albumsTop)
                    .opacity(open ? 1 : 0)
                    .allowsHitTesting(open)
                    .accessibilityHidden(!open)

                VStack(spacing: layout.gap) {
                    row(.circle, "Backup", .backup, selected, layout)
                    row(.glyph(.settings), "Settings", .settings, selected, layout)
                    SidebarRow(
                        icon: .glyph(.sidebar), title: "Close", open: open, help: open ? Self.toggleName(open: true) : nil,
                        spoken: Self.toggleName(open: open), hover: { hover($0, over: nil, layout) }
                    ) {
                        shell.sidebarOpen.toggle()
                    }
                }
                .padding(.horizontal, layout.inset)
                .offset(y: layout.endTop)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            // The icons are not where the word is any more.
            .onChange(of: layout) { shell.hideTip() }
            .task {
                await DevLaunchOptions.pointAtIcons { hover(true, over: $0, rows(in: proxy.size.height)) }
            }
        }
        .animation(reduced ? nil : Motion.move.animation, value: open)
        .background(Color.rollBackground)
        // The names of the albums are not over the photos while it opens.
        .clipped()
        .task(id: environment.libraryRevision) {
            let catalog = environment.catalog
            deletedCount = await Task.detached(priority: .utility) { (try? catalog.recentlyDeletedCount()) ?? 0 }.value
            hasRemovals = await environment.engine.ovhRemovalStatus().ready > 0
        }
    }

    private var showsDeleted: Bool { deletedCount > 0 || hasRemovals || environment.route == .recentlyDeleted }

    /// The rows at the top, in their order.
    private var tabs: [Tab] {
        [.library, .people, .albums] + environment.cards.map { .card($0.id) } + (showsDeleted ? [.recentlyDeleted] : [])
    }

    private func rows(in height: CGFloat) -> SidebarLayout {
        SidebarLayout(height: height, tabs: tabs.count, open: open)
    }

    /// The page for the marker: an open photo leaves it at the page that it was opened from, so it does not slide back later.
    static func page(for route: Route, under: Route?) -> Route {
        if case .photo = route { under ?? route } else { route }
    }

    private func place(of tab: Tab) -> SidebarLayout.Place? {
        switch tab {
        case .backup: .end(0)
        case .settings: .end(1)
        case .album(let name): environment.albums.firstIndex { $0.name == name }.map { .album($0) }
        default: tabs.firstIndex(of: tab).map { .tab($0) }
        }
    }

    private func row(
        _ icon: SidebarRow.Icon, _ title: String, _ tab: Tab, _ selected: Tab?, _ layout: SidebarLayout, count: Int = 0
    ) -> some View {
        SidebarRow(
            icon: icon, title: title, count: count, isOn: selected == tab, open: open, words: environment.backupWords,
            safe: shell.circle, hover: { hover($0, over: tab, layout) }
        ) { select(tab) }
    }

    static func toggleName(open: Bool) -> String { open ? "Close the sidebar" : "Open the sidebar" }

    /// The word of an icon, or the words of the circle; nil is the button of the sidebar. The open sidebar has the words in
    /// its rows, but not those of the circle.
    private func hover(_ inside: Bool, over tab: Tab?, _ layout: SidebarLayout) {
        guard !open || tab == .backup, let place = if let tab { place(of: tab) } else { .end(2) } else { return }
        let words: SidebarTip.Words = switch tab {
        case .library: .name("Library")
        case .people: .name("People")
        case .albums, .album: .name("Albums")
        case .card(let id):
            environment.cards.first { $0.id == id }.map { .name(CardTexts.tab($0), count: $0.newCount) } ?? .name("Card")
        case .recentlyDeleted: .name("Recently deleted", count: deletedCount)
        case .backup: .backup
        case .settings: .name("Settings")
        case nil: .name(Self.toggleName(open: false))
        }
        let tip = SidebarTip(words: words, y: layout.frame(of: place).midY)
        if inside { shell.point(at: tip) } else { shell.leave(tip) }
    }

    @ViewBuilder
    private func albums(_ selected: Tab?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Albums")
                .font(.system(size: 12))
                .foregroundStyle(Color.rollMuted)
                .padding(.horizontal, 14)
                .frame(height: SidebarLayout.albumsTitle, alignment: .top)
            ScrollView {
                VStack(spacing: SidebarLayout.gap(open: true)) {
                    ForEach(environment.albums) { album in
                        AlbumDropRow(environment: environment, album: album, isOn: selected == .album(album.name)) {
                            select(.album(album.name))
                        }
                    }
                    AlbumDropRow(environment: environment, album: nil, isOn: false) {
                        environment.albumPrompt = AlbumPrompt(assetIDs: [])
                    }
                }
            }
            .scrollIndicators(.never)
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { scroll = $1 }
        }
        .padding(.horizontal, 12)
        .frame(width: Theme.sidebarOpen, alignment: .topLeading)
    }

    /// The row of a page. The rows of the albums show only in the open sidebar; closed, "Albums" stands for them.
    static func tab(for route: Route, open: Bool) -> Tab? {
        switch route {
        case .library, .photo: .library
        case .people, .person: .people
        case .collections: .albums
        case .collection(let name): open ? .album(name) : .albums
        case .importReview(let cardID): .card(cardID)
        case .backup: .backup
        case .settings: .settings
        case .recentlyDeleted: .recentlyDeleted
        }
    }

    private func select(_ tab: Tab) {
        switch tab {
        // Library always opens the whole library; a click there also clears a search.
        case .library: environment.route = .library(SearchQuery())
        case .people: environment.route = .people
        case .albums: environment.route = .collections
        case .card(let id): environment.route = .importReview(cardID: id)
        case .album(let name): environment.route = .collection(name)
        case .recentlyDeleted: environment.route = .recentlyDeleted
        case .backup: environment.route = .backup
        case .settings: environment.route = .settings
        }
    }
}

/// Where the parts of the sidebar are. Pure, for tests.
struct SidebarLayout: Equatable {
    /// A row, by its number in its group.
    enum Place: Hashable {
        case tab(Int), album(Int), end(Int)
    }

    var open: Bool
    var height: CGFloat
    var gap: CGFloat
    var inset: CGFloat
    var tabsTop: CGFloat
    var endTop: CGFloat
    var albumsTop: CGFloat
    var albumsHeight: CGFloat

    static let endRows = 3
    /// The word "Albums" above their rows.
    static let albumsTitle: CGFloat = 20

    static func row(open: Bool) -> CGFloat { open ? 38 : 50 }
    static func gap(open: Bool) -> CGFloat { open ? 3 : 6 }
    static func width(open: Bool) -> CGFloat { open ? Theme.sidebarOpen - 24 : 50 }
    static func corner(open: Bool) -> CGFloat { open ? 12 : 14 }
    /// The word beside an icon.
    static func tipLeading(open: Bool) -> CGFloat { (open ? 12 : 20) + width(open: open) + 8 }

    init(height: CGFloat, tabs: Int, open: Bool) {
        let row = Self.row(open: open), gap = Self.gap(open: open)
        func stack(_ count: Int) -> CGFloat { CGFloat(count) * row + CGFloat(max(0, count - 1)) * gap }
        let endTop = height - 14 - stack(Self.endRows)
        // Closed: centred on the window's height, between the traffic lights and the end group. Open: at the top.
        let centred = max(56, min((height - stack(tabs)) / 2, endTop - 12 - stack(tabs)))
        let tabsTop = open ? Theme.topBarHeight : centred
        self.open = open
        self.height = height
        self.gap = gap
        self.endTop = endTop
        self.tabsTop = tabsTop
        inset = open ? 12 : 20
        albumsTop = tabsTop + stack(tabs) + 19
        albumsHeight = max(0, endTop - 12 - albumsTop)
    }

    /// `scroll`: how far the list of the albums is scrolled.
    func frame(of place: Place, scroll: CGFloat = 0) -> CGRect {
        let row = Self.row(open: open)
        let (top, index) = switch place {
        case .tab(let index): (tabsTop, index)
        case .album(let index): (albumsTop + Self.albumsTitle - scroll, index)
        case .end(let index): (endTop, index)
        }
        return CGRect(x: inset, y: top + CGFloat(index) * (row + gap), width: Self.width(open: open), height: row)
    }

    /// The part of the height in which a row shows: the rows of the albums scroll away under their title.
    func window(of place: Place) -> ClosedRange<CGFloat> {
        guard case .album = place else { return 0...height }
        let top = albumsTop + Self.albumsTitle
        return top...max(top, albumsTop + albumsHeight)
    }
}

/// The soft square behind the row of the page. There is one, and it slides to the next row.
private struct SidebarMarker: View {
    var tab: Sidebar.Tab?
    var place: SidebarLayout.Place?
    var layout: SidebarLayout
    var scroll: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let place {
                let frame = layout.frame(of: place, scroll: scroll), window = layout.window(of: place)
                RoundedRectangle(cornerRadius: SidebarLayout.corner(open: layout.open), style: .continuous)
                    .fill(Color.rollFill)
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.minX, y: frame.minY)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    // It slides with the marker, so the marker is never cut on its way.
                    .mask(alignment: .top) {
                        Rectangle().frame(height: window.upperBound - window.lowerBound).offset(y: window.lowerBound)
                    }
                    // With less motion it fades: away here, and in there.
                    .id(reduced ? tab : nil)
                    .transition(.asymmetric(
                        insertion: .opacity.animation(Motion.appear.animation),
                        removal: .opacity.animation(Motion.vanish.animation)))
            }
        }
        // Not when its row moves: a card came in, or the albums have another order.
        .animation(reduced ? nil : Motion.move.animation, value: tab)
    }
}

/// One row: a 50 pt square with a 26 pt icon when closed, a 38 pt line with a 20 pt icon and words when open. The soft square
/// behind the active row is the marker of the sidebar.
struct SidebarRow: View {
    enum Icon: Equatable {
        case glyph(Glyph)
        case circle
        case picture(String?)
    }

    var icon: Icon
    var title: String
    var count = 0
    var isOn = false
    var open: Bool
    /// Photos are over the row: ink fill.
    var isHot = false
    var help: String?
    /// What VoiceOver says when the title is not enough.
    var spoken: String?
    var words: BackupWords?
    var safe = SafeCircle()
    var loader: ThumbnailLoader?
    /// The link of an album.
    var share: ShareSummary?
    /// The pointer or the keyboard came to the row, or left it.
    var hover: ((Bool) -> Void)?
    var action: () -> Void

    @State private var hovering = false
    @FocusState private var focused: Bool

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                iconView
                    .animation(Motion.touch.animation) {
                        $0.foregroundStyle(isHot ? Color.rollOnInk : (isOn || hovering || icon == .circle ? .rollInk : .rollMuted))
                    }
                Text(title)
                    .font(.system(size: 13.5, weight: isOn ? .semibold : .regular))
                    .foregroundStyle(isHot ? Color.rollOnInk : .rollInk)
                    .lineLimit(1)
                    .modifier(OpenOnly(open: open))
                Spacer(minLength: 0)
                ShareMark(share: share)
                    .foregroundStyle(isHot ? Color.rollOnInk : .rollMuted)
                    .modifier(OpenOnly(open: open))
                if count > 0 {
                    Text(count.formatted())
                        .font(.system(size: 12.5))
                        .monospacedDigit()
                        .foregroundStyle(isHot ? Color.rollOnInk : .rollMuted)
                        .modifier(OpenOnly(open: open))
                }
            }
            .padding(.horizontal, open ? 14 : 12)
            .frame(width: SidebarLayout.width(open: open), height: SidebarLayout.row(open: open), alignment: .leading)
            .background(RoundedRectangle(cornerRadius: SidebarLayout.corner(open: open), style: .continuous).fill(fill))
            .clipped()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focused($focused)
        .onHover {
            hovering = $0
            hover?($0)
        }
        .onChange(of: focused) { hover?(focused) }
        .modifier(OptionalHelp(text: help))
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    /// Fainter than the marker, which can be on its way here. In the closed sidebar the word says where the pointer is.
    private var fill: Color {
        if isHot { return .rollInk }
        return hovering && open && !isOn ? .rollFill.opacity(0.5) : .clear
    }

    private var accessibilityText: String {
        if icon == .circle, let words { return "\(title), \(words.title)" }
        if let spoken { return spoken }
        return (count > 0 ? "\(title), \(count)" : title) + (share == nil ? "" : ", shared with a link")
    }

    @ViewBuilder
    private var iconView: some View {
        let size: CGFloat = open ? 20 : 26
        switch icon {
        case .glyph(let glyph):
            // A dot on the card's cut corner: there are new photos on it.
            GlyphIcon(glyph, size: size).overlay { if glyph == .cardDot { CardDot(size: size) } }
        case .circle: BackupCircle(words: words, safe: safe, size: size)
        case .picture(let hash):
            if let loader {
                ThumbnailImage(hash: hash, tier: 256, loader: loader)
                    .frame(width: 26, height: 26)
                    .padding(.horizontal, -3)
            }
        }
    }
}

/// The words of a row fade where they stand, while the row gets wide or narrow.
private struct OpenOnly: ViewModifier {
    var open: Bool

    func body(content: Content) -> some View {
        content.animation((open ? Motion.appear : Motion.vanish).animation) { $0.opacity(open ? 1 : 0) }
    }
}

private struct CardDot: View {
    var size: CGFloat

    var body: some View {
        let unit = size / 24
        Circle()
            .fill(Color.rollInk)
            .frame(width: 6.6 * unit, height: 6.6 * unit)
            .position(x: 20.2 * unit, y: 3.8 * unit)
    }
}

private struct OptionalHelp: ViewModifier {
    var text: String?

    func body(content: Content) -> some View {
        if let text { content.help(text) } else { content }
    }
}

/// An album in the open sidebar (or "New album"): a click opens it, a drop of photos adds them.
private struct AlbumDropRow: View {
    var environment: AppEnvironment
    var album: Album?
    var isOn: Bool
    var action: () -> Void

    @State private var isHot = false

    var body: some View {
        SidebarRow(
            icon: album.map { .picture($0.coverHashes.first) } ?? .glyph(.plus), title: album?.name ?? "New album",
            count: album?.count ?? 0, isOn: isOn, open: true, isHot: isHot, loader: environment.thumbnails,
            share: album.flatMap { environment.sharing.share(album: $0.name) }, action: action
        )
        .contextMenu { if let album { AlbumMenu(environment: environment, album: album.name, open: action) } }
        .onDrop(of: [AssetDrag.type], isTargeted: $isHot) { _ in
            let ids = environment.draggedAssets
            guard !ids.isEmpty else { return false }
            if let album {
                environment.addToAlbum(ids, name: album.name)
            } else {
                environment.albumPrompt = AlbumPrompt(assetIDs: ids)
            }
            return true
        }
    }
}

/// The drag of photos inside the app. The ids travel in `AppEnvironment.draggedAssets`; the pasteboard only says that
/// photos are dragged.
enum AssetDrag {
    static let identifier = "app.roll.assets"
    static let type = UTType(exportedAs: identifier)
    static let pasteboardType = NSPasteboard.PasteboardType(identifier)
}
