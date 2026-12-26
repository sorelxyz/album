import CoreGraphics
import Foundation
import GRDB
import ImageIO
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import UniformTypeIdentifiers
import XCTest

/// AI edits in the library: the file and its row, the hold, the backup after it, delete, restore and purge.
final class AIEditsEngineTests: XCTestCase {
    private let both = ["hot", "cold"]

    /// A picture whose bytes depend on `shade`.
    static func picture(at url: URL, shade: CGFloat, type: UTType = .jpeg, width: Int = 480, height: Int = 320) throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: shade, green: 0.4, blue: 1 - shade, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let file = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(file, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(file))
    }

    private func picture(_ h: EngineHarness, _ name: String, shade: CGFloat, type: UTType = .jpeg) throws -> URL {
        let url = h.root.appendingPathComponent(name)
        try Self.picture(at: url, shade: shade, type: type)
        return url
    }

    private func makeEngine(
        _ h: EngineHarness, clock: @escaping @Sendable () -> Date = Date.init, trash: TrashRecorder? = nil
    ) async throws -> Engine {
        var hooks = EngineTestHooks(policyFactory: neverPause, idlePoll: .milliseconds(100))
        if let trash { hooks.trashItem = { try trash.trash($0) } }
        let engine = try Engine(
            config: h.config, keyVault: KeyVault(service: "app.roll.keys.enginetests", useDataProtectionKeychain: false),
            destinationFactory: { settings, _ in
                LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!))
            },
            clock: clock, watchCards: false, testHooks: hooks)
        addTeardownBlock { await engine.stop() }
        await engine.start()
        return engine
    }

    /// Drops one photo on the app and waits until it is in both clouds.
    private func importPhoto(_ h: EngineHarness, _ engine: Engine) async throws -> Asset {
        _ = try await engine.startFileImport(urls: [try picture(h, "P1000001.jpg", shade: 0.1)])
        await engine.waitForImport()
        try await h.drain(engine)
        return try XCTUnwrap(try engine.catalog.search(SearchQuery()).first)
    }

    private func waitForBackup(_ h: EngineHarness, _ engine: Engine, _ id: Int64) async throws {
        try await h.wait("the AI edit in both clouds") {
            try engine.catalog.isFullyBackedUp(assetID: id, destinationIDs: self.both)
        }
    }

    // MARK: The new photo

    func testAnAIEditIsAPhotoNextToItsOriginalAndWaitsForItsRelease() async throws {
        let h = try EngineHarness(self)
        let engine = try await makeEngine(h)
        let catalog = engine.catalog
        let original = try await importPhoto(h, engine)
        let person = try catalog.insertPerson(name: "Nora", assetIDs: [original.id!])
        let source = try picture(h, "answer.jpg", shade: 0.5)

        let id = try await engine.addAIEdit(sourceID: original.id!, imageFile: source, prompt: "Remove the car")
        let edit = try XCTUnwrap(try catalog.asset(id: id))
        XCTAssertEqual(edit.originalName, "P1000001 AI 1.jpg")
        let file = URL(fileURLWithPath: try XCTUnwrap(edit.localPath))
        XCTAssertEqual(file.lastPathComponent, "P1000001 AI 1.jpg")
        XCTAssertEqual(
            file.deletingLastPathComponent().path, URL(fileURLWithPath: original.localPath!).deletingLastPathComponent().path)
        XCTAssertEqual(try Data(contentsOf: file), try Data(contentsOf: source))
        XCTAssertEqual(edit.contentHash, try sha256Hex(of: source))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "the caller removes its own file")
        XCTAssertEqual(edit.captureDate, original.captureDate)
        XCTAssertEqual(edit.pixelWidth, 480)
        XCTAssertEqual(edit.pixelHeight, 320)
        XCTAssertEqual(edit.aiSourceID, original.id)
        XCTAssertEqual(edit.aiPrompt, "Remove the car")
        XCTAssertEqual(try catalog.search(SearchQuery(tokens: [.person(person)])).map(\.id), [original.id, id])
        for tier in ThumbTier.allCases {
            let thumb = ImportPipeline.thumbnailURL(root: h.config.thumbsURL, contentHash: edit.contentHash, tier: tier)
            XCTAssertTrue(FileManager.default.fileExists(atPath: thumb.path), "\(tier)")
        }
        XCTAssertEqual(try catalog.family(of: id).map(\.id), [original.id, id])
        // The Finder folder has the file.
        let month = RemoteLayout.folder(captureDate: edit.captureDate, timeZoneOffsetSeconds: edit.timeZoneOffsetSeconds)
        XCTAssertEqual(engine.finderChildren(path: month).map(\.name), ["P1000001.jpg", "P1000001 AI 1.jpg"])

        // Held: no reconcile gives it jobs, nothing waits, and it does not count as backed up.
        await engine.reconcile()
        try await h.drain(engine)
        XCTAssertTrue(try catalog.jobs(assetID: id).isEmpty)
        XCTAssertFalse(try catalog.isFullyBackedUp(assetID: id, destinationIDs: both))
        XCTAssertEqual(try catalog.backupOverview(destinationIDs: both).photos.map(\.state), [.onlyOnThisMac, .inBothClouds])

        try await engine.releaseAIEdits(ids: [id])
        try await waitForBackup(h, engine, id)
        XCTAssertEqual(try catalog.asset(id: id)?.aiHeld, false)
        XCTAssertEqual(try catalog.backupOverview(destinationIDs: both).inBothClouds, 2)
        // A second release changes nothing.
        try await engine.releaseAIEdits(ids: [id])
        XCTAssertEqual(try catalog.jobs(assetID: id).count, 4)

        // The sidecar in the cloud says what it is.
        let sidecar = try readSidecar(h, id: edit.remoteID)
        XCTAssertEqual(sidecar.aiSource, original.remoteID)
        XCTAssertEqual(sidecar.aiPrompt, "Remove the car")
        XCTAssertEqual(sidecar.originalName, "P1000001 AI 1.jpg")
        XCTAssertNil(try readSidecar(h, id: original.remoteID).aiSource)
    }

    private func readSidecar(_ h: EngineHarness, id: String) throws -> Sidecar {
        let name = try XCTUnwrap(regularFiles(under: h.cold).first { $0.hasSuffix("\(id).json.age") })
        let json = try Age.decrypt(Data(contentsOf: h.cold.appendingPathComponent(name)), identities: [h.daily])
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Sidecar.self, from: json)
    }

    func testNamesCountUpAndTheSamePictureIsOneEdit() async throws {
        let h = try EngineHarness(self)
        let engine = try await makeEngine(h)
        let catalog = engine.catalog
        let original = try await importPhoto(h, engine)
        let first = try await engine.addAIEdit(sourceID: original.id!, imageFile: try picture(h, "1.jpg", shade: 0.3), prompt: "a")
        // The next one starts from the first edit, and belongs to the same original.
        let second = try await engine.addAIEdit(sourceID: first, imageFile: try picture(h, "2.jpg", shade: 0.4), prompt: "b")
        XCTAssertEqual(try catalog.asset(id: second)?.aiSourceID, original.id)
        XCTAssertEqual(try catalog.asset(id: second)?.originalName, "P1000001 AI 2.jpg")

        // The same call again (its answer got lost): the same photo.
        let again = try await engine.addAIEdit(sourceID: first, imageFile: h.root.appendingPathComponent("2.jpg"), prompt: "b")
        XCTAssertEqual(again, second)
        XCTAssertEqual(try catalog.family(of: first).count, 3)

        // A deleted one keeps its name for itself.
        try await engine.deleteAssets(ids: [second])
        let third = try await engine.addAIEdit(sourceID: original.id!, imageFile: try picture(h, "3.jpg", shade: 0.6), prompt: "c")
        XCTAssertEqual(try catalog.asset(id: third)?.originalName, "P1000001 AI 3.jpg")

        // Two at once get two names.
        let files = try [picture(h, "4.jpg", shade: 0.7), picture(h, "5.jpg", shade: 0.8)]
        async let a = engine.addAIEdit(sourceID: original.id!, imageFile: files[0], prompt: "d")
        async let b = engine.addAIEdit(sourceID: original.id!, imageFile: files[1], prompt: "e")
        let ids = try await [a, b]
        XCTAssertEqual(Set(try ids.map { try catalog.asset(id: $0)?.originalName }), ["P1000001 AI 4.jpg", "P1000001 AI 5.jpg"])
    }

    func testWhatIsNoAIEditIsRefusedAndLeavesNothing() async throws {
        let h = try EngineHarness(self)
        let engine = try await makeEngine(h)
        let catalog = engine.catalog
        let original = try await importPhoto(h, engine)
        let video = try catalog.insertAsset(
            Asset(contentHash: "v", originalName: "P1000002.MOV", kind: .video, captureDate: Date(), byteSize: 1, remoteID: "v"),
            subjects: [], collections: []).id!
        let files = regularFiles(under: h.library)
        let text = h.root.appendingPathComponent("text.jpg")
        try Data("no picture".utf8).write(to: text)
        let good = try picture(h, "good.jpg", shade: 0.9)

        func refusal(_ source: Int64, _ file: URL) async -> (any Error)? {
            do { _ = try await engine.addAIEdit(sourceID: source, imageFile: file, prompt: "x"); return nil } catch { return error }
        }
        let notText = await refusal(original.id!, text)
        XCTAssertEqual(notText as? EngineError, .notAPicture("text.jpg"))
        let notPNG = await refusal(original.id!, try picture(h, "a.png", shade: 0.9, type: .png))
        XCTAssertEqual(notPNG as? EngineError, .notAPicture("a.png"))
        let noVideo = await refusal(video, good)
        XCTAssertEqual(noVideo as? EditError, .notAPhoto("P1000002.MOV"))
        let unknown = await refusal(9_999, good)
        XCTAssertEqual(unknown as? CatalogError, .notFound("asset 9999"))
        // The AI sent the photo back unchanged.
        let same = await refusal(original.id!, URL(fileURLWithPath: original.localPath!))
        XCTAssertEqual(same as? EngineError, .alreadyInLibrary("P1000001.jpg"))

        XCTAssertEqual(regularFiles(under: h.library), files)
        XCTAssertEqual(try catalog.assetCount(), 2)
    }

    /// An original that was removed from this Mac, or that is still in an old library folder, has no month folder to use.
    func testTheFileNeverLeavesTheLibraryFolder() async throws {
        let h = try EngineHarness(self)
        let engine = try await makeEngine(h)
        let original = try await importPhoto(h, engine)
        let elsewhere = h.root.appendingPathComponent("Old Library/2020/01")
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        for (index, path) in [nil, elsewhere.appendingPathComponent("P1000001.jpg").path].enumerated() {
            try engine.catalog.markLocal(assetID: original.id!, path: path, verified: false)
            let id = try await engine.addAIEdit(
                sourceID: original.id!, imageFile: try picture(h, "\(index).jpg", shade: 0.3 + CGFloat(index) / 10), prompt: "x")
            let file = try XCTUnwrap(try engine.catalog.asset(id: id)?.localPath)
            XCTAssertTrue(file.hasPrefix(h.library.path + "/"), file)
            XCTAssertTrue(file.hasSuffix(
                RemoteKeys.folder(for: original.captureDate, offsetSeconds: nil) + "/P1000001 AI \(index + 1).jpg"), file)
        }
        XCTAssertEqual(regularFiles(under: elsewhere), [])
    }

    // MARK: The hold

    func testTheNextStartReleasesWhatWasHeld() async throws {
        let h = try EngineHarness(self)
        let first = try await makeEngine(h)
        let original = try await importPhoto(h, first)
        let kept = try await first.addAIEdit(sourceID: original.id!, imageFile: try picture(h, "1.jpg", shade: 0.3), prompt: "a")
        let deleted = try await first.addAIEdit(sourceID: original.id!, imageFile: try picture(h, "2.jpg", shade: 0.4), prompt: "b")
        try await first.deleteAssets(ids: [deleted])
        await first.stop()

        let second = try await makeEngine(h)
        try await waitForBackup(h, second, kept)
        try await h.drain(second)
        // The one in Recently Deleted stays held, without jobs.
        XCTAssertEqual(try second.catalog.asset(id: deleted)?.aiHeld, true)
        XCTAssertTrue(try second.catalog.jobs(assetID: deleted).isEmpty)

        // Its restore starts its backup.
        try await second.restoreAssets(ids: [deleted])
        try await waitForBackup(h, second, deleted)
    }

    func testAForgottenEditGetsItsBackupAfterAnHour() async throws {
        let h = try EngineHarness(self)
        let clock = TestClock()
        let engine = try await makeEngine(h, clock: clock.now)
        let original = try await importPhoto(h, engine)
        let id = try await engine.addAIEdit(sourceID: original.id!, imageFile: try picture(h, "1.jpg", shade: 0.3), prompt: "a")

        clock.advance(by: 3_000)
        await engine.releaseForgottenAIEdits()
        XCTAssertEqual(try engine.catalog.asset(id: id)?.aiHeld, true, "the user can still be at work")
        clock.advance(by: 700)
        await engine.releaseForgottenAIEdits()
        try await waitForBackup(h, engine, id)
    }

    // MARK: Delete and purge

    func testAHeldEditThatIsPurgedNeverHadARemoteCopy() async throws {
        let h = try EngineHarness(self)
        let trash = TrashRecorder(folder: h.root.appendingPathComponent("Trash", isDirectory: true))
        let engine = try await makeEngine(h, trash: trash)
        let catalog = engine.catalog
        let original = try await importPhoto(h, engine)
        let id = try await engine.addAIEdit(sourceID: original.id!, imageFile: try picture(h, "1.jpg", shade: 0.3), prompt: "a")
        let edit = try XCTUnwrap(try catalog.asset(id: id))

        try await engine.deleteAssets(ids: [id])
        // A release that comes too late (the user threw it away on the AI screen) starts nothing.
        try await engine.releaseAIEdits(ids: [id])
        await engine.reconcile()
        XCTAssertTrue(try catalog.jobs(assetID: id).isEmpty)
        XCTAssertEqual(try catalog.family(of: original.id!).map(\.id), [original.id])

        let result = try await engine.purgeDeleted(ids: [id])
        XCTAssertEqual(result.purged, 1)
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(trash.calls.map(\.path), [edit.localPath])
        XCTAssertTrue(try catalog.remoteDeletions().isEmpty)
        let thumb = ImportPipeline.thumbnailURL(root: h.config.thumbsURL, contentHash: edit.contentHash, tier: .medium)
        XCTAssertFalse(FileManager.default.fileExists(atPath: thumb.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.localPath!), "the original is never touched")
        XCTAssertTrue(try catalog.isFullyBackedUp(assetID: original.id!, destinationIDs: both))
    }

    func testAPurgeOfTheOriginalKeepsItsEdits() async throws {
        let h = try EngineHarness(self)
        let trash = TrashRecorder(folder: h.root.appendingPathComponent("Trash", isDirectory: true))
        let engine = try await makeEngine(h, trash: trash)
        let catalog = engine.catalog
        let original = try await importPhoto(h, engine)
        let released = try await engine.addAIEdit(sourceID: original.id!, imageFile: try picture(h, "1.jpg", shade: 0.3), prompt: "a")
        try await engine.releaseAIEdits(ids: [released])
        try await waitForBackup(h, engine, released)
        let held = try await engine.addAIEdit(sourceID: original.id!, imageFile: try picture(h, "2.jpg", shade: 0.4), prompt: "b")

        try await engine.deleteAssets(ids: [original.id!])
        let result = try await engine.purgeDeleted(ids: [original.id!])
        XCTAssertEqual(result.purged, 1)
        XCTAssertEqual(trash.calls.map(\.path), [original.localPath])

        XCTAssertEqual(try catalog.search(SearchQuery()).map(\.id), [released, held])
        for id in [released, held] {
            let edit = try XCTUnwrap(try catalog.asset(id: id))
            XCTAssertTrue(FileManager.default.fileExists(atPath: edit.localPath!))
            XCTAssertEqual(edit.aiSourceID, original.id, "the original is a tombstone, and its edits still point at it")
        }
        XCTAssertTrue(try catalog.isFullyBackedUp(assetID: released, destinationIDs: both))
        XCTAssertFalse(try catalog.remoteDeletions().isEmpty)
        for deletion in try catalog.remoteDeletions() { XCTAssertEqual(deletion.assetID, original.id) }

        // The held one still gets its backup, and a further edit its name and its place.
        try await engine.releaseAIEdits(ids: [held])
        try await waitForBackup(h, engine, held)
        let next = try await engine.addAIEdit(sourceID: released, imageFile: try picture(h, "3.jpg", shade: 0.5), prompt: "c")
        XCTAssertEqual(try catalog.asset(id: next)?.originalName, "P1000001 AI 3.jpg")
        XCTAssertEqual(try catalog.family(of: next).map(\.id), [released, held, next])
    }

    // MARK: Favourites, snapshot and sidecar

    func testAFavouriteChangeSendsAnEventAndGetsASnapshot() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine(start: false)
        let catalog = engine.catalog
        let ids = try (0..<2).map { n in
            try catalog.insertAsset(
                Asset(contentHash: "h\(n)", originalName: "a", kind: .photo, captureDate: Date(), byteSize: 1, remoteID: "r\(n)"),
                subjects: [], collections: []).id!
        }
        let events = engine.events()
        let plain = try catalog.snapshotFingerprint()
        try await engine.setFavourite(assetIDs: [ids[0]], isFavourite: true)
        let one = try catalog.snapshotFingerprint()
        XCTAssertNotEqual(one, plain)
        // The other photo instead: the number of favourites is the same, the snapshot is not.
        try await engine.setFavourite(assetIDs: [ids[0]], isFavourite: false)
        XCTAssertEqual(try catalog.snapshotFingerprint(), plain)
        try await engine.setFavourite(assetIDs: [ids[1]], isFavourite: true)
        XCTAssertNotEqual(try catalog.snapshotFingerprint(), one)
        // Nothing changes: no event.
        try await engine.setFavourite(assetIDs: [ids[1]], isFavourite: true)
        await engine.stop()
        var iterator = events.makeAsyncIterator()
        for _ in 0..<3 {
            let event = await iterator.next()
            XCTAssertEqual(event, .assetsChanged)
        }
    }

    func testSidecarReadsOldFilesAndNewOnesSayOnlyWhatIsTrue() throws {
        let old = Data("""
            {"byteSize":1,"camera":{"model":"DC-S5M2X"},"captureDate":"2026-12-20T07:12:00Z","collections":["Trip"],
             "contentHash":"aa","kind":"photo","originalName":"P1.RW2","schema":1,"settings":{"iso":200},"subjects":[]}
            """.utf8)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let sidecar = try decoder.decode(Sidecar.self, from: old)
        XCTAssertEqual(sidecar.originalName, "P1.RW2")
        XCTAssertNil(sidecar.aiSource)
        XCTAssertNil(sidecar.aiPrompt)
        XCTAssertNil(sidecar.isFavourite)

        var asset = Asset(contentHash: "aa", originalName: "P1.RW2", kind: .photo, captureDate: Date(), byteSize: 1, remoteID: "r")
        let plain = String(decoding: try Sidecar(asset: asset, collections: [], subjects: []).encoded(), as: UTF8.self)
        for field in ["aiSource", "aiPrompt", "isFavourite"] { XCTAssertFalse(plain.contains(field), field) }
        asset.isFavourite = true
        asset.aiPrompt = "Fog"
        let new = try Sidecar(asset: asset, collections: [], subjects: [], aiSource: "r0")
        XCTAssertEqual(try decoder.decode(Sidecar.self, from: new.encoded()).isFavourite, true)
        XCTAssertEqual(try decoder.decode(Sidecar.self, from: new.encoded()).aiSource, "r0")
    }
}
