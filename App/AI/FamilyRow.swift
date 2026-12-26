import RollCore
import SwiftUI

/// A photo and its AI edits as a row of small pictures: the original first with its word under it, then the AI edits,
/// oldest first. The shown one is bright, the others are dim. On the black screen each AI edit has a trash icon; on the
/// photo page each has the star.
struct FamilyRow: View {
    struct Picture: Identifiable, Equatable, Sendable {
        var id: Int64
        var contentHash: String
        /// Width divided by height.
        var aspect: Double
        /// What was asked; nil for the original.
        var prompt: String?

        /// The width in the row. A panorama is cut at its sides.
        var rowWidth: CGFloat { FamilyRow.pictureHeight * min(max(aspect, 0.5), 2) }

        /// "Original", "AI edit 2: make it evening".
        static func name(_ index: Int, prompt: String?) -> String {
            guard let prompt else { return "Original" }
            return prompt.isEmpty ? "AI edit \(index)" : "AI edit \(index): \(prompt)"
        }
    }

    nonisolated static let pictureHeight: CGFloat = 60
    /// Under the pictures, for the word "Original".
    nonisolated static let wordHeight: CGFloat = 24
    nonisolated static let height = pictureHeight + wordHeight
    nonisolated static let gap: CGFloat = 6

    var pictures: [Picture]
    var shownID: Int64
    var loader: ThumbnailLoader
    /// An answer is on its way: a grey picture stands where it will be.
    var isWaiting = false
    /// The word goes away for a moment when something else needs its place.
    var showsWord = true
    var select: (Int64) -> Void
    /// The pointer is over a picture, or over none.
    var hover: (Int64?) -> Void = { _ in }
    /// Nil: no trash icons, and the AI edits have their star.
    var trash: ((Int64) -> Void)?
    /// The last answer again; nil without one.
    var again: (() -> Void)?

    @State private var hoveredID: Int64?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row
            ScrollViewReader { scroll in
                ScrollView(.horizontal) { row }
                    .scrollIndicators(.never)
                    .onChange(of: shownID, initial: true) { _, id in scroll.scrollTo(id) }
            }
        }
        .frame(height: Self.height, alignment: .top)
    }

    private var row: some View {
        // Without its original (it is in Recently Deleted) the first picture is AI edit 1.
        let first = pictures.first?.prompt == nil ? 0 : 1
        return HStack(alignment: .top, spacing: Self.gap) {
            ForEach(Array(pictures.enumerated()), id: \.element.id) { index, picture in
                FamilyPicture(
                    picture: picture, name: Picture.name(index + first, prompt: picture.prompt),
                    isShown: picture.id == shownID, showsWord: showsWord, loader: loader, select: { select(picture.id) },
                    hover: { hovers(picture.id, $0) },
                    trash: picture.prompt == nil ? nil : trash.map { trash in { trash(picture.id) } })
                    .id(picture.id)
            }
            if isWaiting {
                WaitingPicture()
                    .frame(width: pictures.first { $0.id == shownID }?.rowWidth ?? 90, height: Self.pictureHeight)
            }
            if let again, !isWaiting {
                IconButton(glyph: .again, help: "Make the last answer again", action: again)
                    .padding(.top, (Self.pictureHeight - 32) / 2)
                    .padding(.leading, 6)
            }
        }
        .fixedSize()
    }

    /// The pointer can be on the next picture before it leaves the last one.
    private func hovers(_ id: Int64, _ isOver: Bool) {
        guard isOver || hoveredID == id else { return }
        hoveredID = isOver ? id : nil
        hover(hoveredID)
    }
}

private struct FamilyPicture: View {
    var picture: FamilyRow.Picture
    var name: String
    var isShown: Bool
    var showsWord: Bool
    var loader: ThumbnailLoader
    var select: () -> Void
    var hover: (Bool) -> Void
    var trash: (() -> Void)?

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: select) {
            ThumbnailImage(hash: picture.contentHash, tier: 256, loader: loader)
                .frame(width: picture.rowWidth, height: FamilyRow.pictureHeight)
                .overlay(alignment: .bottomLeading) {
                    if picture.prompt != nil, trash == nil {
                        GlyphIcon(.star, size: 14).foregroundStyle(.white).padding(4)
                    }
                }
                .opacity(isShown ? 1 : isHovered ? 0.8 : 0.4)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isShown || isHovered)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(name)
        .accessibilityAddTraits(isShown ? .isSelected : [])
        .help(picture.prompt ?? "")
        .overlay(alignment: .topTrailing) {
            if let trash { TrashButton(name: name, action: trash).padding(3) }
        }
        .onHover {
            isHovered = $0
            hover($0)
        }
        .overlay(alignment: .bottom) {
            if picture.prompt == nil {
                Text("Original")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isShown ? Color.rollInk : .rollMuted)
                    .fixedSize()
                    .offset(y: 19)
                    .opacity(showsWord ? 1 : 0)
                    .accessibilityHidden(true)
            }
        }
    }
}

/// On a small picture, so it needs a dark ground to be readable.
private struct TrashButton: View {
    var name: String
    var action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            GlyphIcon(.trash, size: 13)
                .foregroundStyle(isHovered ? Color.black : .white)
                .frame(width: 20, height: 20)
                .background(Circle().fill(isHovered ? Color.white : .black.opacity(0.55)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Delete this AI edit")
        .accessibilityLabel("Delete \(name)")
    }
}

/// The place of the next picture, a grey that breathes.
private struct WaitingPicture: View {
    @State private var isLight = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Rectangle()
            .fill(Color.rollFill2)
            .opacity(isLight ? 1 : 0.5)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { isLight = true }
            }
            .accessibilityLabel("The next AI edit is on its way")
    }
}
