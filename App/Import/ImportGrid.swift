import AppKit
import RollCore
import RollEngine
import SwiftUI

/// "All": every photo of the card. A click leaves a photo on the card (it turns pale) or brings it back, and a drag
/// does it for all photos on its way. ⌘-click and ⇧-click select photos for the words in the top bar. A double-click
/// opens the photo one by one.
struct ImportGrid: View {
    var selection: ImportSelection
    var state: ImportReviewState
    var thumbnails: ReviewThumbnails
    var card: CardSummary?
    var open: (String) -> Void
    var clean: () -> Void

    @State private var paint: Paint?
    /// The release of a short drag can also count as a click on the photo.
    @State private var paintEnd: TimeInterval = 0

    /// A drag gives every photo on its way the state that the first one gets.
    private struct Paint {
        var keep: Bool
        var last: CGPoint
    }

    private static let space = "photos"

    var body: some View {
        GeometryReader { proxy in
            let layout = ImportGridLayout(
                days: selection.days.map { ($0, selection.items(of: $0)) }, older: selection.alreadyInLibrary,
                width: max(proxy.size.width - Theme.pageTrailing * 2, 120))
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 12) {
                        Text(ImportTexts.all(
                            kept: selection.keptCount, skipped: selection.items.count - selection.keptCount))
                            .lineLimit(1)
                            .monospacedDigit()
                        Spacer(minLength: 0)
                        QuietButton("Select all") { selection.selectAll() }
                    }
                    .rollText()
                    .foregroundStyle(Color.rollMuted)
                    .padding(.bottom, selection.days.count > 1 ? 0 : 12)
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(layout.lines) { line in
                            view(line.content)
                                .frame(height: line.height)
                                .padding(.bottom, line.isRow ? Theme.gap : 0)
                        }
                    }
                    .coordinateSpace(.named(Self.space))
                    .contentShape(Rectangle())
                    .simultaneousGesture(painting(layout))
                    if let others = CardTexts.otherFilesLine(card) {
                        Text(others + ".").rollText().foregroundStyle(Color.rollMuted).padding(.top, 14)
                    }
                }
                .padding(.horizontal, Theme.pageTrailing)
                .padding(.bottom, 28)
            }
        }
    }

    private func painting(_ layout: ImportGridLayout) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(Self.space))
            .onChanged { drag in
                let start = paint?.last ?? drag.startLocation
                if paint == nil {
                    guard let first = layout.photo(at: drag.startLocation) else { return }
                    paint = Paint(keep: !selection.keep.contains(first), last: drag.startLocation)
                }
                guard let keep = paint?.keep else { return }
                selection.setKeep(layout.photos(from: start, to: drag.location), keep)
                paint?.last = drag.location
            }
            .onEnded { _ in
                paint = nil
                paintEnd = ProcessInfo.processInfo.systemUptime
            }
    }

    static func olderTitle(_ deleted: DeletedPhoto?) -> String {
        switch deleted {
        case nil: "Already in the library"
        case .inRecentlyDeleted: "In Recently Deleted"
        case .forGood: "Deleted before"
        }
    }

    static func firstPile(_ older: [ReviewItem]) -> DeletedPhoto? {
        ImportGridLayout.olderPiles.first { pile in older.contains { $0.deleted == pile } } ?? nil
    }

    /// What the user can do about photos that they deleted.
    static func olderHint(_ deleted: DeletedPhoto?, count: Int) -> String? {
        switch deleted {
        case nil: nil
        case .inRecentlyDeleted: count == 1 ? "Restore it there." : "Restore them there."
        case .forGood:
            count == 1
                ? "It is not imported. Keep the file if you still want it."
                : "They are not imported. Keep the files if you still want them."
        }
    }

    @ViewBuilder private func view(_ content: ImportGridLayout.Content) -> some View {
        switch content {
        case .day(let day):
            title(Self.dayTitle(day.key, timeZone: selection.timeZone), count: day.itemIDs.count) {
                QuietButton("Select") { selection.select(day: day.key) }
            }
        case .row(let items, let widths):
            row(items, widths) { item in
                ImportTile(
                    item: item, isKept: selection.keep.contains(item.id), isSelected: selection.selected.contains(item.id),
                    thumbnails: thumbnails, click: { click(item.id) }, open: { open(item.id) })
            }
        case .olderTitle(let deleted, let count):
            title(Self.olderTitle(deleted), count: count) {
                if let hint = Self.olderHint(deleted, count: count) {
                    Text(hint).fontWeight(.regular).foregroundStyle(Color.rollMuted)
                }
                // Once, at the first of these titles.
                if deleted == Self.firstPile(selection.alreadyInLibrary), CleanTexts.offersClean(state.cardStatus) {
                    QuietButton("Clean card", action: clean)
                }
            }
        case .olderRow(let items, let widths):
            row(items, widths) { item in
                ReviewThumbnail(itemID: item.id, maxPixel: 512, thumbnails: thumbnails)
                    .opacity(0.45)
                    .accessibilityLabel("\(item.fileName), \(Self.olderTitle(item.deleted))")
            }
        }
    }

    private func row(
        _ items: [ReviewItem], _ widths: [CGFloat], @ViewBuilder tile: @escaping (ReviewItem) -> some View
    ) -> some View {
        HStack(spacing: Theme.gap) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                tile(item).frame(width: widths[index])
            }
        }
    }

    private func title(_ text: String, count: Int, @ViewBuilder trailing: () -> some View) -> some View {
        HStack(spacing: 8) {
            Text(text).foregroundStyle(Color.rollInk).accessibilityAddTraits(.isHeader)
            Text(count.formatted()).monospacedDigit().foregroundStyle(Color.rollMuted)
            Spacer(minLength: 12)
            trailing()
        }
        .rollText(weight: .medium)
        .lineLimit(1)
        .padding(.bottom, 12)
        .frame(maxHeight: .infinity, alignment: .bottom)
    }

    private func click(_ id: String) {
        guard paint == nil, ProcessInfo.processInfo.systemUptime - paintEnd > 0.05 else { return }
        let modifiers = NSEvent.modifierFlags
        if modifiers.contains(.shift) {
            selection.extendSelection(to: id)
        } else if modifiers.contains(.command) {
            selection.toggleSelection(id)
        } else {
            selection.toggleKeep(id)
        }
    }

    /// "Saturday, 19 December", or "No date".
    static func dayTitle(_ key: SectionKey, timeZone: TimeZone) -> String {
        guard key.year > 0 else { return "No date" }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        guard let date = calendar.date(from: DateComponents(year: key.year, month: key.month, day: key.day ?? 1, hour: 12))
        else { return "No date" }
        return Formats.date(date, pattern: "EEEE, d MMMM", offsetSeconds: timeZone.secondsFromGMT(for: date))
    }
}

private extension ImportGridLayout.Line {
    var isRow: Bool {
        switch content {
        case .row, .olderRow: true
        case .day, .olderTitle: false
        }
    }
}

/// A word that is a button: muted, ink under the pointer.
private struct QuietButton: View {
    var title: String
    var action: () -> Void

    @State private var hovering = false

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .rollText(weight: .medium)
                .foregroundStyle(hovering ? Color.rollInk : .rollMuted)
                .fixedSize()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// A photo in the grid: pale when it stays on the card. A selected photo has the check of the library.
private struct ImportTile: View {
    var item: ReviewItem
    var isKept: Bool
    var isSelected: Bool
    var thumbnails: ReviewThumbnails
    var click: () -> Void
    var open: () -> Void

    var body: some View {
        ReviewThumbnail(itemID: item.id, maxPixel: 512, thumbnails: thumbnails)
            .opacity(isKept ? (isSelected ? 0.55 : 1) : 0.22)
            .overlay(alignment: .topLeading) {
                if isSelected {
                    GlyphIcon(.tick, size: 14)
                        .foregroundStyle(.black)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(.white))
                        .padding(8)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if item.kind == .video {
                    GlyphIcon(.play, size: 13)
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(.black.opacity(0.35)))
                        .padding(8)
                        .opacity(isKept ? 1 : 0.4)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: click)
            .simultaneousGesture(TapGesture(count: 2).onEnded(open))
            .animation(.easeOut(duration: 0.12), value: isKept)
            .animation(.easeOut(duration: 0.12), value: isSelected)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(item.fileName + (item.kind == .video ? ", video" : ""))
            .accessibilityValue(isKept ? "Will be imported" : "Stays on the card")
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction(.default, click)
    }
}
