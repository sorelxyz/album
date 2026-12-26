import RollCore
import SwiftUI

/// An album as an open book: which photos are on which pages. Pure, for tests.
///
/// The first spread is the newest photo and the title page. Every other spread has two photos.
struct AlbumPages: Equatable {
    /// The content hashes of all photos, newest first.
    var photos: [String]

    /// The number of spreads: the title, then two photos each.
    var count: Int { 1 + photos.count / 2 }

    /// The photos of a spread, left and right. Nil is an empty page; the right page of spread 0 is the title.
    func spread(_ index: Int) -> (left: String?, right: String?) {
        func photo(_ i: Int) -> String? { photos.indices.contains(i) ? photos[i] : nil }
        return index <= 0 ? (photo(0), nil) : (photo(2 * index - 1), photo(2 * index))
    }

    /// The spreads that the pointer passes from the left edge of the book to the right one. A thick album skips some, so
    /// that each one has at least `step` points.
    func stops(width: CGFloat, step: CGFloat = 14) -> [Int] {
        let stops = min(count, max(2, Int(width / step)))
        guard stops > 1 else { return [0] }
        return (0..<stops).map { $0 * (count - 1) / (stops - 1) }
    }

    /// The spread at a part of the width, from 0 (the title) to 1 (the last one).
    func spread(at position: Double, width: CGFloat) -> Int {
        let stops = stops(width: width)
        return stops[min(stops.count - 1, max(0, Int(position * Double(stops.count))))]
    }

    /// The photos at `index` and at the two stops on each side of it: the pointer gets there next.
    func neighbours(of index: Int, width: CGFloat) -> [String] {
        let stops = stops(width: width)
        guard let place = stops.firstIndex(of: index) else { return [] }
        return stops[max(0, place - 2)...min(stops.count - 1, place + 2)]
            .flatMap { [spread($0).left, spread($0).right].compactMap(\.self) }
    }
}

/// The words of the albums page. Pure, for tests.
enum AlbumWords {
    /// "38 photos in 6 albums"; a photo in two albums counts once.
    static func detail(photos: Int, albums: Int) -> String {
        guard albums > 0 else { return "" }
        let count = Formats.count(albums, "album")
        return photos == 0 ? count : "\(Formats.count(photos, "photo")) in \(count)"
    }

    /// "August 2026", "2026" or "2024 to 2026".
    static func dates(from first: Date, to last: Date) -> String {
        func part(_ date: Date, _ pattern: String) -> String { Formats.date(date, pattern: pattern, offsetSeconds: nil) }
        let month = part(first, "MMMM yyyy")
        if month == part(last, "MMMM yyyy") { return month }
        let years = (part(first, "yyyy"), part(last, "yyyy"))
        return years.0 == years.1 ? years.0 : "\(years.0) to \(years.1)"
    }
}

/// An open book on the albums page: the cover photo on the left page, the title on the right one. Moving the pointer over
/// it turns its pages; a click opens the album; photos can be dropped on it.
struct AlbumBook: View {
    var environment: AppEnvironment
    var summary: CollectionSummary
    var pages: AlbumPages
    var width: CGFloat
    var open: () -> Void

    @State private var spread = 0
    @State private var hovering = false
    @State private var isHot = false
    @Environment(\.displayScale) private var displayScale

    private static let fold: CGFloat = 2
    private var page: CGSize {
        let width = (self.width - Self.fold) / 2
        return CGSize(width: width, height: (width * 1.06).rounded())
    }
    /// A photo fills the height of a page, so its long side is longer than the page. The largest thumbnails would be slow
    /// to turn.
    private var tier: Int { min(1024, ThumbnailLoader.tier(forPixels: page.height * 1.5 * displayScale)) }

    var body: some View {
        let photos = pages.spread(spread)
        Button(action: open) {
            HStack(spacing: Self.fold) {
                picture(photos.left)
                if spread == 0 { title } else { picture(photos.right) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onContinuousHover { phase in
            switch phase {
            case .active(let point): turn(to: point.x / width)
            case .ended:
                hovering = false
                spread = 0
            }
        }
        .onAppear { if let position = DevLaunchOptions.skim { turn(to: position) } }
        .contextMenu { AlbumMenu(environment: environment, album: summary.name, open: open) }
        .onDrop(of: [AssetDrag.type], isTargeted: $isHot) { _ in
            let ids = environment.draggedAssets
            guard !ids.isEmpty else { return false }
            environment.addToAlbum(ids, name: summary.name)
            return true
        }
        .accessibilityLabel("\(summary.name), \(spokenDetails.joined(separator: ", "))")
    }

    private var details: [String] {
        summary.count == 0
            ? ["No photos yet"]
            : [Formats.count(summary.count, "photo"), AlbumWords.dates(from: summary.firstDate, to: summary.lastDate)]
    }

    private var spokenDetails: [String] {
        details + [environment.sharing.share(album: summary.name).map(ShareTexts.mark)].compactMap(\.self)
    }

    private var title: some View {
        // 31 pt on the usual book of 430 pt.
        let size = min(36, max(24, width * 0.072))
        return VStack(alignment: .leading, spacing: 8) {
            Text(summary.name)
                .font(.system(size: size, weight: .bold))
                .tracking(-0.04 * size)
                .tightLines(fontSize: size)
                .foregroundStyle(isHot ? Color.rollOnInk : .rollInk)
                .minimumScaleFactor(0.6)
                // The capitals, not the line, start at the padding.
                .padding(.top, -0.2 * size)
            Spacer(minLength: 0)
            VStack(alignment: .leading, spacing: 3) {
                ForEach(details, id: \.self) { Text($0).lineLimit(1) }
            }
            .overlay(alignment: .topLeading) {
                // Above the details, so that they stay on the same line in every book.
                ShareMark(share: environment.sharing.share(album: summary.name), size: 16).offset(y: -24)
            }
            .font(.system(size: 13.5))
            .monospacedDigit()
            .foregroundStyle(isHot ? Color.rollOnInk : .rollMuted)
        }
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 24)
        .padding(.vertical, 22)
        .frame(width: page.width, height: page.height, alignment: .topLeading)
        .background(isHot ? Color.rollInk : (hovering ? .rollFill2 : .rollFill))
    }

    private func picture(_ hash: String?) -> some View {
        PagePicture(
            hash: hash, tier: tier, loader: environment.thumbnails, revision: environment.libraryRevision)
            .frame(width: page.width, height: page.height)
    }

    private func turn(to position: Double) {
        let next = pages.spread(at: position, width: width)
        guard next != spread || !hovering else { return }
        hovering = true
        spread = next
        environment.thumbnails.prefetch(hashes: pages.neighbours(of: next, width: width), tier: tier)
    }
}

/// A photo that fills a page. The last photo stays until the next one is here, so that turning pages does not flicker.
private struct PagePicture: View {
    var hash: String?
    var tier: Int
    var loader: ThumbnailLoader
    var revision: Int

    @State private var last: CGImage?

    private struct Request: Hashable {
        var hash: String?
        var tier: Int
        var revision: Int
    }

    var body: some View {
        let image = hash.flatMap { loader.cachedImage(hash: $0, tier: tier) ?? last }
        Color.rollFill
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                }
            }
            .clipped()
            .task(id: Request(hash: hash, tier: tier, revision: revision)) {
                guard let hash else {
                    last = nil
                    return
                }
                if let loaded = await loader.image(hash: hash, tier: tier) { last = loaded }
            }
    }
}
