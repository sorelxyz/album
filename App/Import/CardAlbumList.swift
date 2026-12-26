import RollCore
import SwiftUI

/// The add-to-album list for photos that are still on the card: the albums of the library and the ones already named
/// in this review. The engine makes new albums at the import. It works like the list of the library (`AlbumList`).
struct CardAlbumList: View {
    var environment: AppEnvironment
    var selection: ImportSelection
    var close: () -> Void

    @State private var text = ""
    @State private var highlighted = 0
    @FocusState private var focused: Bool

    private var rows: [AlbumChoice] {
        AlbumChoice.rows(Self.albums(environment.albums, named: selection.collectionNames), text: text)
    }

    /// The albums named in this review that are not in the library yet, then the library's.
    static func albums(_ albums: [Album], named names: [String]) -> [Album] {
        let new = names.filter { name in !albums.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame } }
        return new.enumerated().map { index, name in
            Album(
                summary: CollectionSummary(
                    id: Int64(-1 - index), name: name, count: 0, coverAssetIDs: [], firstDate: .distantPast,
                    lastDate: .distantPast),
                coverHashes: [])
        } + albums
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.rollBackground.opacity(0.72)
                .contentShape(Rectangle())
                .onTapGesture(perform: close)
            GeometryReader { proxy in
                panel(maxHeight: proxy.size.height * 0.6)
                    .frame(width: min(440, proxy.size.width * 0.86))
                    .frame(maxWidth: .infinity)
                    .padding(.top, proxy.size.height * 0.16)
            }
        }
        .onAppear { focused = true }
        .onChange(of: text) { highlighted = 0 }
    }

    private func panel(maxHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField("Add to album", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 18))
                .foregroundStyle(Color.rollInk)
                .padding(.horizontal, 12)
                .frame(height: 42)
                .focused($focused)
                .onSubmit { choose(highlighted) }
                .onKeyPress(.downArrow) { move(1) }
                .onKeyPress(.upArrow) { move(-1) }
                .onKeyPress(.escape) {
                    close()
                    return .handled
                }
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                            Button { choose(index) } label: { line(row, on: index == highlighted) }
                                .buttonStyle(.plain)
                                .onHover { if $0 { highlighted = index } }
                                .id(row.id)
                        }
                    }
                }
                .scrollIndicators(.never)
                .frame(maxHeight: min(CGFloat(rows.count) * 46, maxHeight))
                .onChange(of: highlighted) { _, index in
                    if rows.indices.contains(index) { scroll.scrollTo(rows[index].id) }
                }
            }
        }
        .padding(8)
        .rollPanel()
    }

    private func line(_ row: AlbumChoice, on: Bool) -> some View {
        HStack(spacing: 10) {
            switch row {
            case .existing(let album):
                if let cover = album.coverHashes.first {
                    ThumbnailImage(hash: cover, tier: 256, loader: environment.thumbnails).frame(width: 32, height: 32)
                } else {
                    GlyphIcon(.albums).frame(width: 32, height: 32)
                }
                Text(album.name)
                Spacer(minLength: 8)
                Text(album.id < 0 ? "New" : album.count.formatted()).monospacedDigit().foregroundStyle(Color.rollMuted)
            case .new(let name):
                GlyphIcon(.plus).frame(width: 32, height: 32)
                Text("New album “\(name)”")
                Spacer(minLength: 8)
            }
        }
        .rollText()
        .lineLimit(1)
        .foregroundStyle(Color.rollInk)
        .padding(.horizontal, 10)
        .frame(height: 46)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(on ? Color.rollFill2 : .clear))
        .contentShape(Rectangle())
    }

    private func move(_ step: Int) -> KeyPress.Result {
        guard !rows.isEmpty else { return .handled }
        highlighted = min(max(highlighted + step, 0), rows.count - 1)
        return .handled
    }

    private func choose(_ index: Int) {
        guard rows.indices.contains(index) else { return }
        let name = switch rows[index] {
        case .existing(let album): album.name
        case .new(let name): name
        }
        selection.applyCollection(name)
        // A photo that stays on the card is in no album.
        let count = selection.selected.intersection(selection.keep).count
        if count > 0 { environment.toasts.show("\(Formats.count(count, "photo")) will be in \(name)") }
        close()
    }
}
