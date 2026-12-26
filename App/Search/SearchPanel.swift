import RollCore
import SwiftUI

/// The open search over the whole window: a veil, and one inverted panel with the field, the rows and the photos of the
/// highlighted row. The panel starts at the place and with the look of the pill in the top bar and grows from it: first
/// wide, then tall. The rows and the photos stand still, and the growing shape uncovers them.
struct SearchPanel: View {
    /// The space of the whole window, for the way of a picked name.
    nonisolated static let space = "searchPanel"

    var environment: AppEnvironment
    var model: SearchModel

    @State private var width: CGFloat = 0
    @State private var height: CGFloat = 0
    @State private var isMoving = false

    var body: some View {
        Moving(value: width) { width in
            Moving(value: height) { height in
                SearchPanelMoment(
                    motion: DevLaunchOptions.searchMotion ?? SearchMotion(width: width, height: height),
                    environment: environment, model: model)
            }
        }
        .onGeometryChange(for: Bool.self) { SearchGeometry.coversTrafficLights(window: $0.size) } action: {
            model.coversTrafficLights = $0
        }
        .onAppear { move() }
        .onChange(of: model.turn) { move() }
        .onChange(of: environment.libraryRevision) { model.refresh(keepsHighlight: true) }
    }

    private func move() {
        let turn = model.turn, isTurning = isMoving
        isMoving = true
        guard model.growsFromPill else {
            // Without a pill to grow from, or with less motion, the finished panel fades.
            return go(model.isOpen ? .appear : .vanish, endsTurn: turn) { (width, height) = model.isOpen ? (1, 1) : (0, 0) }
        }
        if model.isOpen {
            go(.open) { width = 1 }
            after(isTurning ? 0 : SearchMotion.tallAfter, in: turn) { go(.open, endsTurn: turn) { height = 1 } }
        } else {
            let first = model.flight == nil ? 0 : SearchMotion.nameFirst
            after(first, in: turn) { go(.move) { height = 0 } }
            after(isTurning ? first : first + SearchMotion.narrowAfter, in: turn) { go(.move, endsTurn: turn) { width = 0 } }
        }
    }

    /// The last part of a turn ends it. `removed`: when the spring rests, and not when it is only near its end.
    private func go(_ motion: Motion, endsTurn turn: Int? = nil, _ change: () -> Void) {
        withAnimation(motion.animation, completionCriteria: .removed, change) {
            guard let turn, turn == model.turn else { return }
            isMoving = false
            model.motionDidEnd(turn: turn)
        }
    }

    /// A part that comes later starts later. A spring with a delay does not go on from where it is when the motion turns
    /// around: SwiftUI adds the two, and the edge trembles.
    private func after(_ seconds: Double, in turn: Int, _ start: @escaping @MainActor () -> Void) {
        guard seconds > 0 else { return start() }
        Task {
            try? await Task.sleep(for: .seconds(seconds * Motion.slowness))
            if turn == model.turn { start() }
        }
    }
}

/// Draws its content with the number of this moment. Each number has a view of its own and with it its own spring, which goes
/// on from where it is, and with its speed, when the target changes on the way.
private struct Moving<Content: View>: View, Animatable {
    var value: CGFloat
    @ViewBuilder var content: (CGFloat) -> Content

    nonisolated var animatableData: CGFloat {
        get { value }
        set { value = newValue }
    }

    var body: some View { content(value) }
}

/// The panel at one moment between the pill and the open panel.
private struct SearchPanelMoment: View {
    var motion: SearchMotion
    var environment: AppEnvironment
    var model: SearchModel

    var body: some View {
        GeometryReader { proxy in
            let place = SearchGeometry.panel(in: proxy.size), pill = pill ?? place
            let motion = model.growsFromPill ? motion : .panel
            let box = motion.box(pill, place)
            let shape = SearchShape(box: box, radius: motion.down(SearchGeometry.pillHeight / 2, SearchGeometry.panelRadius))
            let landing = model.flight.flatMap { model.sentence?.place(of: $0.target, in: pill) }
            ZStack(alignment: .topLeading) {
                Color.rollBackground
                    .opacity(0.55 * self.motion.veil)
                    .contentShape(Rectangle())
                    .onTapGesture { model.close() }
                    .accessibilityHidden(true)
                ZStack(alignment: .topLeading) {
                    HStack(spacing: 0) {
                        SearchRows(environment: environment, model: model)
                            .frame(width: SearchGeometry.listWidth(panel: place.width))
                        SearchMosaic(model: model)
                    }
                    .frame(width: place.width, height: place.height - SearchGeometry.fieldHeight)
                    .offset(x: place.minX, y: place.minY + SearchGeometry.fieldHeight)
                    .opacity(motion.content)
                    SearchFieldRow(model: model, motion: motion)
                        // A name that flies to the bar needs the place of the field.
                        .opacity(model.flight == nil ? 1 : 0)
                        .animation(Motion.vanish.animation, value: model.flight == nil)
                        .frame(width: box.width)
                        .offset(x: box.minX, y: box.minY)
                    if let sentence = model.sentence {
                        // It stands still in the place of the pill, so that a name can fly to it.
                        ZStack(alignment: .trailing) {
                            SearchSentenceView(sentence: sentence, missing: landing == nil ? nil : model.flight?.target)
                            SearchClearMark()
                        }
                        .frame(width: pill.width, height: pill.height)
                        .offset(x: pill.minX, y: pill.minY)
                        .opacity(motion.leaving)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background((model.sentence == nil ? Color.rollFill : .rollInk).mix(with: .panelBackground, by: motion.ink))
                .clipShape(shape)
                .contentShape(shape)
                .opacity(model.growsFromPill ? 1 : self.motion.veil)
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Search")
                .accessibilityAddTraits(.isModal)
                if let flight = model.flight, let landing, let name = model.sentence?.name(of: flight.target) {
                    FlyingName(name: name, from: flight.from, to: landing)
                        .transition(.asymmetric(insertion: .identity, removal: .opacity.animation(Motion.vanish.animation)))
                }
            }
            .coordinateSpace(.named(SearchPanel.space))
        }
        .accessibilityHidden(!model.isOpen)
    }

    /// The pill's place in the window: the top bar starts at the sidebar.
    private var pill: CGRect? {
        model.pillFrame?.offsetBy(dx: environment.shell.sidebarWidth, dy: 0)
    }
}

/// The shape of the panel at one moment, in the space of the window.
private struct SearchShape: Shape {
    var box: CGRect
    var radius: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(roundedRect: box, cornerRadius: min(radius, box.height / 2), style: .continuous)
    }
}

/// A picked name on its way from its row to its place in the sentence.
private struct FlyingName: View {
    var name: String
    var from: CGRect
    var to: CGRect

    @State private var isThere = false

    var body: some View {
        // The two names have the same end: "Dog" in the row, "a dog" in the sentence.
        let end = isThere ? CGPoint(x: to.maxX, y: to.midY) : CGPoint(x: from.maxX, y: from.midY)
        Text(name)
            .font(.system(size: SearchSentence.fontSize, weight: .bold))
            .foregroundStyle(Color.rollOnInk)
            .fixedSize()
            .scaleEffect(isThere ? 1 : SearchRows.fontSize / SearchSentence.fontSize, anchor: .trailing)
            .position(x: end.x - to.width / 2, y: end.y)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear {
                withAnimation(Motion.toss.animation) { isThere = true }
            }
    }
}

/// The closing panel is still on the screen, but the page has every click at once.
final class SearchPanelHost: NSHostingView<SearchPanel> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        rootView.model.isOpen ? super.hitTest(point) : nil
    }
}

/// The first row: the magnifier, the words and the text, and "esc". It is also the pill, at the start of the motion.
private struct SearchFieldRow: View {
    var model: SearchModel
    var motion: SearchMotion

    var body: some View {
        // A filter has no magnifier in the bar.
        let isFilter = model.sentence != nil
        HStack(spacing: motion.across(8, 17)) {
            GlyphIcon(.search, size: motion.across(17, 20))
                .foregroundStyle(Color.rollMuted.mix(with: .panelMuted, by: motion.ink))
                .opacity(isFilter ? motion.appearing : 1)
            ZStack(alignment: .leading) {
                if !isFilter {
                    SearchPillText()
                        .foregroundStyle(Color.rollMuted)
                        .opacity(motion.leaving)
                        .accessibilityHidden(true)
                }
                HStack(spacing: 9) {
                    ForEach(model.tokens, id: \.self) { token in
                        SearchWord(text: model.label(for: token)) { model.remove(token) }
                    }
                    SearchTextField(model: model)
                        .frame(minWidth: 120, maxWidth: .infinity)
                        .frame(height: 24)
                }
                .opacity(motion.appearing)
            }
            ZStack(alignment: .trailing) {
                if !isFilter {
                    SearchPillKeys().opacity(motion.leaving)
                }
                Button { model.close() } label: {
                    KeyBox("esc").contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .invertedColors()
                .opacity(motion.appearing)
                .help("Close the search")
                .accessibilityLabel("Close search")
            }
        }
        .padding(.leading, motion.across(11, 29))
        .padding(.trailing, motion.across(8, 18))
        .frame(height: motion.down(SearchGeometry.pillHeight, SearchGeometry.fieldHeight))
    }
}

/// A search word in the field. A click takes it out.
private struct SearchWord: View {
    var text: String
    var remove: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: remove) {
            Text(text)
                .font(.system(size: 19, weight: .semibold))
                .strikethrough(hovering)
                .foregroundStyle(Color.panelInk)
                .lineLimit(1)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Remove")
        .accessibilityLabel("Remove \(text)")
    }
}

/// The photos of the highlighted row, to the edges of the panel. A click opens one.
private struct SearchMosaic: View {
    var model: SearchModel

    var body: some View {
        GeometryReader { proxy in
            let photos = model.photos
            let frames = Mosaic.frames(count: photos.count, in: proxy.size)
            ZStack(alignment: .topLeading) {
                ForEach(Array(zip(photos, frames)), id: \.0.id) { photo, frame in
                    Button { model.open(photo) } label: {
                        Color.panelFill
                            .overlay(alignment: .topLeading) {
                                if let image = photo.image {
                                    let place = Mosaic.fill(CGSize(width: image.width, height: image.height), in: frame.size)
                                    Image(decorative: image, scale: 1)
                                        .resizable()
                                        .frame(width: place.width, height: place.height)
                                        .offset(x: place.minX, y: place.minY)
                                }
                            }
                            .clipped()
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.minX, y: frame.minY)
                    .accessibilityLabel(Self.label(photo.asset))
                }
            }
        }
    }

    private static func label(_ asset: Asset) -> String {
        let day = Formats.date(asset.captureDate, pattern: "d MMMM yyyy", offsetSeconds: asset.timeZoneOffsetSeconds)
        return asset.place.map { "\(day), \($0)" } ?? day
    }
}

extension Color {
    static let panelBackground = Color(nsColor: Theme.inverseBackground)
    static let panelFill = Color(nsColor: Theme.inverseFill)
    static let panelInk = Color(nsColor: Theme.inverseInk)
    static let panelMuted = Color(nsColor: Theme.inverseMuted)
}

/// Shared parts of the app on the inverted panel take their colours from the other appearance.
private struct InvertedColors: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.environment(\.colorScheme, scheme == .dark ? .light : .dark)
    }
}

extension View {
    func invertedColors() -> some View {
        modifier(InvertedColors())
    }
}
