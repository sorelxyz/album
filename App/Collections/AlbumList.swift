import SwiftUI

/// The add-to-album list: type two letters, press Return. Arrows move, Escape closes. The same panel asks for the name
/// of a new album when there are no photos to add.
struct AlbumList: View {
    var environment: AppEnvironment
    var prompt: AlbumPrompt

    @State private var text = ""
    /// The row that Return takes; the first one while nil. The pointer does not change it: a row can come to rest under
    /// the pointer. It is an id, because the albums can change while the list is open.
    @State private var highlighted: AlbumChoice.ID?
    @State private var hovered: AlbumChoice.ID?
    @FocusState private var focused: Bool

    private var rows: [AlbumChoice] {
        AlbumChoice.rows(environment.albums, text: text, onlyNew: prompt.assetIDs.isEmpty)
    }

    private var highlightedIndex: Int {
        rows.firstIndex { $0.id == highlighted } ?? 0
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.rollBackground.opacity(0.72)
                .contentShape(Rectangle())
                .onTapGesture { close() }
            GeometryReader { proxy in
                panel(maxHeight: proxy.size.height * 0.66)
                    .frame(width: min(440, proxy.size.width * 0.86))
                    .frame(maxWidth: .infinity)
                    .padding(.top, proxy.size.height * 0.16)
            }
        }
        // In `onAppear` the field does not get the focus when the list has albums.
        .task { focused = true }
        .onChange(of: text) { highlighted = nil }
    }

    private func panel(maxHeight: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField(prompt.assetIDs.isEmpty ? "Name of the album" : "Add to album", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 18))
                .foregroundStyle(Color.rollInk)
                .padding(.horizontal, 12)
                .frame(height: 42)
                .focused($focused)
                .onSubmit { choose(highlightedIndex) }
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
                            Button { choose(index) } label: { line(row, on: index == highlightedIndex) }
                                .buttonStyle(.plain)
                                .onHover { inside in
                                    if inside { hovered = row.id } else if hovered == row.id { hovered = nil }
                                }
                                .id(row.id)
                        }
                    }
                }
                .scrollIndicators(.never)
                .frame(maxHeight: min(CGFloat(rows.count) * 46, maxHeight))
                .onChange(of: highlighted) { _, id in
                    if let id { scroll.scrollTo(id) }
                }
            }
            if !prompt.assetIDs.isEmpty {
                Text("\(Formats.count(prompt.assetIDs.count, "photo")). Type two letters and press Return.")
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.rollMuted)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
            }
        }
        .padding(8)
        .rollPanel()
    }

    private func line(_ row: AlbumChoice, on: Bool) -> some View {
        HStack(spacing: 10) {
            switch row {
            case .existing(let album):
                ThumbnailImage(hash: album.coverHashes.first, tier: 256, loader: environment.thumbnails)
                    .frame(width: 32, height: 32)
                Text(album.name).lineLimit(1)
                Spacer(minLength: 8)
                Text(album.count.formatted()).monospacedDigit().foregroundStyle(Color.rollMuted)
            case .new(let name):
                GlyphIcon(.plus).frame(width: 32, height: 32)
                Text("New album “\(name)”").lineLimit(1)
                Spacer(minLength: 8)
            }
        }
        .font(.system(size: 13.5))
        .foregroundStyle(Color.rollInk)
        .padding(.horizontal, 10)
        .frame(height: 46)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous)
            .fill(on ? Color.rollFill2 : hovered == row.id ? Color.rollFill2.opacity(0.5) : .clear))
        .contentShape(Rectangle())
    }

    private func move(_ step: Int) -> KeyPress.Result {
        guard !rows.isEmpty else { return .handled }
        highlighted = rows[min(max(highlightedIndex + step, 0), rows.count - 1)].id
        return .handled
    }

    private func choose(_ index: Int) {
        guard rows.indices.contains(index) else { return }
        let ids = prompt.assetIDs
        switch rows[index] {
        // The name of a new album that exists already opens that album.
        case .existing(let album) where ids.isEmpty: environment.route = .collection(album.name)
        case .existing(let album): environment.addToAlbum(ids, name: album.name)
        case .new(let name): ids.isEmpty ? environment.makeAlbum(named: name) : environment.addToAlbum(ids, name: name)
        }
        close()
    }

    private func close() {
        environment.albumPrompt = nil
    }
}
