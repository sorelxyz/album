import Foundation
import RollCore
@testable import RollEngine
import RollShare
import RollSync
import Synchronization
import XCTest

/// The runner alone, with a catalog and a storage in memory: "Stop sharing", a deleted photo and the end of the engine win
/// over an upload in every case, also in the moment before it starts and in the middle of a large file.
final class ShareRunnerTests: XCTestCase {
    private var catalog = try! Catalog.inMemory()
    private let store = MemoryShareStore()
    private let conditions = Conditions()
    private var hooks = ShareTestHooks()
    private var folder: URL!
    private var runner: ShareRunner!
    /// The links come in the order in which they were made, also within one millisecond.
    private var links = 0

    /// What the runner asks before and during an upload.
    private final class Conditions: Sendable {
        let pause = Mutex<PauseReason?>(nil)
        /// The look at the backup takes until this opens.
        let look = Mutex<Gate?>(nil)
        let changes = Mutex(0)
        /// This Mac is not hot, no import runs, and so on.
        let mayEncode = Mutex(true)
        /// Runs when the runner opens the storage of a link.
        let opens = Mutex<(@Sendable (ShareRecord) throws -> Void)?>(nil)
    }

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("ShareRunnerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        hooks.idle = .milliseconds(20)
        hooks.settle = .milliseconds(5)
        hooks.watch = .milliseconds(10)
        hooks.patience = .milliseconds(60)
        hooks.retryDelay = { _ in .milliseconds(400) }
        hooks.makeVideo = { try FileManager.default.copyItem(at: $0, to: $1) }
        hooks.read = { _ in throw URLError(.timedOut) }
        addTeardownBlock { [folder] in try? FileManager.default.removeItem(at: folder!) }
    }

    override func tearDown() async throws { await runner?.stop() }

    private var clearCopies: URL { folder.appendingPathComponent("shares", isDirectory: true) }

    private func start() async {
        let catalog = catalog, store = store, conditions = conditions
        runner = ShareRunner(ShareRunner.Context(
            catalog: catalog, folder: clearCopies, hooks: hooks, clock: Date.init, mayChange: { true },
            pause: { conditions.pause.withLock { $0 } },
            backupWaits: {
                try? await conditions.look.withLock { $0 }?.wait()
                return false
            },
            mayEncode: { conditions.mayEncode.withLock { $0 } },
            store: { share in
                try conditions.opens.withLock { $0 }?(share)
                return store
            },
            withOriginal: { id, work in try await work(URL(fileURLWithPath: XCTUnwrap(catalog.asset(id: id)?.localPath))) },
            onFirstList: {},
            onChange: { conditions.changes.withLock { $0 += 1 } }))
        await runner.start()
    }

    // MARK: The library

    @discardableResult
    private func add(_ name: String, _ data: Data, kind: MediaKind = .photo, to album: String) throws -> Int64 {
        let url = folder.appendingPathComponent("\(UUID().uuidString)-\(name)")
        try data.write(to: url)
        return try XCTUnwrap(catalog.insertAsset(
            Asset(
                contentHash: sha256Hex(data), originalName: name, kind: kind, captureDate: Date(timeIntervalSince1970: 1_790_000_000),
                timeZoneOffsetSeconds: 0, byteSize: Int64(data.count), pixelWidth: 300, pixelHeight: 200,
                durationSeconds: kind == .video ? 1 : nil, remoteID: UUID().uuidString.lowercased(), localPath: url.path),
            subjects: [], collections: [album]).id)
    }

    private func addPhotos(_ count: Int, to album: String = "Rome") throws -> [Int64] {
        try (0..<count).map {
            try add("\(album)\($0).jpg", ShareHarness.jpeg(shade: Double($0 + album.count) / 20), to: album)
        }
    }

    private func share(_ album: String = "Rome", address: String = "https://shares.s3.example.test") throws -> String {
        let found = try XCTUnwrap(catalog.albumForSharing(name: album)), id = ShareLink.newShareID()
        let secret = try ShareSecret.make(password: nil)
        links += 1
        XCTAssertTrue(try catalog.insertShare(
            ShareRecord(
                id: id, collectionID: found.id, title: album,
                createdAt: Date(timeIntervalSince1970: 1_790_000_000 + Double(links)), allowsRAW: true, hasPassword: false,
                linkKey: secret.linkKey, salt: secret.salt, shareKey: secret.shareKey.withUnsafeBytes { Data($0) },
                endpoint: "https://s3.example.test", region: "r", bucket: "shares", publicAddress: address),
            items: found.items.enumerated().map { position, item in
                ShareItemRecord(shareID: id, assetID: item.asset.id!, position: position, source: ShareContent.source(item))
            }))
        return id
    }

    /// "Update link" with the photos that are in the album now.
    private func update(_ id: String, _ album: String = "Rome") throws {
        let items = try XCTUnwrap(catalog.albumForSharing(name: album)).items.enumerated().map {
            ShareItemRecord(shareID: id, assetID: $1.asset.id!, position: $0, source: ShareContent.source($1))
        }
        XCTAssertTrue(try catalog.requestShareUpdate(id: id, title: album, items: items, now: Date()))
    }

    /// This catalog is a copy from before the end of the upload, and it came to another Mac.
    private func hold(_ id: String) throws {
        try catalog.database.write { db in
            try db.execute(sql: "UPDATE shareFile SET isStored = 0 WHERE shareID = ?", arguments: [id])
            try db.execute(
                sql: "UPDATE share SET state = 'held', published = NULL, listMark = 'maybe', problem = ? WHERE id = ?",
                arguments: [ShareWords.unfinished, id])
        }
    }

    private func delete(_ asset: Int64) throws {
        try catalog.database.write { try $0.execute(sql: "UPDATE asset SET deletedAt = ? WHERE id = ?", arguments: [Date(), asset]) }
    }

    private func wait(_ what: String, timeout: TimeInterval = 10, _ condition: () throws -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if try condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("timed out waiting for \(what)")
    }

    private func isReady(_ id: String) throws -> Bool { try catalog.share(id: id)?.state == .ready }

    // MARK: - Before an upload starts

    /// "Stop sharing" while the runner looks whether a backup waits: not one file goes up after it.
    func testAStopInTheMomentBeforeAnUploadStartsNothing() async throws {
        _ = try addPhotos(5)
        let gate = Gate(), id = try share()
        conditions.look.withLock { $0 = gate }
        await start()
        try await wait("the look at the backup") { gate.reached > 0 }
        try catalog.requestShareStop(id: id)
        await runner.interrupt()
        gate.open()
        try await wait("the end of the link") { try catalog.share(id: id) == nil }
        XCTAssertEqual(store.puts, [])
    }

    func testTheEndOfTheEngineInTheMomentBeforeAnUploadStartsNothing() async throws {
        _ = try addPhotos(5)
        let gate = Gate(), id = try share()
        conditions.look.withLock { $0 = gate }
        await start()
        try await wait("the look at the backup") { gate.reached > 0 }
        let end = Task { [runner = runner!] in await runner.stop() }
        try await Task.sleep(for: .milliseconds(50))
        gate.open()
        await end.value
        XCTAssertEqual(store.puts, [])
        XCTAssertEqual(try catalog.share(id: id)?.state, .working)
    }

    /// The word of the user is in the catalog a moment before the runner hears of it.
    func testAStopWinsBetweenTwoPhotos() async throws {
        _ = try addPhotos(5)
        let id = try share(), catalog = catalog, store = store
        store.beforePut { _ in if store.puts.count == 1 { try catalog.requestShareStop(id: id) } }
        await start()
        try await wait("the end of the link") { try catalog.share(id: id) == nil }
        XCTAssertLessThanOrEqual(store.puts.count, 2, "the next photo went up after the stop")
        XCTAssertEqual(store.keys, [])
    }

    // MARK: - During an upload

    /// The first try of the stop failed. Its next one does not wait for a large upload of another link.
    func testAStopThatFailedOnceDoesNotWaitForAnotherUpload() async throws {
        _ = try addPhotos(1)
        let rome = try share()
        await start()
        try await wait("the first link") { try isReady(rome) }
        store.fail(DestinationError.unreachable("offline"))
        try catalog.requestShareStop(id: rome)
        await runner.interrupt()
        try await wait("the failure") { try catalog.share(id: rome)?.problem != nil }
        let gate = try await startUploadThatHangs(isolation: rome)
        try await wait("the end of the first link") { try catalog.share(id: rome) == nil }
        XCTAssertTrue(store.keys.allSatisfy { !$0.hasPrefix("s/\(rome)/") })
        gate.open()
        try await wait("the second link") { try catalog.shares().allSatisfy { $0.state == .ready } }
    }

    func testADeletedPhotoThatFailedOnceDoesNotWaitForAnotherUpload() async throws {
        let photos = try addPhotos(2)
        let rome = try share()
        await start()
        try await wait("the first link") { try isReady(rome) }
        store.fail(DestinationError.unreachable("offline"))
        try delete(photos[0])
        await runner.interrupt()
        try await wait("the failure") { try catalog.share(id: rome)?.problem != nil }
        let gate = try await startUploadThatHangs(isolation: rome)
        try await wait("the photo to leave") { try catalog.deletedAssetsInShares().isEmpty }
        XCTAssertEqual(store.keys.count { $0.hasPrefix("s/\(rome)/files/") }, 2)
        gate.open()
        try await wait("the second link") { try catalog.shares().allSatisfy { $0.state == .ready } }
    }

    /// The photo is back in the album, and the link gets it again, before its old files are gone.
    func testAPhotoThatComesBackDuringItsRemovalIsInTheLink() async throws {
        let photos = try addPhotos(2)
        let id = try share(), gate = Gate()
        defer { gate.open() }
        await start()
        try await wait("the link") { try isReady(id) }
        store.beforePut { key in if key.hasSuffix("/list") { await gate.waitInAnyCase() } }
        try catalog.removeAssets([photos[0]], fromCollection: "Rome", deletingIfEmpty: false)
        try update(id)
        await runner.interrupt()
        try await wait("the list without it") { gate.reached > 0 }
        try catalog.addAssets([photos[0]], toCollection: "Rome")
        try update(id)
        await runner.interrupt()
        gate.open()
        try await wait("the link") { try isReady(id) }
        XCTAssertEqual(try catalog.shareItems(shareID: id).map(\.assetID).sorted(), photos)
        XCTAssertEqual(Set(try catalog.shareFiles(shareID: id).filter(\.isStored).map(\.assetID)), Set(photos))
    }

    /// "Stop sharing" for a link that came back with "Use this Mac again", before Album looked whether it still exists. The storage
    /// refuses the deletes and answers lists. That look is over, and a deleted photo leaves another link.
    func testAStopThatIsRefusedDoesNotKeepADeletedPhotoInAnotherLink() async throws {
        hooks.retryDelay = { _ in .seconds(600) }
        _ = try addPhotos(1)
        let photos = try addPhotos(2, to: "Lisbon"), rome = try share(), lisbon = try share("Lisbon")
        await start()
        try await wait("the links") { try isReady(rome) && isReady(lisbon) }
        store.failDeletes(DestinationError.accessDenied)
        try await catalog.database.write {
            try $0.execute(
                sql: "UPDATE share SET state = 'stopping', published = NULL, listMark = 'kept' WHERE id = ?", arguments: [rome])
        }
        await runner.interrupt()
        try await wait("the refusal") { try catalog.share(id: rome)?.problem != nil }
        store.forgetCalls()
        try delete(photos[0])
        await runner.interrupt()
        try await wait("the list without the photo") { store.puts.contains("s/\(lisbon)/list") }
        let list = try JSONDecoder().decode(PublishedShare.self, from: XCTUnwrap(catalog.share(id: lisbon)?.published))
        XCTAssertEqual(list.assetIDs, [photos[1]])
        try await wait("the second refusal") { try catalog.share(id: lisbon)?.problem != nil }
        let calls = store.calls.count
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(store.calls.count, calls, "the runner asks the storage without end")
        XCTAssertEqual(try catalog.share(id: rome)?.state, .stopping)
    }

    /// A second link whose first file never arrives, and the first link still waits for its next try.
    private func startUploadThatHangs(isolation first: String) async throws -> Gate {
        let gate = Gate()
        store.beforePut { key in if !key.contains(first), key.contains("/files/") { try await gate.wait() } }
        _ = try addPhotos(2, to: "Lisbon")
        _ = try share("Lisbon")
        store.fail(nil)
        await runner.wake()
        try await wait("the upload") { gate.reached > 0 }
        XCTAssertNotNil(try catalog.share(id: first)?.problem, "it was tried again too early for this test")
        return gate
    }

    /// The same rule as for the backup: an upload that runs does not go on over an expensive network or a low battery.
    func testAnUploadEndsWhenTheNetworkBecomesExpensiveOrTheBatteryLow() async throws {
        for reason in [PauseReason.expensiveNetwork, .noNetwork, .lowBattery] {
            conditions.pause.withLock { $0 = nil }
            let album = "\(reason)"
            _ = try addPhotos(1, to: album)
            let gate = Gate(), ended = Mutex(false)
            store.beforePut { key in
                guard key.contains("/files/") else { return }
                do { try await gate.wait() } catch {
                    ended.withLock { $0 = true }
                    throw error
                }
            }
            let id = try share(album)
            if runner == nil { await start() } else { await runner.wake() }
            try await wait("the upload") { gate.reached > 0 }
            conditions.pause.withLock { $0 = reason }
            try await wait("the end of the upload", timeout: 3) { ended.withLock { $0 } }
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(gate.reached, 1, "it began again during \(reason)")
            XCTAssertNil(try catalog.share(id: id)?.problem, "a pause is no failure")
            gate.open()
            conditions.pause.withLock { $0 = nil }
            try await wait("the link") { try isReady(id) }
        }
    }

    func testANetworkThatIsAwayForAMomentEndsNoUpload() async throws {
        hooks.patience = .seconds(30)
        _ = try addPhotos(1)
        let gate = Gate()
        store.beforePut { key in if key.contains("/files/") { try await gate.wait() } }
        let id = try share()
        await start()
        try await wait("the upload") { gate.reached > 0 }
        conditions.pause.withLock { $0 = .noNetwork }
        try await Task.sleep(for: .milliseconds(100))
        conditions.pause.withLock { $0 = nil }
        gate.open()
        try await wait("the link") { try isReady(id) }
        XCTAssertEqual(store.puts.count { $0.contains("/files/") }, 2, "a file was sent twice")
    }

    /// Networks change often, and each end of an encode would begin the whole video again.
    func testAPauseEndsNoEncodeAndHoldsItsUpload() async throws {
        let clip = try Data(contentsOf: Fixtures.require(Fixtures.directory.appendingPathComponent("clip_h264.mp4")))
        let gate = Gate(), encodes = Mutex(0)
        hooks.makeVideo = { original, copy in
            encodes.withLock { $0 += 1 }
            try await gate.wait()
            try FileManager.default.copyItem(at: original, to: copy)
        }
        try add("Clip.mp4", clip, kind: .video, to: "Rome")
        let id = try share()
        await start()
        try await wait("the encode") { gate.reached > 0 }
        conditions.pause.withLock { $0 = .expensiveNetwork }
        try await Task.sleep(for: .milliseconds(250))
        gate.open()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(encodes.withLock { $0 }, 1)
        XCTAssertEqual(store.puts, [], "the video went up over an expensive network")
        conditions.pause.withLock { $0 = nil }
        try await wait("the link") { try isReady(id) }
        XCTAssertEqual(encodes.withLock { $0 }, 1)
    }

    /// The app says why nothing goes up, and hears when that changes.
    func testTheRunnerSaysWhyItWaits() async throws {
        _ = try addPhotos(1)
        let id = try share()
        conditions.pause.withLock { $0 = .noNetwork }
        await start()
        try await Task.sleep(for: .milliseconds(150))
        var waits = await runner.waiting
        XCTAssertEqual(waits, .paused(.noNetwork))
        XCTAssertEqual(conditions.changes.withLock { $0 }, 1, "the app hears of it once, not with every look")
        conditions.pause.withLock { $0 = .lowBattery }
        try await Task.sleep(for: .milliseconds(150))
        waits = await runner.waiting
        XCTAssertEqual(waits, .paused(.lowBattery))
        conditions.pause.withLock { $0 = nil }
        try await wait("the link") { try isReady(id) }
        waits = await runner.waiting
        XCTAssertNil(waits)
    }

    // MARK: - A video that stops this Mac

    /// Stands in for the encoder, which hangs until its task is cancelled.
    private final class Encoder: Sendable {
        let work = Mutex<@Sendable (URL, URL) throws -> Void>({ _, _ in })
        let hangs = Mutex(true)
        /// What happened, in its order: "encode", and the album of each file that went up.
        let events = LockedList<String>()
        var encodes: Int { events.values.count { $0 == "encode" } }
    }

    /// A link whose first item is a video, and a link with one photo.
    private func linksWithAVideo() throws -> (encoder: Encoder, video: Int64, rome: String, lisbon: String) {
        let encoder = Encoder(), clip = try Fixtures.require(Fixtures.directory.appendingPathComponent("clip_h264.mp4"))
        encoder.work.withLock { $0 = { try FileManager.default.copyItem(at: $0, to: $1) } }
        hooks.makeVideo = { original, copy in
            encoder.events.append("encode")
            if encoder.hangs.withLock({ $0 }) { try await Gate().wait() }
            try encoder.work.withLock { $0 }(original, copy)
        }
        let video = try add("Clip.mp4", Data(contentsOf: clip), kind: .video, to: "Rome")
        _ = try addPhotos(1)
        _ = try addPhotos(1, to: "Lisbon")
        let rome = try share(), lisbon = try share("Lisbon")
        store.beforePut { if $0.contains("/files/") { encoder.events.append($0.contains(rome) ? "Rome" : "Lisbon") } }
        return (encoder, video, rome, lisbon)
    }

    /// The Mac stops now: only what is on its disk at this moment is there for the next start.
    private func crash() async throws {
        let disk = try Catalog.inMemory()
        try catalog.database.backup(to: disk.database)
        await runner.stop()
        catalog = disk
    }

    private func leftOut(_ id: String) throws -> [ShareItemRecord.LeftOut] { try catalog.shareItems(shareID: id).compactMap(\.leftOut) }

    /// A fault in the driver of the encoder takes the whole Mac down, and the same video can do that at every start.
    func testAVideoThatStoppedTheMacHasOneMoreTryAfterAllOtherWork() async throws {
        let (encoder, video, rome, lisbon) = try linksWithAVideo()
        await start()
        try await wait("the encode") { encoder.encodes == 1 }
        XCTAssertEqual(try catalog.shareEncodeInterruptions(assetID: video), 1, "it is saved before the encoder starts")
        try await crash()

        await start()
        try await wait("the second encode") { encoder.encodes == 2 }
        XCTAssertEqual(encoder.events.values, ["encode", "Rome", "Rome", "Lisbon", "Lisbon", "encode"])
        XCTAssertTrue(try isReady(lisbon))
        XCTAssertEqual(try catalog.shareEncodeInterruptions(assetID: video), 2)
        try await crash()

        // Not a third time: not by itself, not with "Update link", and not for another link.
        await start()
        try await wait("the link without its video") { try isReady(rome) }
        XCTAssertEqual(try leftOut(rome), [.interrupted])
        try update(rome)
        await runner.interrupt(rome)
        try await wait("the update") { try isReady(rome) }
        XCTAssertEqual(try leftOut(rome), [.interrupted])
        _ = try addPhotos(1, to: "Paris")
        try catalog.addAssets([video], toCollection: "Paris")
        let paris = try share("Paris")
        await runner.wake()
        try await wait("the other link") { try isReady(paris) }
        XCTAssertEqual(try leftOut(paris), [.interrupted])
        XCTAssertEqual(encoder.encodes, 2)

        // Only the user tries it again: once.
        XCTAssertTrue(try catalog.retryInterruptedShareVideos(id: rome))
        await runner.interrupt(rome)
        try await wait("the third encode") { encoder.encodes == 3 }
        try await crash()
        encoder.hangs.withLock { $0 = false }
        await start()
        try await wait("the link without its video") { try isReady(rome) }
        XCTAssertEqual(try leftOut(rome), [.interrupted])
        XCTAssertEqual(encoder.encodes, 3)

        XCTAssertTrue(try catalog.retryInterruptedShareVideos(id: rome))
        await runner.interrupt(rome)
        try await wait("the link with its video") { try isReady(rome) }
        XCTAssertEqual(try leftOut(rome), [])
        XCTAssertEqual(encoder.encodes, 4)
        XCTAssertEqual(try catalog.shareEncodeInterruptions(assetID: video), 0)
    }

    /// An import, heat or Low Power Mode ends the encode in order. The photos do not wait for that, here and in other links.
    func testAnEncodeStopsForThisMacAndOnlyItsVideoWaits() async throws {
        let (encoder, video, rome, lisbon) = try linksWithAVideo()
        await start()
        try await wait("the encode") { encoder.encodes == 1 }
        conditions.mayEncode.withLock { $0 = false }
        try await wait("the photos") { try isReady(lisbon) && encoder.events.values.count == 5 }
        XCTAssertEqual(encoder.events.values, ["encode", "Rome", "Rome", "Lisbon", "Lisbon"])
        XCTAssertEqual(try catalog.shareEncodeInterruptions(assetID: video), 0, "an end in order counts as a crash")
        try await Task.sleep(for: .milliseconds(100))
        let calls = store.calls.count, changes = conditions.changes.withLock { $0 }
        try await Task.sleep(for: .milliseconds(150))
        let waits = await runner.waiting
        XCTAssertEqual(waits, .videos)
        XCTAssertEqual(store.calls.count, calls, "the storage is asked again and again")
        XCTAssertEqual(conditions.changes.withLock { $0 }, changes)
        XCTAssertEqual(try catalog.share(id: rome)?.state, .working)
        XCTAssertNil(try catalog.share(id: rome)?.problem)

        encoder.hangs.withLock { $0 = false }
        conditions.mayEncode.withLock { $0 = true }
        try await wait("the link") { try isReady(rome) }
        XCTAssertEqual(encoder.encodes, 2)
        XCTAssertEqual(try leftOut(rome), [])
        let after = await runner.waiting
        XCTAssertNil(after)
    }

    /// After the heat, a video that stopped nothing comes before the one that did, also when its link is newer.
    func testTheVideoThatStoppedTheMacIsTheLastOne() async throws {
        let (encoder, video, _, lisbon) = try linksWithAVideo()
        try catalog.setShareEncodeInterruptions(assetID: video, 1)
        let clip = try Fixtures.require(Fixtures.directory.appendingPathComponent("clip_h264.mp4"))
        let other = try add("Other.mp4", Data(contentsOf: clip) + Data([1]), kind: .video, to: "Lisbon")
        try update(lisbon, "Lisbon")
        conditions.mayEncode.withLock { $0 = false }
        await start()
        try await wait("the photos") { encoder.events.values.count == 4 }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(encoder.encodes, 0)
        conditions.mayEncode.withLock { $0 = true }
        try await wait("the encode") { encoder.encodes == 1 }
        XCTAssertEqual(try catalog.shareEncodeInterruptions(assetID: other), 1)
        XCTAssertEqual(try catalog.shareEncodeInterruptions(assetID: video), 1, "it came first")
    }

    /// The end of Album waits for the encoder, and an error comes back from it. Neither is a crash, also not after one.
    func testOnlyACrashCounts() async throws {
        let (encoder, video, rome, _) = try linksWithAVideo()
        try catalog.setShareEncodeInterruptions(assetID: video, 1)
        await start()
        try await wait("the encode") { encoder.encodes == 1 }
        XCTAssertEqual(try catalog.shareEncodeInterruptions(assetID: video), 2)
        await runner.stop()
        XCTAssertEqual(try catalog.shareEncodeInterruptions(assetID: video), 1)

        encoder.hangs.withLock { $0 = false }
        encoder.work.withLock { $0 = { _, _ in throw CocoaError(.fileWriteOutOfSpace) } }
        await start()
        try await wait("the failure") { try catalog.share(id: rome)?.problem == "The disk is full." }
        XCTAssertEqual(try catalog.shareEncodeInterruptions(assetID: video), 1)
    }

    // MARK: - What stays

    /// The video that an interrupted upload left is not encrypted: it does not outlive its link.
    func testTheClearVideoGoesWithItsLinkAndWithItsVideo() async throws {
        let clip = try Data(contentsOf: Fixtures.require(Fixtures.directory.appendingPathComponent("clip_h264.mp4")))
        for deletes in [false, true] {
            let album = deletes ? "Oslo" : "Rome"
            let video = try add("Clip.mp4", clip + Data([deletes ? 1 : 0]), kind: .video, to: album)
            try add("A.jpg", ShareHarness.jpeg(shade: deletes ? 0.7 : 0.2), to: album)
            let gate = Gate()
            store.beforePut { key in if key.contains("/files/") { try await gate.wait() } }
            let id = try share(album)
            if runner == nil { await start() } else { await runner.wake() }
            try await wait("the upload of the video") { gate.reached > 0 && regularFiles(under: clearCopies).contains { $0.hasSuffix(".mp4") } }
            store.beforePut(nil)
            if deletes { try delete(video) } else { try catalog.requestShareStop(id: id) }
            await runner.interrupt()
            try await wait("the end") { deletes ? try isReady(id) : try catalog.share(id: id) == nil }
            XCTAssertEqual(regularFiles(under: clearCopies), [])
        }
    }

    /// "People can open the link" is true only when the storage has the list.
    func testALinkIsOpenOnlyAfterItsListIsStored() async throws {
        let photos = try addPhotos(2)
        let id = try share(), catalog = catalog, store = store
        let early = Mutex(false), lost = Mutex(false)
        store.beforePut { key in
            guard key.hasSuffix("/list"), !lost.withLock({ $0 }) else { return }
            early.withLock { $0 = (try? catalog.share(id: id)?.published) != nil }
            // The storage has it, and its answer gets lost.
            lost.withLock { $0 = true }
            store.add(key)
            throw DestinationError.unreachable("no answer")
        }
        await start()
        try await wait("the failure") { try catalog.share(id: id)?.problem != nil }
        XCTAssertFalse(early.withLock { $0 })
        XCTAssertNil(try catalog.share(id: id)?.published)
        // A photo that is deleted now is in that list: it goes, although nobody knows whether it is there.
        try delete(photos[0])
        await runner.interrupt()
        try await wait("the photo to leave") { try catalog.deletedAssetsInShares().isEmpty }
        XCTAssertTrue(store.calls.contains(.delete("s/\(id)/list")), "the list with the photo stayed")
        try await wait("the link") { try isReady(id) }
        XCTAssertNotNil(try catalog.share(id: id)?.published)
    }

    /// One list of the storage does not show a file. It is sent again, and the old one is still known by its name.
    func testAFileThatOneListDoesNotShowIsNotForgotten() async throws {
        _ = try addPhotos(1)
        let id = try share(), catalog = catalog, store = store
        await start()
        try await wait("the link") { try isReady(id) }
        let first = Set(try catalog.shareFiles(shareID: id).map(\.id))
        store.answerEmptyLists(1)
        let known = Mutex<[Bool]>([])
        store.beforePut { key in
            guard key.contains("/files/") else { return }
            let rows = Set(try catalog.shareFiles(shareID: id).map(\.id))
            known.withLock { $0.append(first.isSubset(of: rows)) }
        }
        try update(id)
        await runner.interrupt()
        try await wait("the update") { try isReady(id) }
        XCTAssertEqual(known.withLock { $0 }, [true, true])
        // Nothing of the first try is left, in the storage and in the catalog.
        XCTAssertTrue(Set(try catalog.shareFiles(shareID: id).map(\.id)).isDisjoint(with: first))
        XCTAssertEqual(store.keys.count { $0.contains("/files/") }, 2)
    }

    // MARK: - A stop that does not work

    /// Its bucket is gone from the settings, for example. A large file of another link needs longer than the pause between
    /// two tries, so it would begin again for ever.
    func testAStopThatAlwaysFailsLetsOtherFilesUp() async throws {
        hooks.retryDelay = { _ in .milliseconds(60) }
        _ = try addPhotos(1)
        _ = try addPhotos(2, to: "Lisbon")
        let rome = try share()
        await start()
        try await wait("the first link") { try isReady(rome) }
        let events = LockedList<String>()
        conditions.opens.withLock {
            $0 = { share in
                guard share.id == rome else { return }
                events.append("try")
                throw ShareWorkError.noStorage
            }
        }
        store.beforePut { key in
            guard key.contains("/files/") else { return }
            try await Task.sleep(for: .milliseconds(300))
            events.append("file")
        }
        try catalog.requestShareStop(id: rome)
        let lisbon = try share("Lisbon")
        await runner.wake()
        try await wait("the other link", timeout: 20) { try isReady(lisbon) }
        // Three tries come at once. From then on one file goes up before the next try, and the stop is not forgotten.
        let order = Array(events.values.drop { $0 == "try" })
        XCTAssertGreaterThanOrEqual(events.values.prefix { $0 == "try" }.count, 3)
        XCTAssertGreaterThanOrEqual(order.count { $0 == "try" }, 2, "\(events.values)")
        let last = try XCTUnwrap(order.lastIndex(of: "file"))
        XCTAssertFalse(zip(order[..<last], order[..<last].dropFirst()).contains { $0 == "try" && $1 == "try" }, "\(events.values)")
        conditions.opens.withLock { $0 = nil }
        try await wait("the end of the first link") { try catalog.share(id: rome) == nil }
    }

    /// Without a network nobody asked the storage. However often that was tried, the stop still ends a large upload.
    func testTriesWithoutANetworkDoNotCount() async throws {
        hooks.retryDelay = { .milliseconds($0 < 5 ? 10 : 400) }
        _ = try addPhotos(1)
        let rome = try share(), tries = Mutex(0)
        await start()
        try await wait("the first link") { try isReady(rome) }
        store.fail(DestinationError.unreachable("offline"))
        conditions.opens.withLock { $0 = { share in if share.id == rome { tries.withLock { $0 += 1 } } } }
        try catalog.requestShareStop(id: rome)
        await runner.interrupt()
        try await wait("the tries") { tries.withLock { $0 } == 6 }
        let gate = try await startUploadThatHangs(isolation: rome)
        try await wait("the end of the first link", timeout: 3) { try catalog.share(id: rome) == nil }
        gate.open()
        try await wait("the second link") { try catalog.shares().allSatisfy { $0.state == .ready } }
    }

    /// "Stop sharing" while a deleted photo leaves the link: a new list would only keep the link open for longer.
    func testAStopDuringARemovalSendsNoList() async throws {
        let photos = try addPhotos(2), id = try share(), catalog = catalog
        await start()
        try await wait("the link") { try isReady(id) }
        store.forgetCalls()
        conditions.opens.withLock { $0 = { _ in try catalog.requestShareStop(id: id) } }
        try delete(photos[0])
        await runner.interrupt()
        try await wait("the end of the link") { try catalog.share(id: id) == nil }
        XCTAssertEqual(store.puts, [])
        XCTAssertEqual(store.keys, [])
    }

    // MARK: - A link that another Mac left

    /// Visitors use the user's own address, and the bucket behind it is closed. Only a clear "not found" at that address
    /// means that nobody can open the link.
    func testALinkIsLookedForAtTheAddressOfItsVisitors() async throws {
        let address = "https://photos.example.test", asked = LockedList<String>()
        let visitor = Mutex(ShareVisitor(store: store, address: address, isPublic: false))
        hooks.retryDelay = { _ in .milliseconds(30) }
        hooks.read = { url in
            asked.append(url.absoluteString)
            return try visitor.withLock { $0 }.read(url)
        }
        _ = try addPhotos(1)
        let id = try share(address: address)
        await start()
        try await wait("the link") { try isReady(id) }
        func state() throws -> [Bool] { try XCTUnwrap(catalog.share(id: id).map { [$0.isOpen, $0.mayBeOpen] }) }
        /// Nobody knows, so it asks again.
        func staysUnknown(_ what: String) async throws {
            let before = asked.values.count
            await runner.wake(id)
            try await wait("two more looks: \(what)") { asked.values.count >= before + 3 }
            XCTAssertEqual(try state(), [false, true], what)
        }

        visitor.withLock { $0.error = URLError(.timedOut) }
        try hold(id)
        try await staysUnknown("no answer")
        visitor.withLock { $0.error = nil }
        for status in [403, 503] {
            visitor.withLock { $0.status = status }
            try await staysUnknown("\(status)")
        }
        visitor.withLock { $0.status = 200 }
        try await wait("the answer") { try state() == [true, false] }

        // The list is not there, and many storages say "forbidden" for that.
        store.lose("s/\(id)/list")
        try hold(id)
        try await staysUnknown("403 for a missing file")
        visitor.withLock { $0.missing = 404 }
        try await wait("the answer") { try state() == [false, false] }
        XCTAssertEqual(Set(asked.values), ["\(address)/s/\(id)/list"])
        XCTAssertEqual(try catalog.share(id: id)?.problem, ShareWords.unfinished, "a look is no failure of the link")
    }

    /// The question can take half a minute.
    func testAStopEndsTheLookForALink() async throws {
        let gate = Gate()
        hooks.read = { _ in
            try await gate.wait()
            throw URLError(.timedOut)
        }
        _ = try addPhotos(1)
        _ = try addPhotos(1, to: "Lisbon")
        let rome = try share(), lisbon = try share("Lisbon")
        await start()
        try await wait("the links") { try isReady(rome) && isReady(lisbon) }
        try hold(rome)
        await runner.wake()
        try await wait("the question") { gate.reached > 0 }
        try catalog.requestShareStop(id: lisbon)
        await runner.interrupt()
        try await wait("the end of the other link", timeout: 3) { try catalog.share(id: lisbon) == nil }
        XCTAssertEqual(try catalog.share(id: rome)?.mayBeOpen, true)
        try await wait("the next question") { gate.reached > 1 }
        gate.open()
    }

    /// People can have a list whose files were not complete in the copy of the catalog. They keep them until the new list.
    func testAnUpdateDeletesNoFileThatTheOldListNames() async throws {
        _ = try addPhotos(1)
        let id = try share(), store = store, seen = LockedList<Bool>()
        await start()
        try await wait("the link") { try isReady(id) }
        let old = store.keys.filter { $0.contains("/files/") }
        XCTAssertEqual(old.count, 2)
        store.beforePut { key in
            if key.contains("/files/") || key.hasSuffix("/list") { seen.append(old.isSubset(of: store.keys)) }
        }
        try hold(id)
        try update(id)
        await runner.interrupt()
        try await wait("the update") { try isReady(id) }
        XCTAssertEqual(seen.values, [true, true, true], "a file was gone before the new list was there")
        XCTAssertTrue(store.keys.isDisjoint(with: old))
        XCTAssertEqual(try catalog.shareFiles(shareID: id).count, 2)
    }
}
