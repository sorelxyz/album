import CoreGraphics
import Foundation
import RollCore
import RollIngest

// MARK: - Groups

extension Engine {
    public func groupPhotos(ids: [Int64]) async throws {
        try requireChangesAllowed()
        try catalog.groupPhotos(ids: ids)
        emitEvent(.assetsChanged)
    }

    public func takeOutOfGroup(ids: [Int64]) async throws {
        try requireChangesAllowed()
        try catalog.takeOutOfGroup(ids: ids)
        emitEvent(.assetsChanged)
    }

    public func putOnTop(assetID: Int64) async throws {
        try requireChangesAllowed()
        try catalog.putOnTop(assetID: assetID)
        emitEvent(.assetsChanged)
    }

    /// Tests: schedules a scan and waits until no scan runs.
    func waitForGroupScan() async {
        await groups.schedule()
        await groups.waitUntilIdle()
    }
}

/// Finds the photos that belong together, in the background, one photo at a time, oldest first: the same camera, a few seconds
/// apart, and alike. Each photo is compared with the one before it, and with the one after it when that one was here already.
/// It is saved in one transaction, so a scan that stops (quit, low battery) goes on where it stopped and never looks at a photo
/// twice. At most one scan runs. It reads only thumbnails.
actor GroupScanner {
    /// The most time between two photos of a group.
    static let mostSeconds: TimeInterval = 10
    /// Photos fetched per catalog read.
    static let batchSize = 16
    /// How long the scan waits before it checks the battery again.
    static let batteryWait: Duration = .seconds(60)
    /// The library shows the groups that were found after this time of scanning.
    static let changeEverySeconds: TimeInterval = 10
    /// A print is needed again for the next photo or two only.
    private static let mostPrints = 64

    private let catalog: Catalog
    private let thumbsRoot: URL
    private let isOn: Bool
    private let batteryLow: @Sendable () -> Bool
    private let makePrint: @Sendable (Asset, URL) -> PhotoLikeness.Print?
    private let onChange: @Sendable () -> Void

    /// Of the last photos, only while a scan runs.
    private var prints: [Int64: PhotoLikeness.Print] = [:]
    private var task: Task<Void, Never>?
    private var again = false
    private var stopped = false
    private var paused = false

    init(
        catalog: Catalog, thumbsRoot: URL, isOn: Bool, batteryLow: (@Sendable () -> Bool)?,
        print: (@Sendable (Asset, URL) -> PhotoLikeness.Print?)?, onChange: @escaping @Sendable () -> Void
    ) {
        self.catalog = catalog
        self.thumbsRoot = thumbsRoot
        self.isOn = isOn
        self.batteryLow = batteryLow ?? {
            let battery = PowerNetworkPolicy.readBattery()
            return battery.onBattery && (battery.level ?? 1) < PowerNetworkPolicy.lowBatteryLevel
        }
        self.makePrint = print ?? { Self.print(of: $0, thumbsRoot: $1) }
        self.onChange = onChange
    }

    // MARK: Running

    /// Starts a scan; while one runs, it makes one more pass when it ends.
    func schedule() {
        guard isOn, !stopped, !paused else { return }
        if task != nil {
            again = true
            return
        }
        task = Task { await self.run() }
    }

    /// Stops the scan after the photo in progress; no scan starts again.
    func stop() async {
        stopped = true
        task?.cancel()
        await waitUntilIdle()
    }

    func waitUntilIdle() async {
        while let running = task { await running.value }
    }

    /// Ends the scan after the photo in progress, until `resume`: the whole catalog is about to be replaced.
    func pause() async {
        paused = true
        task?.cancel()
        await waitUntilIdle()
    }

    func resume() {
        paused = false
        schedule()
    }

    private func run() async {
        repeat {
            again = false
            await scanPending()
        } while again && !stopped && !paused && !Task.isCancelled
        prints = [:]
        task = nil
    }

    private func scanPending() async {
        var hasNews = false
        var lastChange = Date()
        /// Photos without thumbnails: the next scan tries them again.
        var skipped = Set<Int64>()
        defer { if hasNews { onChange() } }
        while !stopped && !Task.isCancelled {
            if batteryLow() {
                try? await Task.sleep(for: Self.batteryWait)
                continue
            }
            guard let batch = try? catalog.assetsNeedingLikeness(limit: Self.batchSize, excluding: skipped), !batch.isEmpty
            else { return }
            for asset in batch {
                if stopped || Task.isCancelled || batteryLow() { break }
                do {
                    if try await scan(asset) { hasNews = true }
                } catch is NoPicture {
                    if let id = asset.id { skipped.insert(id) }
                } catch {
                    // The catalog failed: stop, and go on with the next schedule.
                    return
                }
                if hasNews, Date().timeIntervalSince(lastChange) >= Self.changeEverySeconds {
                    onChange()
                    (hasNews, lastChange) = (false, Date())
                }
            }
        }
    }

    private struct NoPicture: Error {}

    /// Compares one photo with its neighbours. Returns true when a group changed.
    private func scan(_ asset: Asset) async throws -> Bool {
        guard let id = asset.id else { return false }
        let thumbsRoot = self.thumbsRoot
        guard let sharpness = await Task.detached(priority: .utility, operation: {
            Self.thumbnail(of: asset, .large, thumbsRoot: thumbsRoot).map(PhotoLikeness.sharpness)
        }).value else { throw NoPicture() }
        let (before, after) = try catalog.neighboursInTime(of: asset, within: Self.mostSeconds)
        var alike: [Int64] = []
        for neighbour in [before, after].compactMap(\.self) {
            // Only here: a print takes the most time, and most photos stand alone.
            guard let own = await print(of: asset) else { throw NoPicture() }
            guard let other = await print(of: neighbour), let distance = try? PhotoLikeness.distance(own, other),
                  distance <= PhotoLikeness.mostDistance, let neighbourID = neighbour.id else { continue }
            alike.append(neighbourID)
        }
        return try catalog.saveLikeness(assetID: id, sharpness: sharpness, alike: alike, scannedAt: Date())
    }

    private func print(of asset: Asset) async -> PhotoLikeness.Print? {
        guard let id = asset.id else { return nil }
        if let known = prints[id] { return known }
        let make = makePrint, thumbsRoot = self.thumbsRoot
        let made = await Task.detached(priority: .utility) { make(asset, thumbsRoot) }.value
        if prints.count >= Self.mostPrints { prints = [:] }
        prints[id] = made
        return made
    }

    // MARK: Pictures

    private static func print(of asset: Asset, thumbsRoot: URL) -> PhotoLikeness.Print? {
        thumbnail(of: asset, .medium, thumbsRoot: thumbsRoot).flatMap { try? PhotoLikeness.print($0) }
    }

    private static func thumbnail(of asset: Asset, _ tier: ThumbTier, thumbsRoot: URL) -> CGImage? {
        let url = ImportPipeline.thumbnailURL(root: thumbsRoot, contentHash: asset.contentHash, tier: tier)
        return try? FaceDetector.image(contentsOf: url, maxPixelSize: tier.rawValue)
    }
}
