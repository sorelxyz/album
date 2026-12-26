import SwiftUI

/// The search: the bar grows into the dark panel, somebody types "dog", and the photos with a dog are the page.
struct SearchScene: View {
    private enum Part { case closed, open, found }

    @State private var part = Part.closed
    @State private var typed = ""
    @State private var showsLibrary = false
    @State private var showsDogs = false
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        SceneShell(page: .library, showsSearch: part == .closed) {
            ZStack(alignment: .topLeading) {
                if part == .found {
                    page("Dog", detail: "203 photos", photos: SamplePhoto.dogs, rowHeight: 184, isIn: showsDogs)
                } else {
                    page("December 2026", detail: "Sinaia, Bucharest", photos: SamplePhoto.library, rowHeight: 176, isIn: showsLibrary)
                        .opacity(part == .open ? 0.4 : 1)
                }
            }
            if part != .closed { panel }
        }
        .task { try? await play() }
    }

    private func page(_ title: String, detail: String, photos: [SamplePhoto], rowHeight: Double, isIn: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            SceneHeadline(title: title, detail: detail)
            SceneGrid(photos: photos, rowHeight: rowHeight, isIn: isIn, rise: 16)
        }
        .offset(x: 102, y: 70)
    }

    /// Black in light mode and white in dark mode, as in the app.
    private var panel: some View {
        let isOpen = part == .open
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(nsColor: isOpen ? Theme.inverseBackground : Theme.ink))
            Group {
                HStack(spacing: 12) {
                    GlyphIcon(.search, size: 20)
                    Text(typed.isEmpty ? "Search" : typed)
                        .foregroundStyle(Color(nsColor: typed.isEmpty ? Theme.inverseMuted : Theme.inverseInk))
                }
                .font(.system(size: 21))
                .frame(height: 62)
                .offset(x: 22)
                HStack(spacing: 12) {
                    GlyphIcon(.search, size: 18).foregroundStyle(Color(nsColor: Theme.inverseMuted))
                    Text("Dog").fontWeight(.medium)
                    Spacer(minLength: 0)
                    Text("203").foregroundStyle(Color(nsColor: Theme.inverseMuted))
                }
                .font(.system(size: 16))
                .padding(.horizontal, 16)
                .frame(width: 276, height: 50)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: Theme.inverseFill)))
                .offset(x: 12, y: 66)
                .opacity(typed.isEmpty ? 0 : 1)
                results.offset(x: 300, y: 62)
            }
            .foregroundStyle(Color(nsColor: Theme.inverseInk))
            .opacity(isOpen ? 1 : 0)
            sentence.opacity(isOpen ? 0 : 1)
        }
        .frame(width: isOpen ? 920 : 320, height: isOpen ? 452 : 36, alignment: .topLeading)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .position(x: 685, y: 14 + (isOpen ? 226 : 18))
    }

    private var results: some View {
        let photos = typed.isEmpty ? Array(SamplePhoto.library.prefix(7)) : SamplePhoto.dogs
        let frames = JustifiedRows(aspects: photos.map(\.aspect), width: 620, targetHeight: 190, gap: 4).rows.flatMap(\.frames)
        return ZStack(alignment: .topLeading) {
            ForEach(Array(zip(photos, frames)), id: \.0.id) { photo, frame in
                photo.image.resizable().scaledToFill().frame(width: frame.width, height: frame.height).clipped()
                    .offset(x: frame.minX, y: frame.minY)
            }
        }
        .frame(width: 620, height: 390, alignment: .topLeading)
        .clipped()
    }

    private var sentence: some View {
        HStack(spacing: 5) {
            Text("Photos with").foregroundStyle(Color.rollOnInk.opacity(0.6))
            Text("a dog").fontWeight(.semibold)
        }
        .font(.system(size: 16))
        .foregroundStyle(Color.rollOnInk)
        .frame(width: 320, height: 36)
        .overlay(alignment: .trailing) {
            GlyphIcon(.close, size: 13)
                .foregroundStyle(Color.rollOnInk)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Color.rollOnInk.opacity(0.15)))
                .padding(.trailing, 6)
        }
    }

    private func play() async throws {
        guard !reducesMotion else {
            (part, typed, showsDogs) = (.found, "dog", true)
            return
        }
        showsLibrary = true
        try await SceneClock.pause(1.1)
        withAnimation(Motion.open.animation) { part = .open }
        try await SceneClock.pause(1.1)
        for letter in "dog" {
            typed.append(letter)
            try await SceneClock.pause(0.24)
        }
        try await SceneClock.pause(1.1)
        withAnimation(Motion.move.animation) { part = .found }
        showsDogs = true
    }
}
