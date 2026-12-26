import RollCore
import SwiftUI

/// The bar and the edges of the photo view, and the row of the photo's AI edits or of its group. The panel
/// (`PhotoScreenPanel`) has the full height of the window, and the bar ends at its left. The photo itself is an AppKit view
/// below this one.
struct PhotoScreen: View {
    struct Actions {
        var back: () -> Void
        var step: (PhotoEdge) -> Void
        var press: (PhotoPanelTab) -> Void
        var favourite: () -> Void
        /// Another picture of the row.
        var show: (Int64) -> Void
        var delete: () -> Void
        var details: InfoDrawerActions
    }

    /// The space around the photo, between the bar and the panel.
    nonisolated static let margins = EdgeInsets(top: 4, leading: 14, bottom: 14, trailing: 14)

    /// Under the photo for the row, with the space above and below it.
    nonisolated static let roomForRow = margins.bottom + FamilyRow.height + rowBottom
    nonisolated static let rowBottom: CGFloat = 6

    /// What stays free around the photo in the window. Alone it has all of it.
    nonisolated static func room(isAlone: Bool = false, tab: PhotoPanelTab? = nil, hasRow: Bool = false) -> EdgeInsets {
        guard !isAlone else { return EdgeInsets() }
        var room = margins
        // The box for the AI is under the photo while Edit is open.
        room.bottom = tab == .edit ? AIScreenLayout.roomForPageBox : hasRow ? roomForRow : margins.bottom
        if tab != nil { room.trailing += Theme.panelWidth }
        return room
    }

    static let videoBarInset: CGFloat = 16

    var state: PhotoViewState
    var fullScreen: FullScreen
    var video: VideoPlayback
    var loader: ThumbnailLoader
    var actions: Actions

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                if state.isAlone {
                    stage.overlay(alignment: .bottomTrailing) {
                        if state.isGettingOriginal {
                            OriginalMark(isOnPhoto: true).padding(20)
                        }
                    }
                } else {
                    bar
                    stage
                        .overlay { edges }
                        .padding(Self.room(hasRow: state.showsRow))
                        .overlay(alignment: .bottom) { row }
                }
            }
            // The panel itself is `PhotoScreenPanel`, in its own view.
            Color.clear.frame(width: state.shownTab == nil ? 0 : Theme.panelWidth).allowsHitTesting(false)
        }
        // With the panel and the photo (`PhotoPanelMotion`).
        .animation(reduceMotion ? nil : Motion.move.animation, value: state.panelTurns)
    }

    // MARK: Row

    @ViewBuilder private var row: some View {
        if state.showsRow, let details = state.details {
            Group {
                if details.family.isEmpty {
                    GroupRow(pictures: details.group, shownID: state.assetID, loader: loader, select: actions.show)
                } else {
                    FamilyRow(pictures: details.family, shownID: state.assetID, loader: loader, select: actions.show)
                }
            }
            .padding(.horizontal, Self.margins.leading)
            .padding(.bottom, Self.rowBottom)
        }
    }

    // MARK: Bar

    private var bar: some View {
        HStack(spacing: 8) {
            IconButton(glyph: .back, help: "Back (Esc)", action: actions.back)
            if let details = state.details {
                let name = PhotoTitle.name(details.asset.originalName)
                // Beside the panel of a small window there is no room for both.
                ViewThatFits(in: .horizontal) {
                    title(name, place: state.place).fixedSize()
                    title(name, place: nil)
                }
                .padding(.leading, 4)
                .accessibilityElement()
                .accessibilityLabel([name, state.place].compactMap(\.self).joined(separator: ", "))
                if state.isGettingOriginal { OriginalMark() }
            }
            Spacer(minLength: 0)
            if let asset = state.details?.asset {
                HeartButton(heart: .init(assetID: asset.id, isFavourite: asset.isFavourite), action: actions.favourite)
            }
            if state.isPhoto {
                IconButton(glyph: .edit, help: "Edit (E)", isOn: state.shownTab == .edit) { actions.press(.edit) }
            }
            IconButton(glyph: .info, help: "Details (I)", isOn: state.shownTab == .details) { actions.press(.details) }
            if state.isPhoto {
                IconButton(glyph: .out, help: "Save as JPG (⌘E)", isOn: state.shownTab == .export) { actions.press(.export) }
            }
            IconButton(glyph: .trash, help: "Delete (⌫)", action: actions.delete)
        }
        .padding(EdgeInsets(top: 0, leading: TrafficLights.barLeading(isFull: fullScreen.isFull), bottom: 0, trailing: 14))
        .frame(height: Theme.topBarHeight)
        .contentShape(Rectangle())
        .gesture(WindowDragGesture())
    }

    private func title(_ name: String, place: String?) -> some View {
        HStack(spacing: 8) {
            Text(name).fontWeight(.semibold).foregroundStyle(Color.rollInk)
            if let place { Text(place).foregroundStyle(Color.rollMuted) }
        }
        .font(.system(size: 13.5))
        .monospacedDigit()
        .lineLimit(1)
        // The end of a name says which photo it is.
        .truncationMode(.middle)
    }

    // MARK: Photo

    /// The photo is drawn below; this adds the controls of a video.
    @ViewBuilder private var stage: some View {
        if video.item != nil {
            VideoStage(playback: video, posterSize: state.image?.size, barInset: Self.videoBarInset)
        } else {
            Color.clear
                .accessibilityElement()
                .accessibilityAddTraits(.isImage)
                .accessibilityLabel(state.drawer?.sentence().text ?? "Photo")
                .accessibilityActions {
                    if let edit = state.edit, edit.hasBefore() {
                        Button(edit.showsBefore ? "Show the edit" : "Show the original") { edit.toggleBefore() }
                    }
                }
        }
    }

    private var edges: some View {
        GeometryReader { area in
            // In a small window the bar of a video reaches under the edges: its buttons get the clicks there.
            let bar = video.item == nil ? nil : VideoStage.barStrip(
                in: area.size, posterSize: state.image?.size, barInset: Self.videoBarInset)
            HStack(spacing: 0) {
                edge(.previous, without: bar).frame(width: area.size.width * PhotoEdge.share)
                Spacer(minLength: 0)
                edge(.next, without: bar).frame(width: area.size.width * PhotoEdge.share)
            }
        }
    }

    @ViewBuilder private func edge(_ edge: PhotoEdge, without bar: ClosedRange<CGFloat>?) -> some View {
        if state.canStep(edge) {
            EdgeButton(edge: edge, tone: state.chevrons[edge] ?? .ink, hole: bar) { actions.step(edge) }
        } else {
            Color.clear.allowsHitTesting(false)
        }
    }
}

/// The original is on its way from the backup: a small turning mark without words, only when it takes a moment.
struct OriginalMark: View {
    static let words = "Getting the original from your backup"
    @Environment(\.colorScheme) private var colorScheme
    /// White on a dark disc, for the photo that is alone on black.
    var isOnPhoto = false
    @State private var isVisible = false

    var body: some View {
        ProgressView()
            .controlSize(.small)
            .frame(width: 20, height: 20)
            .padding(isOnPhoto ? 8 : 0)
            .background { if isOnPhoto { Circle().fill(.black.opacity(0.6)) } }
            .environment(\.colorScheme, isOnPhoto ? .dark : colorScheme)
            .opacity(isVisible ? 1 : 0)
            .help(Self.words)
            .accessibilityLabel(Self.words)
            .task {
                try? await Task.sleep(for: .milliseconds(300))
                isVisible = true
            }
    }
}

/// The panel at the right of the photo, over the full height of the window. While it goes away it shows what it showed.
struct PhotoScreenPanel: View {
    var state: PhotoViewState
    var loader: ThumbnailLoader
    var details: InfoDrawerActions

    var body: some View {
        if let tab = state.shownTab ?? state.leaving?.tab {
            PhotoSidePanel(
                tab: .constant(tab), edit: state.edit, source: state.editSource,
                drawer: state.drawer, drawerActions: details, loader: loader, export: state.export ?? state.leaving?.export)
        }
    }
}

/// The view of the panel. A click on a panel that goes away is for what comes under it.
final class PhotoPanelHost: NSHostingView<PhotoScreenPanel> {
    var isLeaving = false

    override func hitTest(_ point: NSPoint) -> NSView? { isLeaving ? nil : super.hitTest(point) }
}

/// A rectangle without a strip from side to side.
private struct Sides: Shape {
    var hole: ClosedRange<CGFloat>?

    func path(in rect: CGRect) -> Path {
        guard let hole else { return Path(rect) }
        var path = Path()
        path.addRect(CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: max(0, hole.lowerBound)))
        path.addRect(CGRect(
            x: rect.minX, y: rect.minY + hole.upperBound, width: rect.width, height: max(0, rect.height - hole.upperBound)))
        return path
    }
}

/// The left or right side of the photo: a bare chevron that shows while the pointer is there.
private struct EdgeButton: View {
    var edge: PhotoEdge
    var tone: ChevronTone
    /// The part, from the top, that takes no click.
    var hole: ClosedRange<CGFloat>?
    var action: () -> Void

    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var title: String { edge == .previous ? "Previous (←)" : "Next (→)" }
    private var isShown: Bool { hovering || DevLaunchOptions.photoEdge == edge }

    var body: some View {
        Button(action: action) {
            Color.clear
                .overlay(alignment: edge == .previous ? .leading : .trailing) {
                    Group {
                        if edge == .previous {
                            GlyphIcon(.back, size: PhotoEdge.chevron)
                        } else {
                            ForwardIcon(size: PhotoEdge.chevron)
                        }
                    }
                    .foregroundStyle(colour)
                    .padding(.horizontal, PhotoEdge.inset)
                    .opacity(isShown ? 1 : 0)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isShown)
                }
                .contentShape(Sides(hole: hole))
        }
        .buttonStyle(.plain)
        .focusable(false)
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
    }

    private var colour: Color {
        switch tone {
        case .ink: .rollInk
        case .white: .white
        case .black: Color(white: 0.086)
        }
    }
}
