import SwiftUI

/// A camera card: one photo after the other flies to Keep or to Skip.
struct CardScene: View {
    /// How many photos are decided.
    @State private var decided = 0
    /// The photo that flies now is at its place.
    @State private var lands = false
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    private static let photos: [SamplePhoto] = [
        .dog, .forest, .snow, .camera, .init(id: 696), .city, .init(id: 1080), .init(id: 237), .mountain,
    ]
    private static let keeps = [true, true, false, true, true, false, true, true]
    private static let bin = CGSize(width: 170, height: 114)

    var body: some View {
        SceneShell(page: .card, showsSearch: false) {
            SceneHeadline(title: "LUMIX card", detail: "31 new photos").offset(x: 102, y: 32)
            bin("Skip", keeps: false).position(x: 265, y: 685)
            bin("Keep", keeps: true).position(x: 1105, y: 685)
            Text("\(count(false))").sceneCount().frame(width: 60, alignment: .leading).position(x: 396, y: 730)
            Text("\(count(true))").sceneCount().frame(width: 60, alignment: .trailing).position(x: 974, y: 730)
            if decided + 1 < Self.photos.count, lands { photo(decided + 1).transition(.opacity) }
            photo(decided, flies: lands).id(decided).transition(.identity)
        }
        .task { try? await play() }
    }

    private func count(_ keep: Bool) -> Int { Self.keeps.prefix(decided).count { $0 == keep } }

    private func bin(_ name: String, keeps keep: Bool) -> some View {
        let last = Self.keeps.indices.prefix(decided).last { Self.keeps[$0] == keep }
        return ZStack {
            Color.rollFill
            if let last {
                Self.photos[last].image.resizable().scaledToFill().frame(width: Self.bin.width, height: Self.bin.height).clipped()
            } else {
                Text(name).font(.system(size: 19, weight: .semibold)).foregroundStyle(Color.rollMuted)
            }
        }
        .frame(width: Self.bin.width, height: Self.bin.height)
    }

    /// In the middle of the page, or small in its bin.
    private func photo(_ index: Int, flies: Bool = false) -> some View {
        let photo = Self.photos[index], keep = Self.keeps.indices.contains(index) && Self.keeps[index]
        let height = min(480, 760 / photo.aspect), width = height * photo.aspect
        return photo.image
            .resizable()
            .frame(width: width, height: height)
            .scaleEffect(flies ? Self.bin.width / width : 1)
            .position(x: flies ? (keep ? 1105 : 265) : 685, y: flies ? 685 : 342)
    }

    private func play() async throws {
        guard !reducesMotion else {
            decided = Self.keeps.count
            return
        }
        try await SceneClock.pause(0.9)
        for index in Self.keeps.indices {
            withAnimation(Motion.move.animation) { lands = true }
            try await SceneClock.pause(Motion.move.seconds + 0.06)
            (decided, lands) = (index + 1, false)
            try await SceneClock.pause(index < 2 ? 0.6 : 0.26)
        }
    }
}

private extension Text {
    func sceneCount() -> some View { font(.system(size: 19, weight: .semibold)).monospacedDigit().foregroundStyle(Color.rollInk) }
}
