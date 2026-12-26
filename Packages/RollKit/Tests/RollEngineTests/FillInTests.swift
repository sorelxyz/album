import CoreGraphics
import Foundation
import ImageIO
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import Synchronization
import XCTest

/// Fill in: the originals come back in the background, and the clouds are checked.
final class FillInTests: XCTestCase {
    private static let gigabyte: Int64 = 1_000_000_000

    func testTheRuleForAFullDisk() {
        XCTAssertTrue(FillInSpace.keepsOriginal(byteSize: 1, freeBytes: 20_000_000_001))
        XCTAssertFalse(FillInSpace.keepsOriginal(byteSize: 2, freeBytes: 20_000_000_001))
        XCTAssertTrue(FillInSpace.canDownload(byteSize: Self.gigabyte, freeBytes: 5 * Self.gigabyte))
        XCTAssertFalse(FillInSpace.canDownload(byteSize: Self.gigabyte + 1, freeBytes: 5 * Self.gigabyte))
    }

    /// Below 20 GB no original is kept. A photo is finished without one only when both backup places were asked for it; the
    /// others stay open, with their pictures, until there is room.
    func testBelowTheFloorNoOriginalIsKept() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        // One photo is missing in cloud copy 2, one is damaged there.
        let (missing, damaged) = try (old.asset("P1015.JPG"), old.asset("P1016.JPG"))
        try old.clouds.cold.remove(RemoteKeys.original(missing))
        try old.clouds.cold.damage(RemoteKeys.original(damaged))
        let open = Set([missing.originalName, damaged.originalName])
        let free = Mutex(19 * Self.gigabyte)
        let mac = try old.newMac(self)
        // An original stays in the backup only when something on this Mac can show the photo without it.
        let copies = StandInCopies()
        let engine = try await mac.open {
            $0.freeBytes = { _ in free.withLock { $0 } }
            $0.copies = copies.maker
            $0.mayMakeCopies = { true }
        }
        try await mac.recover(old.passphrase)
        try await mac.wait("every photo that can be finished") { try self.unfinished(mac) == open }
        // Many tries later nothing changed, and nothing was downloaded again for a picture that is there.
        for _ in 0..<3 {
            mac.clock.advance(days: 0.05)
            try await Task.sleep(for: .milliseconds(400))
        }
        XCTAssertEqual(try unfinished(mac), open)
        XCTAssertEqual(regularFiles(under: mac.library), [])
        for asset in try engine.catalog.search(SearchQuery()) {
            XCTAssertNil(asset.localPath, asset.originalName)
            try assertThumbnails(of: asset, mac)
            let downloads = old.clouds.all.flatMap(\.downloads).filter { $0 == RemoteKeys.original(asset) }.count
            XCTAssertEqual(downloads, 1, asset.originalName)
            XCTAssertNotNil(engine.localCopies.readyURL(asset), asset.originalName)
            if !open.contains(asset.originalName) {
                let jobs = try engine.catalog.jobs(assetID: XCTUnwrap(asset.id)).filter { $0.status == .verified && $0.role != .editing }
                XCTAssertEqual(jobs.count, 4, asset.originalName)
            }
        }
        let status = await engine.recoveryStatus()
        XCTAssertEqual(status.message, FillInSpace.message)
        let health = await engine.status().health
        XCTAssertNotEqual(health, .safe)
        // A photo whose original is only in the clouds opens as always.
        let url = try await engine.originalURL(assetID: mac.id("P1012.JPG"))
        XCTAssertEqual(try sha256Hex(of: url), try mac.asset("P1012.JPG").contentHash)

        free.withLock { $0 = 100 * Self.gigabyte }
        mac.clock.advance(days: 0.05)
        try await mac.settle()
        try await mac.wait("a library that is safe") { await engine.status().health == .safe }
        for name in open { XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(mac.asset(name).localPath)), name) }
        XCTAssertEqual(old.clouds.hot.deletes + old.clouds.cold.deletes, [])
    }

    /// With one backup place, no new original is kept below the floor, and one that is on this Mac stays. A click brings one
    /// original all the same, as long as the disk has room at all.
    func testBelowTheFloorWithOneCloud() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let mac = try old.newMac(self, places: ["hot"])
        let engine = try await mac.open { $0.freeBytes = { _ in 5 * Self.gigabyte } }
        try await mac.add([OldLibrary.source.appendingPathComponent("Library/2025/06/P1015.JPG")])
        let path = try XCTUnwrap(mac.asset("P1015.JPG").localPath)
        try await mac.recover(old.passphrase)
        let others = Set(OldLibrary.names).subtracting(["P1015.JPG"])
        try await mac.wait("the pictures") {
            try engine.catalog.recoveryItems().values.allSatisfy { $0.state != .fill || $0.needsSpace }
        }
        for asset in try engine.catalog.search(SearchQuery()) { try assertThumbnails(of: asset, mac) }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(try unfinished(mac).intersection(OldLibrary.names), others)
        XCTAssertEqual(try mac.asset("P1015.JPG").localPath, path)
        XCTAssertEqual(regularFiles(under: mac.library).count, 1, "\(regularFiles(under: mac.library))")
        let status = await engine.recoveryStatus()
        XCTAssertEqual(status.message, FillInSpace.message)

        let clicked = try mac.asset("P1012.JPG")
        let url = try await engine.originalURL(assetID: XCTUnwrap(clicked.id))
        XCTAssertEqual(try sha256Hex(of: url), clicked.contentHash)
        XCTAssertTrue(url.path.hasPrefix(mac.library.path), url.path)
        XCTAssertEqual(regularFiles(under: mac.library).count, 2)
        let downloads = old.clouds.hot.downloads.count
        _ = try await engine.originalURL(assetID: XCTUnwrap(clicked.id))
        XCTAssertEqual(old.clouds.hot.downloads.count, downloads, "the second click finds the file")
    }

    /// While a backup place does not answer, a photo below the floor waits instead of being called safe.
    func testBelowTheFloorAPhotoWaitsForBothAnswers() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let mac = try old.newMac(self)
        let copies = StandInCopies()
        let engine = try await mac.open {
            $0.freeBytes = { _ in 19 * Self.gigabyte }
            $0.copies = copies.maker
            $0.mayMakeCopies = { true }
        }
        let found = try await engine.findLibrary(key: old.passphrase)
        old.clouds.cold.isDown = true
        try await engine.recoverLibrary(foundID: found.id, copyID: found.copies[0].id)
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(try unfinished(mac).intersection(OldLibrary.names), Set(OldLibrary.names))
        XCTAssertEqual(regularFiles(under: mac.library), [])
        old.clouds.cold.isDown = false
        mac.clock.advance(days: 0.1)
        try await mac.settle()
        XCTAssertEqual(regularFiles(under: mac.library), [])
    }

    /// Every picture comes before the checks in the clouds: a cloud that does not answer them holds nothing back, and the grid
    /// hears of each picture when it is there.
    func testPicturesDoNotWaitForTheChecks() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let mac = try old.newMac(self)
        let engine = try await mac.open { hooks in
            // Right after the first original is back, both clouds take every question and answer none.
            hooks.recoveryStep = { [clouds = old.clouds] in if $0 == .originalStored { for cloud in clouds.all { cloud.hangs = true } } }
        }
        let shown = Mutex<Set<String>>([])
        let stream = engine.events()
        let events = Task {
            for await case .thumbnailsChanged(let hashes) in stream { shown.withLock { $0.formUnion(hashes) } }
        }
        defer { events.cancel() }
        try await mac.recover(old.passphrase)
        let photos = try engine.catalog.search(SearchQuery())
        let hashes = Set(photos.filter { $0.kind == .photo }.map(\.contentHash))
        try await mac.wait("every picture", timeout: 20) { shown.withLock { $0.isSuperset(of: hashes) } }
        try await mac.wait("every original", timeout: 20) { try self.unfinished(mac).isEmpty }
        XCTAssertTrue(try engine.catalog.recoveryItems().values.contains { $0.state == .check })
        for cloud in old.clouds.all { cloud.hangs = false }
        try await mac.settle()
        try await mac.wait("a library that is safe") { await engine.status().health == .safe }
    }

    /// Three photos come back at the same time. Together they do not go below the floor.
    func testTheLanesShareTheRoom() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let sizes = try OldLibrary.names.map { try old.asset($0).byteSize }
        // For two of the three that come first.
        let room = try XCTUnwrap(sizes.max()) + XCTUnwrap(sizes.min())
        let mac = try old.newMac(self, places: ["hot"])
        let library = mac.library
        @Sendable func used() -> Int64 {
            regularFiles(under: library).reduce(0) { sum, name in
                sum + (((try? FileManager.default.attributesOfItem(atPath: library.appendingPathComponent(name).path))?[.size] as? Int64) ?? 0)
            }
        }
        let engine = try await mac.open { hooks in
            hooks.freeBytes = { _ in FillInSpace.floor + room - used() }
            // Every lane has its photo before the first one is kept.
            hooks.recoveryStep = { if $0 == .downloaded { try await Task.sleep(for: .milliseconds(300)) } }
        }
        try await mac.recover(old.passphrase)
        try await mac.wait("the pictures") {
            try engine.catalog.recoveryItems().values.allSatisfy { $0.state != .fill || $0.needsSpace }
        }
        for asset in try engine.catalog.search(SearchQuery()) { try assertThumbnails(of: asset, mac) }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertLessThanOrEqual(used(), room)
        XCTAssertGreaterThan(used(), 0, "what has room is kept")
    }

    /// Every lane waits until a large video is finished. The user opens one of the photos that wait there: it comes at once.
    func testAPhotoThatWaitsInTheBackgroundComesWhenItIsOpened() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let mac = try old.newMac(self)
        let engine = try await mac.open { $0.freeBytes = { _ in 45 * Self.gigabyte } }
        let claims = await engine.spaceClaims
        let video = SpaceClaims.Amount(disk: 30 * Self.gigabyte)
        let isTaken = try await claims.claim(video, room: { _ in .init(free: 45 * Self.gigabyte) }, rule: { _ in true })
        XCTAssertTrue(isTaken)
        try await mac.recover(old.passphrase)
        try await mac.wait("the lanes") { await engine.fillLanesInUse == Engine.fillLanes }
        let first = try XCTUnwrap(try engine.catalog.dueRecoveryItems(now: mac.clock.now(), limit: 1).first)
        let isOpen = Mutex(false)
        let opened = Task {
            defer { isOpen.withLock { $0 = true } }
            return try await engine.originalURL(assetID: first.assetID)
        }
        try await mac.wait("the opened photo", timeout: 20) { isOpen.withLock { $0 } }
        XCTAssertEqual(regularFiles(under: mac.library).count, 1)
        claims.release(video)
        let url = try await opened.value
        XCTAssertEqual(try sha256Hex(of: url), try engine.catalog.asset(id: first.assetID)?.contentHash)
        try await mac.settle()
        XCTAssertEqual(regularFiles(under: mac.library).count, try engine.catalog.allAssets().count { $0.purgedAt == nil })
        XCTAssertEqual(try engine.catalog.recoveryItems().values.map(\.attempts).max() ?? 0, 0)
    }

    /// The photos that still wait for their original.
    private func unfinished(_ mac: TestMac) throws -> Set<String> {
        let catalog = try XCTUnwrap(mac.engine).catalog
        return Set(try catalog.recoveryItems().values.filter { $0.state == .fill }.compactMap { try catalog.asset(id: $0.assetID)?.originalName })
    }

    private func thumbnail(of asset: Asset, _ tier: ThumbTier, _ mac: TestMac) -> URL {
        ImportPipeline.thumbnailURL(root: mac.config.thumbsURL, contentHash: asset.contentHash, tier: tier)
    }

    private func assertThumbnails(of asset: Asset, _ mac: TestMac, file: StaticString = #filePath, line: UInt = #line) throws {
        // The clip of the old library is no real video.
        for tier in ThumbTier.allCases where asset.kind == .photo {
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: thumbnail(of: asset, tier, mac).path), "\(asset.originalName) \(tier)", file: file, line: line)
        }
    }

    /// A full disk stops Fill in; it goes on when there is room again.
    func testAFullDiskWaits() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let free = Mutex(Self.gigabyte)
        let mac = try old.newMac(self)
        let engine = try await mac.open { $0.freeBytes = { _ in free.withLock { $0 } } }
        try await mac.recover(old.passphrase)
        try await mac.wait("the message") { await engine.recoveryStatus().message?.contains("disk is full") == true }
        XCTAssertEqual(try mac.names(), OldLibrary.names, "the library is there all the same")
        let status = await engine.recoveryStatus()
        XCTAssertEqual(status.waiting, [], "no photo counts as missing")
        free.withLock { $0 = 100 * Self.gigabyte }
        mac.clock.advance(days: 0.01)
        try await mac.settle()
        for asset in try engine.catalog.search(SearchQuery()) { XCTAssertNotNil(asset.localPath, asset.originalName) }
        let after = await engine.recoveryStatus()
        XCTAssertEqual(after, .idle)
    }

    /// Damaged in one cloud: the other one has it, and the damaged place gets it again. Damaged in both: Album says so.
    /// The damaged objects stay where they are.
    func testDamagedObjects() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let (one, both) = try (old.asset("P1015.JPG"), old.asset("P1016.JPG"))
        try old.clouds.hot.damage(RemoteKeys.original(one))
        for cloud in old.clouds.all { try cloud.damage(RemoteKeys.original(both)) }
        let before = try old.clouds.all.map { try $0.objects() }

        let mac = try old.newMac(self)
        let engine = try await mac.open()
        try await mac.recover(old.passphrase)
        try await mac.settle()
        XCTAssertEqual(try mac.names(), OldLibrary.names)
        let back = try mac.asset("P1015.JPG")
        XCTAssertEqual(try sha256Hex(of: URL(fileURLWithPath: XCTUnwrap(back.localPath))), one.contentHash)
        let status = await engine.recoveryStatus()
        XCTAssertEqual(status.waiting.map(\.name), ["P1016.JPG"])
        XCTAssertEqual(status.waiting.first?.reason, .missing)
        let backID = try XCTUnwrap(back.id)
        try await mac.wait("the copy in the damaged place") {
            try StagingStore.hasCompletePair(
                engine.catalog.jobs(assetID: backID).filter { $0.status == .verified }, destination: "hot", directory: mac.root)
        }
        let verified = try engine.catalog.jobs(assetID: backID).filter { $0.status == .verified }
        XCTAssertFalse(verified.contains { $0.remoteKey == RemoteKeys.original(one) && $0.destinationID == "hot" })
        for (cloud, objects) in zip(old.clouds.all, before) {
            let now = try cloud.objects()
            for (name, digest) in objects { XCTAssertEqual(now[name], digest, name) }
        }
        // The file is found again: the photo is complete, with what the catalog knew.
        try await mac.add([old.mac.library.appendingPathComponent("2025/06/P1016.JPG")])
        try await mac.settle()
        try await mac.wait("a library that is safe") { await engine.status().health == .safe }
        XCTAssertEqual(try mac.names(), OldLibrary.names)
    }

    /// Downloads that fail are no missing photos. And a click does not wait for the next try.
    /// The pause stops both directions, and the user has to know the one that matters more.
    func testAPauseSaysWhatElseStops() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let mac = try old.newMac(self)
        let engine = try await mac.open()
        try await engine.setUploadsPaused(true)
        try await mac.recover(old.passphrase)
        try await mac.wait("the reason") { await engine.recoveryStatus().message != nil }
        let message = await engine.recoveryStatus().message
        XCTAssertEqual(message, "Paused. New photos are not backed up either.")
    }

    func testAPhotoThatIsClickedComesFirst() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        for cloud in old.clouds.all { cloud.refuseDownloads { $0.hasPrefix("20") } }
        let mac = try old.newMac(self)
        let engine = try await mac.open()
        try await mac.recover(old.passphrase)
        try await mac.wait("a failed try of every photo") {
            try engine.catalog.recoveryItems().values.filter { $0.state == .fill && $0.attempts > 0 }.count == OldLibrary.names.count + 1
        }
        var status = await engine.recoveryStatus()
        XCTAssertEqual(status.waiting, [])
        XCTAssertEqual(status.phase, .fillingIn(done: 0, total: OldLibrary.names.count + 1))
        XCTAssertNotNil(status.message)

        let clicked = try mac.asset("P1012.JPG")
        let name = RemoteKeys.original(clicked)
        for cloud in old.clouds.all { cloud.refuseDownloads { $0.hasPrefix("20") && $0 != name } }
        let url = try await engine.originalURL(assetID: XCTUnwrap(clicked.id))
        XCTAssertEqual(try sha256Hex(of: url), clicked.contentHash)
        XCTAssertEqual(try mac.asset("P1012.JPG").localPath, url.path)
        // One that cannot come says why, and nothing about it changes.
        do {
            _ = try await engine.originalURL(assetID: mac.id("P1015.JPG"))
            XCTFail("the download is refused")
        } catch {}
        XCTAssertEqual(try engine.catalog.recoveryItem(assetID: mac.id("P1015.JPG"))?.state, .fill)

        for cloud in old.clouds.all { cloud.refuseDownloads(nil) }
        mac.clock.advance(days: 0.5)
        try await mac.settle()
        status = await engine.recoveryStatus()
        XCTAssertEqual(status, .idle)
        XCTAssertTrue(try engine.catalog.search(SearchQuery()).allSatisfy { $0.localPath != nil })
    }

    /// The grid shows a photo with its edit, also right after the recovery.
    func testThumbnailsHaveTheEdit() async throws {
        let old = try OldLibrary(self)
        try await old.mac.open()
        // A picture with colours, so that the edit can be seen in it.
        try await old.mac.add(TestPictures.files(["COLOUR.JPG"], seed: 208, in: old.clouds.root.appendingPathComponent("drop")))
        var exposure = EditRecipe()
        exposure.light.exposure = 1
        try await old.mac.engine?.saveEdit(assetID: old.mac.id("COLOUR.JPG"), recipe: exposure)
        try await old.mac.copyCatalog()
        await old.mac.quit()
        let mac = try old.newMac(self)
        let engine = try await mac.open()
        try await mac.recover(old.passphrase)
        try await mac.settle()
        let asset = try mac.asset("COLOUR.JPG")
        let recipe = try XCTUnwrap(try engine.catalog.edit(assetID: XCTUnwrap(asset.id)))
        let original = URL(fileURLWithPath: try XCTUnwrap(asset.localPath))
        let edited = try await Thumbnailer.thumbnails(for: original, kind: .photo, tiers: [.medium], recipe: recipe)
        let plain = try await Thumbnailer.thumbnails(for: original, kind: .photo, tiers: [.medium])
        let file = ImportPipeline.thumbnailURL(root: mac.config.thumbsURL, contentHash: asset.contentHash, tier: .medium)
        let shown = try brightness(Data(contentsOf: file))
        XCTAssertEqual(shown, try brightness(XCTUnwrap(edited[.medium])), accuracy: 0.01)
        let unedited = try brightness(XCTUnwrap(plain[.medium]))
        XCTAssertGreaterThan(shown, unedited + 0.03)
        XCTAssertEqual(try engine.catalog.staleThumbnailAssetIDs(), [])
    }

    private func brightness(_ data: Data) throws -> Double {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 64))
        let bytes = try XCTUnwrap(context.data).bindMemory(to: UInt8.self, capacity: 64 * 256)
        let sum = (0..<64 * 256).reduce(0) { $1 % 4 == 3 ? $0 : $0 + Int(bytes[$1]) }
        return Double(sum) / Double(64 * 64 * 3 * 255)
    }
}

extension Engine {
    var spaceClaims: SpaceClaims { recovery.space }
    var fillLanesInUse: Int { recovery.filling.count }
}
