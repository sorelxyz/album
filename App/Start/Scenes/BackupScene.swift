import SwiftUI

/// The backup: two copies leave the photo and become noise on their way.
struct BackupScene: View {
    /// The copies that are away, and the ones that are safe.
    @State private var away = 0
    @State private var safe = 0
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    private static let size = CGSize(width: 450, height: 300)

    var body: some View {
        ZStack {
            copy(0, x: 205, name: "A drive")
            copy(1, x: 1075, name: "A server")
            SamplePhoto.dog.image.resizable().frame(width: Self.size.width, height: Self.size.height).position(x: 640, y: 386)
            label("This Mac", "The original").position(x: 640, y: 594)
        }
        .frame(width: TourFrame.window.width, height: TourFrame.window.height)
        .task { try? await play() }
    }

    @ViewBuilder private func copy(_ index: Int, x: CGFloat, name: String) -> some View {
        let isAway = away > index, isSafe = safe > index
        ZStack {
            SamplePhoto.dog.image.resizable()
            Image(decorative: Self.noise[index], scale: 1).resizable().opacity(isAway ? 1 : 0)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .scaleEffect(isAway ? 0.74 : 1)
        .position(x: isAway ? x : 640, y: 386)
        label(name, "Encrypted copy").opacity(isAway ? 1 : 0).position(x: x, y: 594)
        GlyphIcon(.tick, size: 20)
            .foregroundStyle(Color.rollMuted)
            .frame(width: 34, height: 34)
            .background(Circle().fill(Color.rollFill2))
            .scaleEffect(isSafe ? 1 : 0.5)
            .opacity(isSafe ? 1 : 0)
            .position(x: x, y: 663)
    }

    private func label(_ name: String, _ line: String) -> some View {
        VStack(spacing: 3) {
            Text(name).font(.system(size: 19, weight: .semibold)).foregroundStyle(Color.rollInk)
            Text(line).font(.system(size: 16)).foregroundStyle(Color.rollMuted)
        }
    }

    private func play() async throws {
        guard !reducesMotion else {
            (away, safe) = (2, 2)
            return
        }
        try await SceneClock.pause(0.8)
        for copy in 1...2 {
            withAnimation(Motion.open.animation) { away = copy }
            try await SceneClock.pause(0.7)
            withAnimation(Motion.toss.animation) { safe = copy }
            try await SceneClock.pause(0.45)
        }
    }

    /// Grey squares, for each copy other ones. They are drawn big, so that nothing makes them soft.
    private static let noise = [squares(seed: 7), squares(seed: 1_990)]

    private static func squares(seed: Int) -> CGImage {
        let width = 42, height = 28, square = 12
        var seed = seed, pixels: [UInt8] = []
        for _ in 0..<height {
            var row: [UInt8] = []
            for _ in 0..<width {
                seed = seed * 16_807 % 2_147_483_647
                row += Array(repeating: UInt8(25 + seed % 215), count: square)
            }
            for _ in 0..<square { pixels += row }
        }
        return CGImage(
            width: width * square, height: height * square, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width * square,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: CGDataProvider(data: Data(pixels) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }
}
