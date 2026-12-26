import CoreGraphics
import Foundation
import Observation
import RollCore
import RollEngine

/// The photos on the wall of the backup page, and where each of them is.
///
/// The oldest import is first, in the order in which the backup takes them: the colours grow from the top to the bottom, and
/// new photos come at the end without moving the others. The whole library is read when the page opens and when the library
/// changes. While the backup runs, only the photos whose uploads changed are read (`Catalog.backupStates`).
@MainActor
@Observable
final class BackupWall {
    /// Goes up when the photos or their shapes changed.
    private(set) var version = 0
    /// Goes up when only the states of photos changed.
    private(set) var changes = 0
    private(set) var counts = BackupBar.Counts()
    /// Goes up when pictures can have changed under the same photo (an edit).
    private(set) var pictures = 0

    // Observed through `version` and `changes`: one change of many photos is one change of the page.
    @ObservationIgnored private(set) var photos: [BackupPhoto] = []
    @ObservationIgnored private var indexByID: [Int64: Int] = [:]

    @ObservationIgnored private let reads = Coalescer()
    @ObservationIgnored private var readsAll = false
    @ObservationIgnored private var lastRead = Date.distantPast
    @ObservationIgnored private var catalog: Catalog?
    /// Between two reads, so that a fast backup does not read all the time.
    @ObservationIgnored private let pause: Duration

    /// The places whose files count. Nil until the first read.
    @ObservationIgnored private var places: [String]?

    nonisolated static let clouds = [BackupTexts.Stage.copy1, .copy2].compactMap(\.destinationID)

    /// The places whose files the engine counts now: not a drive that nobody looked at since it was connected. Nil before
    /// the first status, when nobody knows it.
    nonisolated static func confirmed(_ status: EngineStatus?) -> [String]? {
        guard let status else { return nil }
        return clouds.filter { id in status.destinations.first { $0.id == id }?.isUnchecked != true }
    }

    init(pause: Duration = .milliseconds(500)) {
        self.pause = pause
    }

    // MARK: Reading

    /// Reads the whole library, off the main thread. `follow` keeps to the same `places`.
    func read(_ catalog: Catalog, places: [String] = BackupWall.clouds) {
        self.places = places
        readsAll = true
        run(catalog)
    }

    /// Reads the photos whose uploads changed since the last read. Nothing before the first one.
    func follow(_ catalog: Catalog) {
        guard places != nil else { return }
        run(catalog)
    }

    private func run(_ catalog: Catalog) {
        self.catalog = catalog
        reads.run { [weak self] in
            guard let self else { return }
            await readOnce()
            try? await Task.sleep(for: pause)
        }
    }

    private func readOnce() async {
        guard let catalog, let places else { return }
        let all = readsAll, started = Date()
        readsAll = false
        if all {
            let overview = await Task.detached(priority: .userInitiated) {
                (try? catalog.backupOverview(destinationIDs: places, limit: .max)).map { overview in
                    (Array(overview.photos.reversed()), BackupBar.Counts(
                        inBothClouds: overview.inBothClouds, inOneCloud: overview.inOneCloud,
                        onlyOnThisMac: overview.onlyOnThisMac))
                }
            }.value
            guard let (photos, counts) = overview, catalog === self.catalog, places == self.places else { return }
            show(photos, counts)
        } else {
            // A job is stamped a moment before it is saved: look back a little.
            let since = lastRead.addingTimeInterval(-10)
            let states = await Task.detached(priority: .userInitiated) {
                (try? catalog.backupStates(changedSince: since, destinationIDs: places)) ?? [:]
            }.value
            guard catalog === self.catalog, places == self.places else { return }
            apply(states)
        }
        lastRead = started
    }

    /// Shows these photos, the oldest import first.
    func show(_ photos: [BackupPhoto], _ counts: BackupBar.Counts) {
        if counts != self.counts { self.counts = counts }
        guard photos != self.photos else { return }
        let same = photos.count == self.photos.count
            && zip(photos, self.photos).allSatisfy { $0.assetID == $1.assetID && $0.ratio == $1.ratio }
        self.photos = photos
        if same {
            changes += 1
        } else {
            indexByID = Dictionary(uniqueKeysWithValues: photos.enumerated().map { ($1.assetID, $0) })
            version += 1
        }
    }

    /// Changes the states of these photos. A photo that is not on the wall yet comes with the next read of the library.
    func apply(_ states: [Int64: BackupPhoto.State]) {
        var counts = counts
        var changed = false
        for (id, state) in states {
            guard let index = indexByID[id], photos[index].state != state else { continue }
            counts[photos[index].state] -= 1
            counts[state] += 1
            photos[index].state = state
            changed = true
        }
        guard changed else { return }
        self.counts = counts
        changes += 1
    }

    /// The photos were on another page: an edit there gives new pictures.
    func readPicturesAgain() { pictures += 1 }

    // MARK: Layout

    static let gap = 3.0

    @ObservationIgnored private var layout: (version: Int, width: Double, rowHeight: Double, rows: JustifiedRows)?

    /// The rows for a width. They stay until the photos or the size change.
    func rows(width: Double, rowHeight: Double) -> JustifiedRows {
        if let layout, layout.version == version, layout.width == width, layout.rowHeight == rowHeight { return layout.rows }
        let rows = JustifiedRows(aspects: photos.map(\.ratio), width: width, targetHeight: rowHeight, gap: Self.gap)
        layout = (version, width, rowHeight, rows)
        return rows
    }

    /// Where the backup works now: the first of the last photos that wait. The newest photo when none waits.
    var front: Int? {
        guard let last = photos.lastIndex(where: { $0.state != .inBothClouds }) else {
            return photos.isEmpty ? nil : photos.count - 1
        }
        return photos[..<last].lastIndex { $0.state == .inBothClouds }.map { $0 + 1 } ?? 0
    }
}

private extension BackupBar.Counts {
    subscript(state: BackupPhoto.State) -> Int {
        get {
            switch state {
            case .inBothClouds: inBothClouds
            case .inOneCloud: inOneCloud
            case .onlyOnThisMac: onlyOnThisMac
            }
        }
        set {
            switch state {
            case .inBothClouds: inBothClouds = newValue
            case .inOneCloud: inOneCloud = newValue
            case .onlyOnThisMac: onlyOnThisMac = newValue
            }
        }
    }
}

/// The small pictures of the wall: in colour, and in grey for a photo that waits. They are made from the smallest thumbnail
/// at the size of the wall, so that thousands fit in memory.
final class WallPictures: Sendable {
    final class Pair: Sendable {
        let colour: CGImage
        let grey: CGImage

        init(colour: CGImage, grey: CGImage) {
            self.colour = colour
            self.grey = grey
        }
    }

    /// The height in pixels: a row of 44 points on a sharp screen, with some room.
    static let height = 96

    private let thumbnails: ThumbnailLoader
    nonisolated(unsafe) private let cache = NSCache<NSString, Pair>()

    init(thumbnails: ThumbnailLoader) {
        self.thumbnails = thumbnails
        cache.totalCostLimit = 96 * 1024 * 1024
    }

    func cached(_ hash: String) -> Pair? { cache.object(forKey: hash as NSString) }

    func forget() { cache.removeAllObjects() }

    /// Nil when the photo has no thumbnail, or when the caller does not need it any more.
    func pair(_ hash: String) async -> Pair? {
        if let pair = cached(hash) { return pair }
        // Not through the memory of the library: a long wall would push the photos of the library out of it.
        let file = Task.detached(priority: .userInitiated) { [self] () -> Pair? in
            guard !Task.isCancelled, let image = ThumbnailLoader.decode(thumbnails.url(hash: hash, tier: ThumbnailLoader.tiers[0]))
            else { return nil }
            return make(image, hash)
        }
        let pair = await withTaskCancellationHandler { await file.value } onCancel: { file.cancel() }
        if Task.isCancelled || pair != nil { return pair }
        guard let image = await thumbnails.image(hash: hash, tier: ThumbnailLoader.tiers[0]) else { return nil }
        return await Task.detached(priority: .userInitiated) { [self] in make(image, hash) }.value
    }

    private func make(_ image: CGImage, _ hash: String) -> Pair? {
        guard let pair = Self.pair(image) else { return nil }
        cache.setObject(
            pair, forKey: hash as NSString,
            cost: pair.colour.bytesPerRow * pair.colour.height + pair.grey.bytesPerRow * pair.grey.height)
        return pair
    }

    static func pair(_ image: CGImage) -> Pair? {
        let height = min(Self.height, image.height)
        let width = max(1, Int((Double(image.width) * Double(height) / Double(max(image.height, 1))).rounded()))
        func draw(_ space: CFString, _ info: UInt32) -> CGImage? {
            guard let space = CGColorSpace(name: space), let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info)
            else { return nil }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return context.makeImage()
        }
        guard let colour = draw(
            CGColorSpace.sRGB, CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
            let grey = draw(CGColorSpace.genericGrayGamma2_2, CGImageAlphaInfo.none.rawValue)
        else { return nil }
        return Pair(colour: colour, grey: grey)
    }
}
