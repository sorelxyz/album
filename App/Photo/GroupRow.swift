import SwiftUI

/// The photos of a group as a row of small pictures, in the order of the library. The shown one is bright, the others are
/// dim. It has the height of the row of AI edits (`FamilyRow`), so the photo does not move from one to the other.
struct GroupRow: View {
    var pictures: [FamilyRow.Picture]
    var shownID: Int64
    var loader: ThumbnailLoader
    var select: (Int64) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            row
            ScrollViewReader { scroll in
                ScrollView(.horizontal) { row }
                    .scrollIndicators(.never)
                    .onChange(of: shownID, initial: true) { _, id in scroll.scrollTo(id) }
            }
        }
        .frame(height: FamilyRow.height, alignment: .top)
    }

    private var row: some View {
        HStack(spacing: FamilyRow.gap) {
            ForEach(Array(pictures.enumerated()), id: \.element.id) { index, picture in
                GroupPicture(
                    picture: picture, name: Self.name(index, of: pictures.count), isShown: picture.id == shownID, loader: loader
                ) { select(picture.id) }
                    .id(picture.id)
            }
        }
        .fixedSize()
    }

    static func name(_ index: Int, of count: Int) -> String { "Photo \(index + 1) of \(count) in this group" }
}

private struct GroupPicture: View {
    var picture: FamilyRow.Picture
    var name: String
    var isShown: Bool
    var loader: ThumbnailLoader
    var select: () -> Void

    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: select) {
            ThumbnailImage(hash: picture.contentHash, tier: 256, loader: loader)
                .frame(width: picture.rowWidth, height: FamilyRow.pictureHeight)
                .opacity(isShown ? 1 : isHovered ? 0.8 : 0.4)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isShown || isHovered)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(name)
        .accessibilityLabel(name)
        .accessibilityAddTraits(isShown ? .isSelected : [])
    }
}
