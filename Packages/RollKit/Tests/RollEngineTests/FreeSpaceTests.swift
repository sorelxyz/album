import Foundation
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import Synchronization
import XCTest

/// The free space of the real disk, as the app reads it. Other programs write to the same disk: a test that they disturbed runs again.
final class FreeSpaceTests: XCTestCase {
    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("FreeSpaceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// Read in another way than the app does it.
    private static func trueFree(_ folder: URL) -> Int64 {
        var info = statfs()
        XCTAssertEqual(statfs(folder.path, &info), 0)
        return Int64(info.f_bavail) * Int64(info.f_bsize)
    }

    private static func random(_ size: Int) -> Data {
        var data = Data(count: size)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        return data
    }

    func testTheReadingFollowsTheDisk() throws {
        let folder = try folder(), size: Int64 = 200_000_000
        let file = folder.appendingPathComponent("large"), data = Self.random(Int(size))
        for _ in 0..<8 {
            let before = try XCTUnwrap(FreeSpace.bytes(at: folder)), others = Self.trueFree(folder)
            XCTAssertLessThanOrEqual(before, others + 20_000_000)
            try data.write(to: file)
            let after = try XCTUnwrap(FreeSpace.bytes(at: folder)), written = others - Self.trueFree(folder)
            XCTAssertGreaterThanOrEqual(FreeSpace.taken(by: folder), size)
            try FileManager.default.removeItem(at: file)
            XCTAssertEqual(FreeSpace.taken(by: folder), 0)
            // The disk itself says that the file took its space, and nobody else changed much.
            guard abs(written - size) < size / 4 else { continue }
            XCTAssertEqual(Double(before - after), Double(size), accuracy: Double(size / 2))
            return
        }
        throw XCTSkip("Other programs changed the disk too much.")
    }

    func testOnlyWhatComesBackIsCounted() throws {
        let folder = try folder()
        XCTAssertNil(FreeSpace.bytes(at: folder.appendingPathComponent("not here")))
        XCTAssertEqual(FreeSpace.taken(by: folder.appendingPathComponent("not here")), 0)
        let file = folder.appendingPathComponent("work/a/file")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.random(5_000_000).write(to: file)
        XCTAssertGreaterThanOrEqual(FreeSpace.taken(by: folder.appendingPathComponent("work")), 5_000_000)
        // On APFS a copy shares its bytes: the file in the work folder frees nothing.
        try FileManager.default.copyItem(at: file, to: folder.appendingPathComponent("library"))
        XCTAssertLessThan(FreeSpace.taken(by: folder.appendingPathComponent("work")), 5_000_000)
    }

    // MARK: - Fill in on the real disk

    /// A place with `count` originals of `size` random bytes, a catalog that knows them, and the filler of the app.
    private func prepare(
        count: Int, size: Int, freeBytes: @escaping @Sendable (URL) -> Int64?
    ) async throws -> (filler: PhotoFiller, catalog: Catalog, library: URL, ids: [Int64]) {
        let root = try folder()
        let (cloud, library, scratch) = (
            root.appendingPathComponent("cloud"), root.appendingPathComponent("library"), root.appendingPathComponent("scratch"))
        for url in [cloud, library, scratch] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let daily = AgeIdentity.generate()
        for index in 0..<count {
            let data = Self.random(size)
            var hasher = SHA256Hasher()
            hasher.update(data)
            let asset = Asset(
                contentHash: hasher.hex(), originalName: "P\(index).JPG", kind: .photo,
                captureDate: Date(timeIntervalSince1970: 1_750_000_000), byteSize: Int64(size), remoteID: RemoteID.make(), importedAt: Date())
            let original = cloud.appendingPathComponent(RemoteKeys.original(asset))
            try FileManager.default.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Age.encrypt(data, recipients: [daily.recipient]).write(to: original)
            try Age.encrypt(Sidecar(asset: asset, collections: [], subjects: []).encoded(), recipients: [daily.recipient])
                .write(to: cloud.appendingPathComponent(RemoteKeys.sidecar(asset)))
        }
        let place = BackupPlace(
            settings: DestinationSettings(id: "hot", kind: .local, path: cloud.path), destination: LocalFolderDestination(id: "hot", root: cloud))
        let reader = BackupReader(places: [place], timings: .standard, scratch: scratch)
        let catalog = try Catalog(path: root.appendingPathComponent("catalog.sqlite"))
        var listing = BackupListing()
        listing.places["hot"] = try await reader.photos(in: place, hasPhotos: true)
        let matcher = BackupMatcher(catalog: catalog, listing: listing, archives: [], now: Date())
        let details = try await reader.details(of: matcher.unknownNames(), in: listing, daily: daily)
        try catalog.apply(matcher.changes(details: details, seen: []).0, now: Date())
        let copies = StandInCopies()
        let filler = PhotoFiller(
            catalog: catalog, reader: reader, daily: daily, libraryRoot: library, thumbsRoot: root.appendingPathComponent("thumbs"),
            configured: ["hot"],
            copies: LocalCopies(
                catalog: catalog, appSupport: root.appendingPathComponent("support"), maker: copies.maker, clock: { Date() }, build: "1",
                lock: AsyncLock()),
            clock: { Date() }, freeBytes: freeBytes, claims: SpaceClaims(), thumbnailsMade: { _ in }, step: { _ in })
        return (filler, catalog, library, try catalog.allAssets().compactMap(\.id))
    }

    /// How many of six originals stay on this Mac when three lanes bring them, and the disk has room for two and a half above the floor.
    /// `free` is what the disk says, without the space that is not for this test.
    private func keptOfSix(size: Int64, free: @escaping @Sendable (_ library: URL) -> Int64?) async throws -> Int {
        let shift = Mutex<Int64>(0)
        let (filler, catalog, library, ids) = try await prepare(count: 6, size: Int(size)) { url in
            free(url).map { $0 - shift.withLock { $0 } }
        }
        let first = try XCTUnwrap(free(library))
        shift.withLock { $0 = first - FillInSpace.floor - size * 5 / 2 }
        await withTaskGroup(of: Void.self) { group in
            for lane in 0..<3 {
                group.addTask {
                    for id in ids where Int(id) % 3 == lane { try? await filler.work(on: id) }
                }
            }
        }
        return try ids.count { try catalog.asset(id: $0)?.localPath != nil }
    }

    /// The files of the test are the only ones on this disk.
    func testTheFloorHoldsWithThreeLanes() async throws {
        let kept = try await keptOfSix(size: 20_000_000) { library in
            100_000_000_000 - FreeSpace.taken(by: library.deletingLastPathComponent())
        }
        XCTAssertEqual(kept, 2)
    }

    /// The same with the reading of the app. It is never more than the disk has at that moment.
    func testTheFloorHoldsOnTheRealDisk() async throws {
        let size: Int64 = 60_000_000
        for _ in 0..<4 {
            let others = Mutex<(least: Int64, most: Int64)>((.max, .min)), stale = Mutex<Int64>(0)
            let kept = try await keptOfSix(size: size) { library in
                let truth = Self.trueFree(library), own = FreeSpace.taken(by: library.deletingLastPathComponent())
                guard let bytes = FreeSpace.bytes(at: library) else { return nil }
                stale.withLock { $0 = max($0, bytes - truth) }
                others.withLock { $0 = (min($0.least, truth + own), max($0.most, truth + own)) }
                return bytes
            }
            XCTAssertLessThan(stale.withLock { $0 }, size / 2)
            guard others.withLock({ $0.most - $0.least }) < size / 3 else { continue }
            XCTAssertEqual(kept, 2)
            return
        }
        throw XCTSkip("Other programs changed the disk too much.")
    }

    // MARK: - What the lanes take

    /// Another lane brings a large video. The user opens a small photo, and the disk has room for it now.
    func testAWantedPhotoDoesNotWaitForAVideo() async throws {
        let (filler, catalog, _, ids) = try await prepare(count: 2, size: 5000) { _ in 45_000_000_000 }
        let video = SpaceClaims.Amount(disk: 44_000_000_000)
        let isTaken = try await filler.claims.claim(video, room: { _ in .init(free: 45_000_000_000) }, rule: { _ in true })
        XCTAssertTrue(isTaken)
        let others = Task { try await filler.work(on: ids[0]) }
        let wanted = Task { try await filler.work(on: ids[1], isWanted: true) }
        for _ in 0..<200 {
            if try catalog.asset(id: ids[1])?.localPath != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNotNil(try catalog.asset(id: ids[1])?.localPath, "the photo waits for the video")
        XCTAssertNil(try catalog.asset(id: ids[0])?.localPath, "nobody asked for this one")
        filler.claims.release(video)
        try await wanted.value
        try await others.value
        XCTAssertNotNil(try catalog.asset(id: ids[0])?.localPath)
    }

    /// A photo whose files are on the disk already takes only the rest of its claim.
    func testWhatIsWrittenIsNotCountedTwice() async throws {
        let work = try folder(), claims = SpaceClaims()
        let first = SpaceClaims.Amount(disk: 30_000_000, folder: work)
        let free = Mutex<Int64>(50_000_000)
        let room: @Sendable ([SpaceClaims.Amount]) -> SpaceClaims.Room = { claimed in
            .init(free: free.withLock { $0 } - claimed.reduce(0) { $0 + $1.disk })
        }
        let isFirst = try await claims.claim(first, room: room, rule: { $0.free >= 30_000_000 })
        XCTAssertTrue(isFirst)
        try Self.random(20_000_000).write(to: work.appendingPathComponent("object"))
        free.withLock { $0 -= 20_000_000 }
        // 30 are free and the first photo still needs 10. 25 more are only there when it is finished: this one waits.
        let second = SpaceClaims.Amount(disk: 1)
        let fits = Task { try await claims.claim(second, room: room, rule: { $0.free >= 19_000_000 }) }
        let isLate = Task {
            try await Task.sleep(for: .seconds(5))
            XCTFail("the written bytes count twice")
            // The first photo is finished: nothing waits any more.
            claims.release(first)
        }
        let fitsNow = try await fits.value
        isLate.cancel()
        XCTAssertTrue(fitsNow)
        claims.release(second)
        let waits = Task { try await claims.claim(second, room: room, rule: { $0.free >= 45_000_000 }) }
        try await Task.sleep(for: .milliseconds(300))
        // The files go and their room is free at the same moment, as on a disk.
        try free.withLock {
            try FileManager.default.removeItem(at: work)
            $0 += 20_000_000
        }
        claims.release(first)
        let fitsLater = try await waits.value
        XCTAssertTrue(fitsLater)
    }
}
