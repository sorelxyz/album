import SwiftUI

/// What the one-by-one view shows besides the selection.
@MainActor
@Observable
final class OneByOneState {
    var image: CGImage?
    /// The pile under a dragged photo and how near the photo is, 0 to 1.
    var pull: (pile: ImportSelection.Pile, amount: Double)?
    /// Photos on their way to a pile: it shows them when they land.
    var flying: Set<String> = []
    var layout = PilesLayout(size: .zero)
}

/// The two piles in the bottom corners, with Undo between them.
struct PhotoPiles: View {
    var selection: ImportSelection
    var state: OneByOneState
    var thumbnails: ReviewThumbnails
    var layout: PilesLayout
    var decide: (ImportSelection.Pile) -> Void

    /// After the last photo a pile opens its photos again.
    private var atEnd: Bool { selection.isAtEnd }

    var body: some View {
        ZStack(alignment: .bottom) {
            HStack(alignment: .bottom, spacing: 0) {
                pile(.skip)
                Spacer(minLength: 0)
                pile(.keep)
            }
            if selection.canUndo, !atEnd {
                UndoButton(short: layout.isCompact) { selection.undo() }
            }
        }
        .padding(.horizontal, PilesLayout.side)
    }

    private func pile(_ pile: ImportSelection.Pile) -> some View {
        PileButton(
            pile: pile, ids: selection.ids(in: pile), hidden: state.flying,
            isHere: selection.current.map { selection.pile(of: $0.id) == pile } ?? false,
            pull: state.pull.flatMap { $0.pile == pile ? $0.amount : nil } ?? 0,
            opens: atEnd, size: layout.stack, thumbnails: thumbnails
        ) {
            if atEnd { selection.goAgain(.pile(pile)) } else { decide(pile) }
        }
        .disabled(atEnd && selection.ids(in: pile).isEmpty)
    }
}

/// A loose stack of the last photos with its word, and beside it the count and the key, or "Go again" at the end.
private struct PileButton: View {
    var pile: ImportSelection.Pile
    var ids: [String]
    var hidden: Set<String>
    /// The photo on screen is in this pile.
    var isHere: Bool
    var pull: Double
    /// A click opens the photos of the pile instead of putting one on it.
    var opens: Bool
    var size: CGSize
    var thumbnails: ReviewThumbnails
    var action: () -> Void

    @State private var hovering = false

    private var word: String { pile == .skip ? "Skip" : "Keep" }
    private var isCompact: Bool { size.width < 150 }

    var body: some View {
        Button(action: action) {
            HStack(spacing: isCompact ? 10 : 16) {
                if pile == .skip { stack }
                VStack(alignment: pile == .skip ? .leading : .trailing, spacing: 6) {
                    Text(ids.count.formatted())
                        .font(.system(size: isCompact ? 15 : 19, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Color.rollInk)
                    if !opens {
                        key
                    } else if !ids.isEmpty {
                        Text("Go again")
                            .rollText()
                            .foregroundStyle(hovering ? Color.rollInk : .rollMuted)
                            .fixedSize()
                            .frame(height: 26)
                    }
                }
                if pile == .keep { stack }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(opens ? "\(word), go again" : word)
        .accessibilityValue(ids.count.formatted())
        .accessibilityAddTraits(isHere ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, action)
    }

    private var key: some View {
        Text(pile == .skip ? "S" : "K")
            .font(.system(size: 13.5, weight: .semibold))
            .frame(width: 26, height: 26)
            .foregroundStyle(isHere ? Color.rollOnInk : .rollInk)
            .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(isHere ? Color.rollInk : .rollFill))
    }

    private var stack: some View {
        // The place in the pile gives the turn, so the photos below do not move when one lands.
        let shown = Array(Array(ids.enumerated()).filter { !hidden.contains($0.element) }.suffix(4))
        let top = shown.last.map { Self.degrees($0.offset) }
        return ZStack {
            Rectangle().fill(hovering ? Color.rollFill2 : .rollFill)
            ForEach(shown, id: \.element) { index, id in
                ReviewThumbnail(itemID: id, maxPixel: 512, thumbnails: thumbnails)
                    .grayscale(pile == .skip ? 1 : 0)
                    .opacity(pile == .skip ? 0.75 : 1)
                    .rotationEffect(.degrees(Self.degrees(index)))
            }
            if let top {
                Rectangle().fill(.black.opacity(0.4)).rotationEffect(.degrees(top))
            }
            Text(word)
                .font(.system(size: isCompact ? 16 : 21, weight: .semibold))
                .tracking(-0.3)
                .foregroundStyle(top == nil ? Color.rollMuted : .white)
                .rotationEffect(.degrees(top ?? 0))
        }
        .frame(width: size.width, height: size.height)
        .scaleEffect(1 + 0.08 * pull)
        .animation(.easeOut(duration: 0.12), value: pull)
    }

    private static func degrees(_ index: Int) -> Double { [-5, 4, -2, 3][index % 4] }
}

private struct UndoButton: View {
    /// Without the keys, where there is little room.
    var short: Bool
    var action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text("Undo").font(.system(size: 13.5, weight: .medium)).foregroundStyle(Color.rollInk)
                if !short {
                    KeyBox("⌘", fill: hovering ? .rollBackground : .rollFill).padding(.leading, 6)
                    KeyBox("Z", fill: hovering ? .rollBackground : .rollFill)
                }
            }
            .fixedSize()
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Capsule().fill(hovering ? Color.rollFill : .clear))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Undo (⌘Z)")
        .accessibilityLabel("Undo")
    }
}
