import RollCore
import SwiftUI

/// What the details can do. Nil actions hide their control.
struct InfoDrawerActions {
    /// VoiceOver's escape gesture closes the panel; its icons in the bar do too.
    var close: (() -> Void)?
    var openPerson: ((Int64) -> Void)?
    var openCollection: ((String) -> Void)?
    /// A word of the sentence that is not a person.
    var search: ((SearchToken) -> Void)?
    /// Adds to an album by name, typed in place (a file on a card is not in the library, so the album list cannot
    /// take it).
    var addToCollection: ((String) -> Void)?
    /// Opens the album list.
    var addToAlbum: (() -> Void)?
    /// The original is on this Mac.
    var showInFinder: (() -> Void)?
    /// The original is only in the cloud.
    var downloadOriginal: (() -> Void)?
    /// The photo that an AI edit was made from.
    var openOriginal: (() -> Void)?
    /// Saves the location of a photo; an empty text takes it away.
    var setLocation: ((Int64, String) -> Void)?
    /// The field of the location is closed: the keys go back to the photo.
    var endTyping: (() -> Void)?

    static var none: InfoDrawerActions { InfoDrawerActions() }
}

/// The details of a photo: the sentence, then rows with an icon each.
struct InfoDrawer: View {
    var model: InfoDrawerModel
    var actions: InfoDrawerActions = .none
    /// Loads the faces and the album pictures; nil in the importer.
    var loader: ThumbnailLoader?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                sentence
                if let row = model.dateRow { InfoRow(row) }
                if model.place != nil || actions.setLocation != nil { location }
                ForEach([model.exposureRow, model.lensRow].compactMap { $0 }, id: \.glyph) { InfoRow($0) }
                if !model.people.isEmpty { people }
                if !model.collections.isEmpty || actions.addToAlbum != nil || actions.addToCollection != nil { albums }
                if !model.subjects.isEmpty { subjects }
                if let row = model.fileRow { file(row) }
                if let row = model.cloudRow { InfoRow(row).help(model.copies) }
            }
            .padding(EdgeInsets(top: 22, leading: 22, bottom: 26, trailing: 22))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never)
    }

    private var sentence: some View {
        let isLinked = actions.openPerson != nil || actions.search != nil
        return VStack(alignment: .leading, spacing: 10) {
            SentenceView(sentence: model.sentence(), open: isLinked ? { open($0) } : nil)
            if model.originalID != nil, let show = actions.openOriginal {
                InfoDrawerButton(title: "Show the original", action: show).font(.system(size: 13.5))
            }
        }
        .padding(.top, 2)
        .padding(.bottom, 15)
    }

    private func open(_ link: PhotoSentence.Link) {
        switch link {
        case .person(let id): actions.openPerson?(id)
        case .place(let name): actions.search?(.place(name))
        case .month(let year, let month): actions.search?(.month(year: year, month: month))
        case .subject(let name): actions.search?(.subject(name))
        case .videos: actions.search?(.kind(.video))
        }
    }

    // MARK: Rows

    private var location: some View {
        InfoLine(glyph: .pin) {
            PhotoLocationRow(place: model.place, save: saveLocation, ended: { actions.endTyping?() }).id(model.assetID)
        }
    }

    /// For the photo that these details are of: the photo view can be at the next one already.
    private var saveLocation: ((String) -> Void)? {
        guard let save = actions.setLocation, let id = model.assetID else { return nil }
        return { save(id, $0) }
    }

    private var people: some View {
        InfoLine(glyph: .people, iconHeight: 28) {
            WrapStack(spacing: 14, lineSpacing: 8) {
                ForEach(model.people, id: \.id) { person in
                    PictureName(name: person.name ?? "Who is this?", isKnown: person.name != nil, isRound: true) {
                        picture(person.coverFaceID, hash: model.personCoverHashes[person.id])
                    } action: {
                        actions.openPerson?(person.id)
                    }
                    .disabled(actions.openPerson == nil)
                }
            }
        }
    }

    private var albums: some View {
        InfoLine(glyph: .albums, iconHeight: model.collections.isEmpty ? 18 : 28) {
            VStack(alignment: .leading, spacing: 8) {
                if !model.collections.isEmpty {
                    WrapStack(spacing: 14, lineSpacing: 8) {
                        ForEach(model.collections, id: \.id) { album in
                            PictureName(name: album.name) {
                                picture(nil, hash: model.collectionCoverHashes[album.id])
                            } action: {
                                actions.openCollection?(album.name)
                            }
                            .disabled(actions.openCollection == nil)
                        }
                    }
                }
                if let add = actions.addToAlbum {
                    InfoDrawerButton(title: "Add to album", action: add)
                } else if let add = actions.addToCollection {
                    AlbumNameField(add: add)
                }
            }
        }
    }

    private var subjects: some View {
        InfoLine(glyph: .eye) {
            WrapStack(spacing: 0, lineSpacing: 2) {
                ForEach(Array(model.subjects.enumerated()), id: \.element) { index, subject in
                    InfoDrawerButton(title: subject + (index < model.subjects.count - 1 ? ", " : "")) {
                        actions.search?(.subject(subject))
                    }
                    .disabled(actions.search == nil)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("In this photo")
    }

    private func file(_ row: InfoDrawerModel.Row) -> some View {
        InfoRow(row) {
            if let show = actions.showInFinder, model.isOnThisMac {
                InfoDrawerButton(title: "Show in Finder", action: show).padding(.top, 4)
            } else if let download = actions.downloadOriginal, model.canDownload {
                InfoDrawerButton(title: "Download original", action: download).padding(.top, 4)
            }
        }
    }

    @ViewBuilder private func picture(_ faceID: Int64?, hash: String?) -> some View {
        if let loader {
            if let faceID {
                FaceFileImage(faceID: faceID, fallbackHash: hash, loader: loader)
            } else {
                ThumbnailImage(hash: hash, tier: 256, loader: loader)
            }
        }
    }
}

// MARK: - Parts

/// An icon in a column of its own, and what belongs to it.
private struct InfoLine<Content: View>: View {
    var glyph: Glyph
    /// The height of the first line, where the icon is in the middle.
    var iconHeight: CGFloat = 18
    @ViewBuilder var content: Content

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            GlyphIcon(glyph)
                .foregroundStyle(Color.rollMuted)
                .frame(height: iconHeight)
            content
            Spacer(minLength: 0)
        }
        .font(.system(size: 13.5))
        .padding(.vertical, 11)
    }
}

/// Bold words, quieter words under them, and what can be done with it.
private struct InfoRow<Action: View>: View {
    var row: InfoDrawerModel.Row
    @ViewBuilder var action: Action

    init(_ row: InfoDrawerModel.Row, @ViewBuilder action: () -> Action) {
        self.row = row
        self.action = action()
    }

    init(_ row: InfoDrawerModel.Row) where Action == EmptyView {
        self.init(row) { EmptyView() }
    }

    var body: some View {
        InfoLine(glyph: row.glyph) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title).fontWeight(.semibold).foregroundStyle(Color.rollInk)
                if let detail = row.detail { Text(detail).foregroundStyle(Color.rollMuted) }
                action
            }
            .monospacedDigit()
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A small picture and a name: a person or an album.
private struct PictureName<Picture: View>: View {
    var name: String
    var isKnown = true
    var isRound = false
    @ViewBuilder var picture: Picture
    var action: () -> Void

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                picture
                    .frame(width: 28, height: 28)
                    .background(Color.rollFill)
                    .clipShape(isRound ? AnyShape(Circle()) : AnyShape(Rectangle()))
                    .accessibilityHidden(true)
                Text(name)
                    .underline(hovering && isEnabled)
                    .lineLimit(1)
                    .foregroundStyle(isKnown ? Color.rollInk : .rollMuted)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// Muted words that turn to ink under the pointer.
struct InfoDrawerButton: View {
    var title: String
    var action: () -> Void

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Text(title)
                .foregroundStyle(hovering && isEnabled ? Color.rollInk : .rollMuted)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// "Add to album" that turns into a field for the name.
private struct AlbumNameField: View {
    var add: (String) -> Void
    @State private var editing = false
    @State private var name = ""
    @FocusState private var focused: Bool

    var body: some View {
        if editing {
            TextField("Name of the album", text: $name)
                .rollField()
                .focused($focused)
                .onSubmit(submit)
                .onExitCommand { editing = false }
                .onAppear { focused = true }
        } else {
            InfoDrawerButton(title: "Add to album") { editing = true }
        }
    }

    private func submit() {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        editing = false
        self.name = ""
        if !name.isEmpty { add(name) }
    }
}

/// Wraps its children onto new lines.
struct WrapStack: Layout {
    var spacing: CGFloat
    var lineSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        return CGSize(width: frames.map(\.maxX).max() ?? 0, height: frames.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        // The size above is the widest line, so the wrap comes from the width that was offered.
        for (subview, frame) in zip(subviews, arrange(width: proposal.width ?? bounds.width, subviews: subviews)) {
            subview.place(
                at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                proposal: ProposedViewSize(width: frame.width, height: frame.height))
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [CGRect] {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var lineHeight: CGFloat = 0
        for subview in subviews {
            var size = subview.sizeThatFits(.unspecified)
            // A name that is longer than the line is cut, not pushed out of the panel.
            size.width = min(size.width, width)
            if x + size.width > width, x > 0 {
                x = 0
                y += lineHeight + lineSpacing
                lineHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        return frames
    }
}
