import AppKit
import Foundation
import ImageIO
import Synchronization

/// Loads thumbnail JPEGs from `thumbs/<hash[0..2]>/<hash>-<tier>.jpg` (the first two
/// characters of the content hash name the folder) and keeps decoded images in memory.
///
/// - Each (hash, tier) request decodes at most once at a time: later requests for the same
///   key wait for the decode that is already running.
/// - A decode stops (between files) when every request that waits for it is cancelled.
///   Prefetches have no waiting request; they stop when a newer `prefetch` call no longer
///   wants them.
/// - Requests run at `.userInitiated`, prefetches at `.utility`. A request that waits for a
///   prefetch raises its priority (Swift escalates the awaited task).
///
/// `NSCache` is thread-safe and the in-flight table is behind a `Mutex`, so the class is
/// safe to share between tasks.
final class ThumbnailLoader: @unchecked Sendable {
    /// Thumbnail sizes on disk: the maximum pixel size of the long edge.
    static let tiers = [256, 512, 1024, 2560]

    let directory: URL
    private let cache = NSCache<NSString, CGImage>()
    private let decodeFile: @Sendable (URL) -> CGImage?
    private let inFlight = Mutex<[String: Entry]>([:])

    private struct Entry {
        var id: UUID
        var task: Task<CGImage?, Never>
        /// Requests that wait for the decode.
        var waiters: Set<UUID>
        /// Started by `prefetch`: keeps running without waiters until a newer prefetch drops it.
        var isPrefetch: Bool
    }

    /// - Parameter decode: reads one file; tests replace it to count and hold decodes.
    init(directory: URL, decode: @escaping @Sendable (URL) -> CGImage? = ThumbnailLoader.decode) {
        self.directory = directory
        decodeFile = decode
        cache.totalCostLimit = 512 * 1024 * 1024
    }

    /// The smallest tier that is at least `pixels` on the long edge (the largest tier when
    /// none is big enough).
    static func tier(forPixels pixels: CGFloat) -> Int {
        tiers.first { CGFloat($0) >= pixels } ?? tiers[tiers.count - 1]
    }

    func url(hash: String, tier: Int) -> URL {
        directory
            .appending(path: String(hash.prefix(2)), directoryHint: .isDirectory)
            .appending(path: "\(hash)-\(tier).jpg", directoryHint: .notDirectory)
    }

    /// The decoded image when it is in memory, at `tier` or a larger tier.
    func cachedImage(hash: String, tier: Int) -> CGImage? {
        for candidate in Self.tiers where candidate >= tier {
            if let image = cache.object(forKey: cacheKey(hash, candidate)) { return image }
        }
        return nil
    }

    /// Loads the image at `tier`. When that file is missing, the nearest other tier is used
    /// (larger first). Nil when the asset has no thumbnail or the caller was cancelled.
    func image(hash: String, tier: Int) async -> CGImage? {
        if let cached = cachedImage(hash: hash, tier: tier) { return cached }
        let key = requestKey(hash, tier)
        let waiter = UUID()
        let task = inFlight.withLock { table -> Task<CGImage?, Never> in
            if var entry = table[key] {
                entry.waiters.insert(waiter)
                table[key] = entry
                return entry.task
            }
            let entry = makeEntry(key: key, hash: hash, tier: tier, priority: .userInitiated, prefetch: false)
            var waiting = entry
            waiting.waiters = [waiter]
            table[key] = waiting
            return entry.task
        }
        return await withTaskCancellationHandler {
            let image = await task.value
            leave(key: key, waiter: waiter)
            return Task.isCancelled ? nil : image
        } onCancel: {
            leave(key: key, waiter: waiter)
        }
    }

    /// Starts loading images that will be needed soon, at `.utility` priority. Files that
    /// are in memory or already loading are not loaded again. Prefetches from an earlier
    /// call that are not in `hashes` and that no request waits for are cancelled.
    func prefetch(hashes: [String], tier: Int) {
        prefetch(hashes.map { ($0, tier) })
    }

    /// The same for images of more than one size.
    func prefetch(_ images: [(hash: String, tier: Int)]) {
        var imageByKey: [String: (hash: String, tier: Int)] = [:]
        for image in images where cachedImage(hash: image.hash, tier: image.tier) == nil {
            imageByKey[requestKey(image.hash, image.tier)] = image
        }
        let wanted = Set(imageByKey.keys)
        inFlight.withLock { table in
            for (key, entry) in table where entry.isPrefetch && entry.waiters.isEmpty && !wanted.contains(key) {
                entry.task.cancel()
                table[key] = nil
            }
            for key in wanted where table[key] == nil {
                guard let image = imageByKey[key] else { continue }
                table[key] = makeEntry(key: key, hash: image.hash, tier: image.tier, priority: .utility, prefetch: true)
            }
        }
    }

    // MARK: Edits

    /// Counts `invalidate` calls per hash; a decode that started before one is not cached.
    private let generations = Mutex<[String: Int]>([:])

    private func generation(of hash: String) -> Int {
        generations.withLock { $0[hash] ?? 0 }
    }

    /// Forgets every decoded tier of `hash` and stops its decodes: the engine wrote new files (an edit).
    func invalidate(hash: String) {
        generations.withLock { $0[hash, default: 0] += 1 }
        for tier in Self.tiers {
            cache.removeObject(forKey: cacheKey(hash, tier))
        }
        inFlight.withLock { table in
            for tier in Self.tiers {
                let key = requestKey(hash, tier)
                table[key]?.task.cancel()
                table[key] = nil
            }
        }
    }

    // MARK: Test support

    /// The number of decodes that are running or waiting to run.
    var inFlightCount: Int {
        inFlight.withLock { $0.count }
    }

    /// The number of requests that wait for the decode of (hash, tier).
    func waiterCount(hash: String, tier: Int) -> Int {
        inFlight.withLock { $0[requestKey(hash, tier)]?.waiters.count ?? 0 }
    }

    // MARK: Helpers

    /// Called with the lock held.
    private func makeEntry(key: String, hash: String, tier: Int, priority: TaskPriority, prefetch: Bool) -> Entry {
        let id = UUID()
        let candidates = Self.tiers.filter { $0 >= tier } + Self.tiers.filter { $0 < tier }.reversed()
        let started = generation(of: hash)
        let task = Task.detached(priority: priority) { [self] () -> CGImage? in
            defer { finish(key: key, id: id) }
            for candidate in candidates {
                if Task.isCancelled { return nil }
                if let image = cache.object(forKey: cacheKey(hash, candidate)) { return image }
                if let image = decodeFile(url(hash: hash, tier: candidate)) {
                    // An `invalidate` during the decode: the file may be the old one; do not keep it.
                    if generation(of: hash) != started { return nil }
                    cache.setObject(image, forKey: cacheKey(hash, candidate), cost: image.bytesPerRow * image.height)
                    return image
                }
            }
            return nil
        }
        return Entry(id: id, task: task, waiters: [], isPrefetch: prefetch)
    }

    /// The decode ended: remove its entry (unless a newer decode for the key replaced it).
    private func finish(key: String, id: UUID) {
        inFlight.withLock { table in
            if table[key]?.id == id { table[key] = nil }
        }
    }

    /// A request stopped waiting. The last request of a non-prefetch decode cancels it.
    private func leave(key: String, waiter: UUID) {
        inFlight.withLock { table in
            guard var entry = table[key], entry.waiters.remove(waiter) != nil else { return }
            if entry.waiters.isEmpty && !entry.isPrefetch {
                entry.task.cancel()
                table[key] = nil
            } else {
                table[key] = entry
            }
        }
    }

    private func requestKey(_ hash: String, _ tier: Int) -> String {
        "\(hash)-\(tier)"
    }

    private func cacheKey(_ hash: String, _ tier: Int) -> NSString {
        "\(hash)-\(tier)" as NSString
    }

    @Sendable static func decode(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        else { return nil }
        return CGImageSourceCreateImageAtIndex(
            source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
    }
}
