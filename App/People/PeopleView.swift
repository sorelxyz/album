import RollCore
import RollEngine
import SwiftUI

/// The People page: one wall of the people with a name, where the size follows the number of photos (rows that get lower
/// when there are many, `FaceRows`), then the faces without a name, then the ignored people. While the engine looks for
/// faces, the text next to the headline says how far it is.
struct PeopleView: View {
    var environment: AppEnvironment

    @State private var model = PeopleModel()
    @State private var hidden = HiddenPeopleModel()
    @State private var progress: FaceScanProgress?
    @State private var editing: Int64?
    @State private var prompt: PersonPrompt?
    /// How far the page is scrolled, in steps: only the faces near the window are drawn.
    @State private var scrolled = 0
    private static let scrollStep: CGFloat = 400
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct TaskKey: Hashable {
        var revision: Int
        var catalog: ObjectIdentifier
    }

    var body: some View {
        let named = model.named, unnamed = model.unnamed
        ScrollViewReader { scroll in
            VStack(spacing: 0) {
                // The faces without a name are far down a long page.
                let isLong = named.count >= FaceRows.from && !unnamed.isEmpty
                PageHeadline(
                    title: "People",
                    detail: PeopleScan.detail(named: named.count, unnamed: unnamed.count, progress: progress),
                    link: isLong ? (Formats.count(unnamed.count, "new face"), { reveal(Part.unnamed, anchor: .top, scroll) }) : nil)
                if let problem = environment.catalogError ?? model.failure {
                    EmptyState(title: "People could not be read", message: problem)
                } else if environment.catalogWaits {
                    EmptyState(title: LibraryWords.waiting, message: nil)
                } else if model.isLoaded, named.isEmpty, unnamed.isEmpty, hidden.people.isEmpty {
                    EmptyState(title: "No people yet.", message: "A person shows up here after three photos.")
                } else {
                    GeometryReader { proxy in
                        page(named: named, unnamed: unnamed, size: proxy.size, scroll: scroll)
                    }
                }
            }
        }
        .windowPanel(prompt) { prompt in
            PersonPanel(environment: environment, prompt: prompt, people: model.shown, hidden: model.hidden) { choice in
                self.prompt = nil
                perform(choice, on: prompt.person)
            } close: {
                self.prompt = nil
            }
        }
        .task(id: TaskKey(revision: environment.libraryRevision, catalog: ObjectIdentifier(environment.catalog))) {
            await model.load(environment.catalog)
            await hidden.load(environment.catalog)
            applyDevOptions()
        }
        .task { await followScan() }
    }

    /// The parts of the page that something scrolls to.
    private enum Part {
        case unnamed, ignored
    }

    private func reveal(_ id: some Hashable, anchor: UnitPoint? = nil, _ scroll: ScrollViewProxy) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { scroll.scrollTo(id, anchor: anchor) }
    }

    private func page(named: [Person], unnamed: [Person], size: CGSize, scroll: ScrollViewProxy) -> some View {
        let width = size.width - Theme.pageLeading - Theme.pageTrailing
        return ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                if !named.isEmpty {
                    wall(named, width: width, height: size.height)
                }
                if !unnamed.isEmpty {
                    UnnamedFaces(
                        environment: environment, people: unnamed, everyone: model.shown, hidden: model.hidden, width: width,
                        alwaysAll: named.isEmpty, editing: $editing, prompt: $prompt, choose: perform, ignore: ignore
                    ) { reveal($0, scroll) }
                        .id(Part.unnamed)
                }
                if !hidden.shown.isEmpty {
                    HiddenPeople(environment: environment, model: hidden, width: width)
                        .id(Part.ignored)
                        .onChange(of: hidden.isShown) { _, isShown in
                            // The button is at the end of the page: the faces would open below the window.
                            if isShown { DispatchQueue.main.async { reveal(Part.ignored, scroll) } }
                        }
                }
            }
            .padding(.leading, Theme.pageLeading)
            .padding(.trailing, Theme.pageTrailing)
            .padding(.bottom, 40)
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.4), value: named.map(\.id))
        }
        .onAppear {
            guard DevLaunchOptions.scrollsToNewFaces else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { reveal(Part.unnamed, anchor: .top, scroll) }
        }
        .onScrollGeometryChange(for: Int.self) { Int(max(0, $0.contentOffset.y) / Self.scrollStep) } action: { scrolled = $1 }
    }

    private func wall(_ people: [Person], width: CGFloat, height: CGFloat) -> some View {
        let layout = PeopleLayout(counts: people.map(\.count), width: width)
        let near = (CGFloat(scrolled - 2) * Self.scrollStep)...(CGFloat(scrolled + 3) * Self.scrollStep + height)
        return ZStack(alignment: .topLeading) {
            ForEach(Array(people.enumerated()).filter { near.overlaps(layout.tiles[$0.offset].minY...layout.tiles[$0.offset].maxY) },
                    id: \.element.id) { index, person in
                let tile = layout.tiles[index]
                WallTile(
                    environment: environment, person: person, size: tile.size, share: layout.shares[index],
                    narrowest: layout.isRows ? 136 : 90
                ) {
                    environment.route = .person(person.id)
                } ignore: {
                    ignore(person)
                }
                .contextMenu {
                    PersonMenu(person: person, canJoin: model.shown.count > 1, prompt: $prompt) { ignore(person) }
                }
                .offset(x: tile.minX, y: tile.minY)
            }
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
    }

    // MARK: Changes

    private func perform(_ choice: PersonChoice, on person: Person) {
        Task {
            switch choice {
            case .save(let name):
                await model.rename(person, to: name, engine: environment.engine, toasts: environment.toasts)
            case .join(let target):
                await model.join(person, into: target, engine: environment.engine, toasts: environment.toasts)
            }
        }
    }

    private func ignore(_ person: Person) {
        Task { await model.ignore(person, engine: environment.engine, toasts: environment.toasts) }
    }

    /// Asks the engine how far the search for faces is: every 2 s while it runs, else every 10 s.
    private func followScan() async {
        let engine = environment.engine
        while !Task.isCancelled {
            let current = await engine.faceScanProgress()
            progress = DevLaunchOptions.faceScan ?? current
            try? await Task.sleep(for: PeopleScan.isScanning(current) ? .seconds(2) : .seconds(10))
        }
    }

    private func applyDevOptions() {
        if DevLaunchOptions.typedName != nil { editing = model.unnamed.first?.id }
        if let kind = DevLaunchOptions.personPanel, let person = model.named.first {
            prompt = PersonPrompt(kind: kind, person: person)
        }
        if DevLaunchOptions.showsIgnoredPeople {
            // Like a click: after the page is there.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { hidden.isShown = true }
        }
    }
}

/// Where the people with a name are: a few on the wall, many in rows. Pure, for tests.
struct PeopleLayout: Equatable {
    var isRows: Bool
    var size: CGSize
    var tiles: [CGRect]
    /// How large the name of each person is, 0 to 1 (`WallLabel`).
    var shares: [Double]

    /// - Parameter counts: the number of photos of each person, largest first.
    init(counts: [Int], width: CGFloat) {
        isRows = counts.count >= FaceRows.from
        if isRows {
            let rows = FaceRows(count: counts.count, width: width)
            (size, tiles, shares) = (rows.size, rows.tiles, rows.scales)
        } else {
            let wall = FaceWall(counts: counts, width: width)
            let most = Double(max(1, counts.first ?? 1))
            (size, tiles, shares) = (wall.size, wall.tiles, counts.map { Double($0) / most })
        }
    }
}

/// One person on the wall: the picture fills the tile, the name is at the bottom left. The pointer brings "Ignore".
private struct WallTile: View {
    var environment: AppEnvironment
    var person: Person
    var size: CGSize
    var share: Double
    var narrowest: CGFloat
    var open: () -> Void
    var ignore: () -> Void

    @State private var hovering = DevLaunchOptions.hoversPeople
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let name = person.name ?? ""
        let label = WallLabel(name: name, count: person.count, share: share, width: size.width, narrowest: narrowest)
        Button(action: open) {
            PersonPicture(person: person, size: size, environment: environment)
                .scaleEffect(hovering && !reduceMotion ? 1.03 : 1)
                // Flat, over the whole picture: the white name stays readable on a bright photo.
                .overlay(Color.black.opacity(hovering ? 0 : 0.16))
                .overlay(alignment: .bottomLeading) {
                    HStack(alignment: .lastTextBaseline, spacing: 7) {
                        Text(label.text)
                            .font(.system(size: label.fontSize, weight: .bold))
                            .tracking(-0.035 * label.fontSize)
                            .tightLines(fontSize: label.fontSize)
                            .lineLimit(label.text == name ? 1 : 2)
                            .minimumScaleFactor(min(1, max(0.7, 10.5 / label.fontSize)))
                            .multilineTextAlignment(.leading)
                        if label.showsCount {
                            Text(person.count.formatted())
                                .font(.system(size: 13, weight: .medium))
                                .monospacedDigit()
                                .opacity(0.85)
                                .fixedSize()
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.leading, label.leading)
                    .padding(.trailing, 8)
                    .padding(.bottom, label.bottom)
                }
                .frame(width: size.width, height: size.height)
                .clipped()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(name), \(Formats.count(person.count, "photo"))")
        .accessibilityAction(named: "Ignore", ignore)
        .overlay(alignment: .topTrailing) {
            if hovering { IgnoreButton(action: ignore) }
        }
        .onHover { inside in
            withAnimation(.easeOut(duration: 0.2)) { hovering = inside }
        }
    }
}

/// The closed eye on a face under the pointer: this person goes away, and the app does not ask for their name again.
struct IgnoreButton: View {
    var action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            GlyphIcon(.eyeoff, size: 18)
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(Circle().fill(.black.opacity(hovering ? 1 : 0.42)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Ignore")
        .padding(8)
        // VoiceOver has it as an action of the face.
        .accessibilityHidden(true)
    }
}
