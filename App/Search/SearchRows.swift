import SwiftUI

/// The left side of the search panel: the rows in their groups, or one line that says that there are none.
struct SearchRows: View {
    var environment: AppEnvironment
    var model: SearchModel

    static let fontSize: CGFloat = 13.5
    private static let top = "top"

    var body: some View {
        let highlighted = model.highlightedRow?.id
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    Color.clear.frame(height: 0).id(Self.top)
                    if let message = model.emptyMessage {
                        Text(message)
                            .foregroundStyle(Color.panelMuted)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                    }
                    ForEach(model.groups) { group in
                        if !group.title.isEmpty {
                            Text(group.title)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(Color.panelMuted)
                                .padding(.horizontal, 12)
                                .padding(.top, group.id == model.groups.first?.id ? 4 : 12)
                                .padding(.bottom, 4)
                                .accessibilityAddTraits(.isHeader)
                        }
                        ForEach(group.rows) { row in
                            SearchRowView(environment: environment, model: model, row: row, isOn: row.id == highlighted)
                                .onContinuousHover { if case .active = $0 { model.point(at: row) } }
                                .id(row.id)
                        }
                    }
                }
                .font(.system(size: Self.fontSize))
                .padding(.horizontal, 12)
                .padding(.bottom, 16)
            }
            .scrollIndicators(.never)
            .onChange(of: highlighted) { _, id in
                // The first row brings its group title with it.
                if model.highlighted == 0 { scroll.scrollTo(Self.top, anchor: .top) } else if let id { scroll.scrollTo(id) }
            }
            .onChange(of: model.text) { scroll.scrollTo(Self.top, anchor: .top) }
        }
    }
}

private struct SearchRowView: View {
    var environment: AppEnvironment
    var model: SearchModel
    var row: SearchRow
    var isOn: Bool

    var body: some View {
        Button { model.open(row) } label: {
            HStack(spacing: 12) {
                picture
                    .frame(width: 30, height: 30)
                Text(row.title)
                    .font(.system(size: SearchRows.fontSize, weight: .medium))
                    .foregroundStyle(Color.panelInk)
                    .lineLimit(1)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(SearchPanel.space)) } action: {
                        model.titleFrames[row.id] = $0
                    }
                    // The name itself is on its way to the bar.
                    .opacity(model.flight?.target == row.id ? 0 : 1)
                Spacer(minLength: 0)
                Text(row.count.formatted())
                    .monospacedDigit()
                    .foregroundStyle(Color.panelMuted)
            }
            .padding(.horizontal, 12)
            .frame(height: 42)
            .background(
                RoundedRectangle(cornerRadius: Theme.radiusControl, style: .continuous).fill(isOn ? Color.panelFill : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onDisappear { model.titleFrames[row.id] = nil }
        .help(row.title)
        .accessibilityLabel("\(row.title), \(row.count)")
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    @ViewBuilder
    private var picture: some View {
        switch row.picture {
        case .face(let id, let photo):
            FaceImage(faceID: id, fallbackHash: photo, engine: environment.engine, loader: environment.thumbnails)
                .clipShape(Circle())
                .invertedColors()
        case .photo(let hash):
            ThumbnailImage(hash: hash, tier: 256, loader: environment.thumbnails)
                .invertedColors()
        case .glyph(let glyph):
            GlyphIcon(glyph).foregroundStyle(Color.panelMuted)
        }
    }
}
