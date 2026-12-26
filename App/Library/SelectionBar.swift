import SwiftUI

/// The bar at the bottom of the window while photos are chosen (`BottomBar`): how many, what can be done with them, and Done.
struct SelectionBar<Actions: View>: View {
    var count: Int
    var done: () -> Void
    @ViewBuilder var actions: Actions

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 4) {
            Text("\(count.formatted()) selected")
                .font(.system(size: 14, weight: .semibold))
                .monospacedDigit()
                .contentTransition(reduceMotion ? .identity : .numericText(value: Double(count)))
                .animation(Motion.appear.animation, value: count)
                .lineLimit(1)
                .fixedSize()
                .padding(.trailing, 8)
            actions
            BarIconButton(glyph: .close, help: "Done", action: done)
        }
        .buttonStyle(BarButtonStyle())
        .foregroundStyle(Color.rollOnInk)
        .padding(.leading, 22)
        .padding(.trailing, 9)
        .frame(height: BottomBar.height)
        .background(Capsule().fill(Color.rollInk))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Chosen photos")
    }
}

/// A word on the ink of the bar. The pointer brings a flat fill.
struct BarButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        BarButtonBody(isPressed: configuration.isPressed, width: nil) {
            configuration.label
                .font(.system(size: 13.5, weight: .medium))
                .lineLimit(1)
                .padding(.horizontal, 11)
        }
    }
}

/// A bare icon on the ink of the bar; the other way round when it is on.
struct BarIconButton: View {
    var glyph: Glyph
    var help: String
    var isOn = false
    var action: () -> Void

    var body: some View {
        Button(action: action) { GlyphIcon(glyph, size: 20) }
            .buttonStyle(IconStyle(isOn: isOn))
            .help(help)
            .accessibilityLabel(help)
            .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    private struct IconStyle: ButtonStyle {
        var isOn: Bool

        func makeBody(configuration: Configuration) -> some View {
            BarButtonBody(isPressed: configuration.isPressed, width: 32, isOn: isOn) { configuration.label }
        }
    }
}

private struct BarButtonBody<Label: View>: View {
    var isPressed: Bool
    var width: CGFloat?
    var isOn = false
    @ViewBuilder var label: Label

    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        label
            .foregroundStyle(isOn ? Color.rollInk : .rollOnInk)
            .frame(width: width, height: 32)
            .background(Capsule().fill(Color.rollOnInk.opacity(isOn ? 1 : hovering && isEnabled ? 0.18 : 0)))
            .opacity(isEnabled ? (isPressed ? 0.75 : 1) : 0.35)
            .contentShape(Capsule())
            .animation(Motion.touch.animation, value: hovering)
            .onHover { hovering = $0 }
    }
}

/// The actions of the library and its pages.
struct LibrarySelectionActions: View {
    var isAlbum: Bool
    /// Every chosen photo is a favourite: the heart is filled and takes them back.
    var areFavourites: Bool
    /// There is a photo among them, not only videos.
    var hasPhotos: Bool
    /// The panel "Save as JPG" is open. A question, so that the bar follows it.
    var isExporting: () -> Bool
    var addToAlbum: () -> Void
    var removeFromAlbum: () -> Void
    var favourite: () -> Void
    var export: () -> Void
    var delete: () -> Void

    var body: some View {
        // An album in the smallest window with an open sidebar has no room for all the words, and beside the panel
        // "Save as JPG" that window has room only for the icons.
        ViewThatFits(in: .horizontal) {
            row(remove: "Remove from album", spacing: 4)
            row(remove: "Remove", spacing: 0)
            if isExporting() { icons }
        }
    }

    private func row(remove: String, spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            Button("Add to album", action: addToAlbum)
            if isAlbum {
                Button(remove, action: removeFromAlbum)
                    .help("Remove from album")
                    .accessibilityLabel("Remove from album")
            }
            icons
        }
    }

    @ViewBuilder private var icons: some View {
        BarIconButton(
            glyph: areFavourites ? .heartFilled : .heart, help: LibraryWords.heart(isFavourite: areFavourites),
            action: favourite)
        BarIconButton(glyph: .out, help: "Save as JPG", isOn: isExporting(), action: export)
            .disabled(!hasPhotos)
        BarIconButton(glyph: .trash, help: "Delete", action: delete)
    }
}

/// The round check on a photo in SwiftUI grids, as `PhotoCell` draws it.
struct CheckDisc: View {
    var isChosen: Bool

    var body: some View {
        GlyphIcon(.tick, size: 14)
            .foregroundStyle(isChosen ? Color.rollOnInk : .white)
            .frame(width: PhotoCell.checkFrame.width, height: PhotoCell.checkFrame.height)
            .background(Circle().fill(isChosen ? Color.rollInk : .black.opacity(0.35)))
            .padding(8)
    }
}
