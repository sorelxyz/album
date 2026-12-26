import SwiftUI

/// The app in a plain macOS frame, for the pages about it. The scenes are drawings of 1280 by 800 points with free sample photos
/// (`Photos.md`); nothing in them is a control.
struct TourFrame: View {
    var step: StartFlow.Step
    /// The space that is free.
    var space: CGSize

    static let window = CGSize(width: 1280, height: 800)

    /// The biggest window shape in the space, and never bigger than it is nice to look at. The edge at the bottom can stand in the
    /// free space of the page.
    private var size: CGSize {
        let width = max(240, min(1100, space.width - 2 * Self.ring, (space.height - Self.ring) * Self.window.width / Self.window.height))
        return CGSize(width: width, height: width * Self.window.height / Self.window.width)
    }
    private static let ring: CGFloat = 10

    var body: some View {
        let size = size
        ZStack {
            scene
                .id(step)
                .transition(.opacity.animation(Motion.appear.animation))
        }
        .frame(width: Self.window.width, height: Self.window.height)
        .background(Color.rollBackground)
        .overlay(alignment: .topLeading) { lights }
        .scaleEffect(size.width / Self.window.width, anchor: .topLeading)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(Self.ring)
        .background(RoundedRectangle(cornerRadius: 23, style: .continuous).fill(Color.rollFill))
        .padding(.bottom, -Self.ring)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(step.picture)
        .accessibilityAddTraits(.isImage)
    }

    @ViewBuilder private var scene: some View {
        switch step {
        case .library: LibraryScene()
        case .card: CardScene()
        case .search: SearchScene()
        case .edit: EditScene()
        case .backup, .place, .passphrase, .paper: BackupScene()
        }
    }

    private var lights: some View {
        HStack(spacing: 9) {
            ForEach(0..<3, id: \.self) { _ in Circle().fill(Color.rollFill2).frame(width: 14, height: 14) }
        }
        .padding(.leading, 18)
        .padding(.top, 24)
    }
}

private extension StartFlow.Step {
    /// What VoiceOver says for the scene.
    var picture: String {
        switch self {
        case .library: "Picture: a library with photos in rows"
        case .card: "Picture: photos of a camera card go to Keep or to Skip"
        case .search: "Picture: a search for a dog finds photos with a dog"
        case .edit: "Picture: a photo gets lighter with the edit sliders"
        case .backup, .place, .passphrase, .paper: "Picture: a photo on this Mac, and two encrypted copies in other places"
        }
    }
}

// MARK: - What the scenes share

/// A free sample photo, named after its number at picsum.photos.
struct SamplePhoto: Identifiable, Hashable {
    let id: Int
    var aspect: Double = 1.5

    var image: Image { Image("Start/\(id)") }

    static let dog = SamplePhoto(id: 659)
    static let camera = SamplePhoto(id: 823, aspect: 426 / 640)
    static let forest = SamplePhoto(id: 957, aspect: 426 / 640)
    static let snow = SamplePhoto(id: 1036, aspect: 640 / 480)
    static let mountain = SamplePhoto(id: 684)
    static let city = SamplePhoto(id: 376, aspect: 640 / 359)
    static let woman = SamplePhoto(id: 1027, aspect: 426 / 640)

    static let dogs: [SamplePhoto] = [dog, .init(id: 237), .init(id: 1062), .init(id: 837), .init(id: 1012)]
    /// Newest first.
    static let library: [SamplePhoto] = [
        snow, camera, dog, mountain, .init(id: 696), woman, .init(id: 1080), .init(id: 1062), forest, city, .init(id: 1040),
        .init(id: 837), .init(id: 1012), .init(id: 237),
    ]
}

/// A scene plays step by step: it waits, then something moves. With less motion only its end is shown.
@MainActor
enum SceneClock {
    static func pause(_ seconds: Double) async throws {
        try await Task.sleep(for: .seconds(seconds * Motion.slowness))
    }
}

/// The app's own look around a page: the sidebar and the search.
struct SceneShell<Page: View>: View {
    var page: Glyph
    var showsSearch = true
    @ViewBuilder var content: Page

    private static var pages: [Glyph] { [.library, .people, .albums, .card] }

    var body: some View {
        ZStack(alignment: .topLeading) {
            content
            ForEach(Array(Self.pages.enumerated()), id: \.offset) { index, glyph in
                icon(glyph, isOn: glyph == page).position(x: 45, y: 315 + Double(index) * 56)
            }
            Circle().strokeBorder(Color.rollInk, lineWidth: 3).frame(width: 23, height: 23).position(x: 45, y: 650)
            icon(.settings, isOn: false).position(x: 45, y: 705)
            icon(.sidebar, isOn: false).position(x: 45, y: 760)
            if showsSearch { ScenePill().position(x: 685, y: 32) }
        }
        .frame(width: TourFrame.window.width, height: TourFrame.window.height, alignment: .topLeading)
        .foregroundStyle(Color.rollInk)
    }

    private func icon(_ glyph: Glyph, isOn: Bool) -> some View {
        GlyphIcon(glyph, size: 24)
            .frame(width: 48, height: 48)
            .foregroundStyle(isOn ? Color.rollInk : .rollMuted)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(isOn ? Color.rollFill : .clear))
    }
}

/// The search of the top bar, closed.
struct ScenePill: View {
    var body: some View {
        HStack(spacing: 9) {
            GlyphIcon(.search, size: 16)
            Text("Search")
            Spacer(minLength: 0)
            ForEach(["⌘", "K"], id: \.self) { key in
                Text(key)
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 21, height: 21)
                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Color.rollBackground))
            }
        }
        .font(.system(size: 14.5))
        .foregroundStyle(Color.rollMuted)
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(width: 320, height: 36)
        .background(Capsule().fill(Color.rollFill))
    }
}

struct SceneHeadline: View {
    var title: String
    var detail: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(title).font(.system(size: 30, weight: .bold)).tracking(-1.05).foregroundStyle(Color.rollInk)
            Text(detail).font(.system(size: 14)).foregroundStyle(Color.rollMuted)
        }
    }
}

/// Photos in rows, as in the library. They come in one after the other.
struct SceneGrid: View {
    var photos: [SamplePhoto]
    var rowHeight: Double
    var isIn: Bool
    /// How far they come up.
    var rise: CGFloat = 26

    static let width = 1118.0
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        let rows = JustifiedRows(aspects: photos.map(\.aspect), width: Self.width, targetHeight: rowHeight, gap: 5)
        let frames = rows.rows.flatMap(\.frames)
        ZStack(alignment: .topLeading) {
            ForEach(Array(zip(photos, frames).enumerated()), id: \.offset) { index, item in
                item.0.image
                    .resizable()
                    .scaledToFill()
                    .frame(width: item.1.width, height: item.1.height)
                    .clipped()
                    .opacity(isIn ? 1 : 0)
                    .offset(x: item.1.minX, y: item.1.minY + (isIn || reducesMotion ? 0 : rise))
                    .animation(
                        Motion.move.animation(reduced: reducesMotion).delay(reducesMotion ? 0 : Double(index) * 0.024 * Motion.slowness),
                        value: isIn)
            }
        }
        .frame(width: Self.width, height: rows.height, alignment: .topLeading)
    }
}
