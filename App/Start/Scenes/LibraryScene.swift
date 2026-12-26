import SwiftUI

/// The library: the photos come in, and the page goes down through them.
struct LibraryScene: View {
    @State private var isIn = false
    @State private var scrolled: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    /// The photos of the first rows come again at the end, where the first ones are out of sight.
    private static let photos = SamplePhoto.library + SamplePhoto.library.prefix(8)
    private static let end: CGFloat = 440

    var body: some View {
        SceneShell(page: .library) {
            VStack(alignment: .leading, spacing: 14) {
                SceneHeadline(title: "December 2026", detail: "Sinaia, Bucharest")
                SceneGrid(photos: Self.photos, rowHeight: 230, isIn: isIn)
            }
            .offset(x: 102, y: 6 - scrolled)
            .frame(width: TourFrame.window.width, height: TourFrame.window.height - 64, alignment: .topLeading)
            .clipped()
            .offset(y: 64)
        }
        .task { try? await play() }
    }

    private func play() async throws {
        guard !reducesMotion else {
            (isIn, scrolled) = (true, Self.end)
            return
        }
        isIn = true
        try await SceneClock.pause(1.9)
        withAnimation(Motion.slow.animation) { scrolled = Self.end / 2 }
        try await SceneClock.pause(1.4)
        withAnimation(Motion.slow.animation) { scrolled = Self.end }
    }
}
