import Foundation
@testable import RollCore
@testable import RollEngine
import RollIngest
import Synchronization
import XCTest

/// The limit: which originals leave, in which order, what the settings say about it, and how they come back.
final class SpaceLimitTests: XCTestCase {
    private func size(_ library: SpaceLibrary, _ names: String...) -> Int64 {
        names.reduce(0) { $0 + Int64(library.bytes[$1]?.count ?? 0) }
    }

    /// The names of the photos whose original is on the Mac.
    private func here(_ library: SpaceLibrary) throws -> [String] {
        try XCTUnwrap(library.mac.engine).catalog.allAssets().filter { $0.localPath != nil }.map(\.originalName).sorted()
    }

    /// Lets the engine do its background work once.
    private func pass(_ library: SpaceLibrary) async throws {
        let engine = try XCTUnwrap(library.mac.engine)
        await engine.spaceWorkWanted()
        try await library.mac.wait("the space work") { await engine.isSpaceWorkDone }
    }

    // MARK: - Order

    func testTheLeastRecentlyUsedOriginalsLeaveFirst() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG", "C.JPG", "D.JPG"])
        let engine = try await library.open(limit: nil)
        // D was opened first, then B. A favourite gets no special treatment, a held file does.
        for name in ["D.JPG", "B.JPG"] {
            await engine.noteUse(assetIDs: [try library.mac.id(name)])
            library.mac.clock.advance(days: 1)
        }
        try await engine.setFavourite(assetIDs: [try library.mac.id("A.JPG")], isFavourite: true)
        try library.change("UPDATE asset SET pinned = 1 WHERE originalName = 'C.JPG'")
        let order = try engine.catalog.leavingCandidates(placeIDs: ["hot", "cold"]).map(\.assetID)
        XCTAssertEqual(order, try ["A.JPG", "D.JPG", "B.JPG"].map { try library.mac.id($0) })

        try await engine.setOriginalsLimit(size(library, "B.JPG", "C.JPG"))
        await engine.start()
        try await library.mac.wait("the originals to leave") { try here(library) == ["B.JPG", "C.JPG"] }
        for name in ["A.JPG", "D.JPG"] { try library.assertInBothPlaces(name) }
        // It stops at the limit, and says that nothing is wrong.
        try await pass(library)
        XCTAssertEqual(try here(library), ["B.JPG", "C.JPG"])
        let status = await engine.spaceStatus()
        XCTAssertEqual(status.usedBytes, size(library, "B.JPG", "C.JPG"))
        XCTAssertEqual(status.originalsHere, 2)
        XCTAssertEqual(status.originalsOnlyInBackup, 2)
        XCTAssertEqual(status.editingCopiesReady, 4)
        XCTAssertNil(status.blockedReason)
        // It counts as backed up, as before.
        let health = await engine.status().health
        XCTAssertEqual(health, .safe)
        XCTAssertEqual(library.clouds.all.flatMap(\.deletes), [])
    }

    func testTheQuestionBeforeALimit() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG", "C.JPG"])
        let engine = try await library.open(limit: nil)
        let all = size(library, "A.JPG", "B.JPG", "C.JPG")
        var preview = try await engine.previewOriginalsLimit(all)
        XCTAssertEqual(preview, SpacePreview(leaving: 0, leavingBytes: 0))
        preview = try await engine.previewOriginalsLimit(all - 1)
        XCTAssertEqual(preview, SpacePreview(leaving: 1, leavingBytes: size(library, "A.JPG")))
        preview = try await engine.previewOriginalsLimit(0)
        XCTAssertEqual(preview, SpacePreview(leaving: 3, leavingBytes: all))
        // One that always stays is not counted.
        try library.change("UPDATE localCopy SET state = 'impossible' WHERE assetID = ?", [try library.mac.id("A.JPG")])
        preview = try await engine.previewOriginalsLimit(0)
        XCTAssertEqual(preview, SpacePreview(leaving: 2, leavingBytes: size(library, "B.JPG", "C.JPG")))
        // Asking changes nothing.
        let status = await engine.spaceStatus()
        XCTAssertNil(status.limitBytes)
        XCTAssertEqual(try here(library).count, 3)
        XCTAssertNil(try library.mac.savedConfig().originalsLimit)
    }

    // MARK: - What it says when nothing can leave

    func testTheSettingsSayWhyNothingLeaves() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open(limit: 0)
        await engine.changeLibraryState { $0.lastTest = nil }
        var status = await engine.spaceStatus()
        XCTAssertEqual(status.blockedReason, "Test the recovery first.")
        await engine.start()
        try await pass(library)
        try library.assertStays()
        _ = try await engine.testRecovery(key: .passphrase(SpaceLibrary.passphrase))
        library.clouds.cold.isDown = true
        try await pass(library)
        status = await engine.spaceStatus()
        XCTAssertEqual(status.blockedReason, "\(DestinationSettings.placeName(id: "cold", kind: nil)) does not answer now.")
        try library.assertStays()
        library.clouds.cold.isDown = false
        try await pass(library)
        status = await engine.spaceStatus()
        XCTAssertNil(status.blockedReason)
        XCTAssertEqual(try here(library), [])
    }

    /// The user tests because the settings ask for it. What waits for the test goes on then, not at the pass of the next hour.
    func testAGoodRecoveryTestStartsTheWork() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open(limit: 0)
        await engine.changeLibraryState { $0.lastTest = nil }
        await engine.start()
        try await pass(library)
        try library.assertStays()
        _ = try await engine.testRecovery(key: .passphrase(SpaceLibrary.passphrase))
        try await library.mac.wait("the originals to leave") { try self.here(library) == [] }
    }

    /// Within the limit nothing is wrong, also without a recovery test.
    func testNoReasonIsShownWithinTheLimit() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open(limit: 1_000_000_000)
        await engine.changeLibraryState { $0.lastTest = nil }
        let status = await engine.spaceStatus()
        XCTAssertNil(status.blockedReason)
        XCTAssertEqual(status.limitBytes, 1_000_000_000)
    }

    // MARK: - Coming back

    func testAnOriginalComesBackIntoItsPlaceAndCountsAsUsed() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG"])
        let engine = try await library.open(limit: 0)
        let paths = try ["A.JPG", "B.JPG"].map { try library.path($0) }
        for name in ["A.JPG", "B.JPG"] {
            let reason = await engine.removeOriginal(assetID: try library.mac.id(name))
            XCTAssertNil(reason)
        }
        // Two that want it at the same time share one download.
        let id = try library.mac.id("A.JPG")
        library.clouds.all.forEach { $0.forgetLog() }
        async let one = engine.originalURL(assetID: id)
        async let two = engine.originalURL(assetID: id)
        let urls = try await [one, two]
        XCTAssertEqual(urls.map(\.path), [paths[0], paths[0]])
        XCTAssertEqual(try Data(contentsOf: urls[0]), library.bytes["A.JPG"])
        XCTAssertEqual(library.clouds.all.flatMap(\.downloads).count, 1)
        let asset = try library.mac.asset("A.JPG")
        XCTAssertEqual(asset.localPath, paths[0])
        XCTAssertTrue(asset.localVerified)
        XCTAssertNotNil(asset.lastUsedAt)
        // It is the last one to leave again, and it does not leave while it is in use.
        let again = await engine.removeOriginal(assetID: id)
        XCTAssertEqual(again, .inUse)
        library.mac.clock.advance(days: 1)
        let later = await engine.removeOriginal(assetID: id)
        XCTAssertNil(later)
        try library.assertGone(from: paths[0])
    }

    func testWithoutANetworkTheSmallCopyOpens() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open(limit: 0)
        let id = try library.mac.id("A.JPG")
        let source = try await engine.editSourceURL(assetID: id)
        XCTAssertEqual(source, .original(URL(fileURLWithPath: try library.path())))
        library.mac.clock.advance(days: 1)
        let reason = await engine.removeOriginal(assetID: id)
        XCTAssertNil(reason)
        for cloud in library.clouds.all { cloud.isDown = true }
        let copy = try await engine.editSourceURL(assetID: id)
        XCTAssertEqual(copy, .editingCopy(engine.localCopies.url(try library.mac.asset("A.JPG"))))
        // An edit is saved, and the grid shows it.
        var recipe = EditRecipe()
        recipe.light.exposure = 0.7
        try await engine.saveEdit(assetID: id, recipe: recipe)
        let asset = try library.mac.asset("A.JPG")
        let thumbnail = ImportPipeline.thumbnailURL(root: library.mac.config.thumbsURL, contentHash: asset.contentHash, tier: .medium)
        XCTAssertEqual(try Data(contentsOf: thumbnail), StandInCopies.thumbnail(copy.url, recipe))
        XCTAssertEqual(try engine.catalog.staleThumbnailAssetIDs(), [])
        // One that only the original shows is saved too; its thumbnails wait.
        recipe.optics.lensCorrection = false
        do {
            try await engine.saveEdit(assetID: id, recipe: recipe)
            XCTFail("the thumbnails need the original")
        } catch EditError.thumbnailsFailed {}
        XCTAssertEqual(try engine.catalog.edit(assetID: id), recipe)
        XCTAssertEqual(try engine.catalog.staleThumbnailAssetIDs(), [id])
        do {
            _ = try await engine.originalURL(assetID: id)
            XCTFail("no cloud answers")
        } catch { XCTAssertEqual(error as? EngineError, .originalOutOfReach) }
        // The network is back: the original comes, and with it the thumbnails.
        for cloud in library.clouds.all { cloud.isDown = false }
        let url = try await engine.originalURL(assetID: id)
        XCTAssertEqual(try Data(contentsOf: url), library.bytes["A.JPG"])
        try await library.mac.wait("the thumbnails") { try engine.catalog.staleThumbnailAssetIDs().isEmpty }
    }

    /// The small copy is gone from this Mac too: it comes from a cloud, before the big original does.
    func testTheSmallCopyComesFromACloud() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open(limit: 0)
        let id = try library.mac.id("A.JPG")
        let reason = await engine.removeOriginal(assetID: id)
        XCTAssertNil(reason)
        let copy = engine.localCopies.url(try library.mac.asset("A.JPG"))
        try FileManager.default.removeItem(at: copy)
        library.clouds.all.forEach { $0.forgetLog() }
        let source = try await engine.editSourceURL(assetID: id)
        XCTAssertEqual(source, .editingCopy(copy))
        XCTAssertEqual(library.clouds.all.flatMap(\.downloads), [RemoteKeys.editing(try library.mac.asset("A.JPG"))])
        XCTAssertNil(try library.mac.asset("A.JPG").localPath)
    }

    // MARK: - Videos

    /// A small video is made when a video is about to leave, not before, and it never goes to a cloud.
    func testASmallVideoIsMadeWhenItIsNeeded() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "V1.MP4", "V2.MP4"])
        let engine = try await library.open(limit: nil, start: true)
        await engine.noteUse(assetIDs: [try library.mac.id("A.JPG"), try library.mac.id("V2.MP4")])
        library.mac.clock.advance(days: 1)
        library.copies.forget()
        try await pass(library)
        XCTAssertEqual(library.copies.made, [], "nothing has to leave")
        try await engine.setOriginalsLimit(size(library, "A.JPG", "V2.MP4"))
        try await library.mac.wait("the video to leave") { try here(library) == ["A.JPG", "V2.MP4"] }
        XCTAssertEqual(library.copies.made, ["V1.MP4"])
        let source = try await engine.editSourceURL(assetID: try library.mac.id("V1.MP4"))
        XCTAssertEqual(source, .editingCopy(engine.localCopies.url(try library.mac.asset("V1.MP4"))))
        XCTAssertEqual(source.url.pathExtension, "mp4")
        try library.assertInBothPlaces("V1.MP4")
        let videos = try engine.catalog.jobs(assetID: try library.mac.id("V1.MP4"))
        XCTAssertEqual(Set(videos.map(\.role)), [.original, .sidecar])
        let url = try await engine.originalURL(assetID: try library.mac.id("V1.MP4"))
        XCTAssertEqual(try Data(contentsOf: url), library.bytes["V1.MP4"])
    }

    /// A video that stopped the encoder is not tried again by itself.
    func testAStalledVideoIsRemembered() async throws {
        let library = try await SpaceLibrary(self, names: ["V1.MP4"])
        library.copies.fail("V1.MP4", with: VideoCopyError.stalled)
        library.copies.forget()
        var engine = try await library.open(limit: 0, start: true, change: { $0.build = "1" })
        try await library.mac.wait("the first try") { library.copies.made.count == 1 }
        for _ in 0..<3 {
            library.mac.clock.advance(days: 2)
            try await pass(library)
        }
        XCTAssertEqual(library.copies.made.count, 1)
        try library.assertStays("V1.MP4")
        var status = await engine.spaceStatus()
        XCTAssertEqual(status.failedVideos, 1)
        // The same version of Album, opened again.
        engine = try await library.open(limit: 0, start: true, change: { $0.build = "1" })
        try await pass(library)
        XCTAssertEqual(library.copies.made.count, 1)
        // A click of the user.
        try await engine.retrySmallCopies()
        try await library.mac.wait("the second try") { library.copies.made.count == 2 }
        // A new version of Album, and this time it works.
        library.copies.fail("V1.MP4", with: nil)
        engine = try await library.open(limit: 0, start: true, change: { $0.build = "2" })
        try await library.mac.wait("the video to leave") { try here(library) == [] }
        XCTAssertEqual(library.copies.made.count, 3)
        status = await engine.spaceStatus()
        XCTAssertEqual(status.failedVideos, 0)
    }

    /// A stop of the engine ends a running encode in an orderly way and waits for its end.
    func testAStopWaitsForTheVideo() async throws {
        let library = try await SpaceLibrary(self, names: ["V1.MP4"])
        library.copies.setVideoTime(.seconds(60))
        try await library.open(limit: 0, start: true)
        try await library.mac.wait("the video to start") { library.copies.startedVideos == 1 }
        XCTAssertEqual(library.copies.endedVideos, 0)
        let start = ContinuousClock.now
        await library.mac.quit()
        XCTAssertEqual(library.copies.endedVideos, 1)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(10))
        // It was no failure: the next start tries again.
        library.copies.setVideoTime(.zero)
        try await library.open(limit: 0, start: true)
        try await library.mac.wait("the video to leave") { try here(library) == [] }
    }

    // MARK: - Small copies

    func testCopiesAreMadeOneAtATimeAndOnlyOnPower() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG", "C.JPG", "V1.MP4", "V2.MP4"])
        let onPower = Mutex(false)
        let engine = try await library.open(limit: nil)
        try library.change("DELETE FROM localCopy")
        try library.change("DELETE FROM uploadJob WHERE role = 'editing'")
        for cloud in library.clouds.all {
            for name in cloud.names() where name.hasSuffix(RemoteKeys.editingEnding) { try cloud.remove(name) }
        }
        _ = engine
        library.copies.forget()
        let running = try await library.open(limit: 0, start: true, change: { $0.mayMakeCopies = { onPower.withLock { $0 } } })
        try await pass(library)
        XCTAssertEqual(library.copies.made, [])
        XCTAssertEqual(try here(library).count, 5)
        let status = await running.spaceStatus()
        XCTAssertEqual(status.blockedReason, SpaceBlock.waitsForPower.message)
        onPower.withLock { $0 = true }
        library.mac.clock.advance(days: 1)
        try await library.mac.wait("everything to leave") { try here(library) == [] }
        XCTAssertEqual(library.copies.made.count, 5)
        XCTAssertEqual(library.copies.mostAtOnce, 1)
    }

    /// The copy of a small picture can need more space than the picture.
    func testACopyThatIsLargerThanItsOriginalIsNotKept() async throws {
        let library = try await SpaceLibrary(self)
        try await library.open(limit: nil)
        try library.change("DELETE FROM localCopy")
        library.copies.setSize(1_000_000)
        library.copies.forget()
        let engine = try await library.open(limit: 0, start: true)
        try await library.mac.wait("the try") { try engine.catalog.localCopy(assetID: library.mac.id("A.JPG"))?.state == .impossible }
        try await pass(library)
        try library.assertStays()
        XCTAssertEqual(library.copies.made.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: engine.localCopies.url(try library.mac.asset("A.JPG")).path))
        let status = await engine.spaceStatus()
        XCTAssertEqual(status.originalsWithoutCopy, 1)
        XCTAssertEqual(status.editingCopiesTotal, 0)
        XCTAssertEqual(status.blockedReason, SpaceBlock.onlyFixedOriginals.message)
    }

    /// HDR, transparent, or not faithful: the original stays for good, and nobody tries again.
    func testAPhotoThatAllowsNoCopyStays() async throws {
        for error: any Error & Sendable in [
            EditingCopyError.cannotMake("an HDR picture"), EditingCopyError.notFaithful(difference: 9),
        ] {
            let library = try await SpaceLibrary(self)
            try await library.open(limit: nil)
            try library.change("DELETE FROM localCopy")
            library.copies.fail("A.JPG", with: error)
            library.copies.forget()
            let engine = try await library.open(limit: 0, start: true)
            try await library.mac.wait("the try") { library.copies.made.count == 1 }
            library.mac.clock.advance(days: 30)
            try await pass(library)
            XCTAssertEqual(library.copies.made.count, 1)
            try library.assertStays()
            let status = await engine.spaceStatus()
            XCTAssertEqual(status.originalsWithoutCopy, 1)
        }
    }

    // MARK: - Keep all originals

    /// The library after the update, for a year of background work: nothing ever leaves.
    func testAYearWithKeepAllRemovesNothing() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG", "V1.MP4"])
        let config = try library.mac.savedConfig()
        XCTAssertFalse(config.evictionEnabled)
        XCTAssertNil(config.originalsLimit)
        let engine = try await library.mac.open {
            $0.copies = library.copies.maker
            $0.mayMakeCopies = { true }
        }
        let files = regularFiles(under: library.mac.library)
        for _ in 0..<24 {
            library.mac.clock.advance(days: 15.2)
            await engine.runHourlyChores()
            try await pass(library)
        }
        XCTAssertEqual(regularFiles(under: library.mac.library), files)
        for name in library.names { try library.assertStays(name) }
        XCTAssertEqual(library.clouds.all.flatMap(\.deletes).filter { $0.hasPrefix("20") }, [])
    }

    /// The numbers of an older Album stay in the file, and they are no limit.
    func testTheOldNumbersAreNoLimit() throws {
        var config = EngineConfig(appSupport: URL(fileURLWithPath: "/a"), libraryRoot: URL(fileURLWithPath: "/b"))
        config.keepLocalDays = 1
        config.localCacheBytes = 5
        XCTAssertNil(config.originalsLimit)
        config.originalsLimit = 7
        let saved = try JSONDecoder().decode(EngineConfig.self, from: JSONEncoder().encode(config))
        XCTAssertEqual(saved.originalsLimit, 7)
        XCTAssertEqual([saved.keepLocalDays, Int(saved.localCacheBytes)], [1, 5])
    }

    // MARK: - A place that lacks a photo

    /// A photo whose original is only in the backup, and one place lost it: it comes back once, and goes there again.
    func testAPlaceThatLacksAPhotoGetsItFromTheOtherOne() async throws {
        let library = try await SpaceLibrary(self)
        var engine = try await library.open(limit: 0)
        let id = try library.mac.id("A.JPG")
        let reason = await engine.removeOriginal(assetID: id)
        XCTAssertNil(reason)
        let asset = try library.mac.asset("A.JPG")
        try library.clouds.cold.remove(RemoteKeys.original(asset))
        let job = try XCTUnwrap(try engine.catalog.jobs(assetID: id).first { $0.role == .original && $0.destinationID == "cold" })
        try engine.catalog.giveUp(job, reason: "gone", now: library.mac.clock.now())
        engine = try await library.open(limit: 0, start: true)
        try await library.mac.wait("the pair in cloud copy 2") {
            let jobs = try engine.catalog.jobs(assetID: id).filter { $0.status == .verified }
            return StagingStore.completePair(jobs, destination: "cold") != nil
        }
        try library.assertInBothPlaces()
        // It leaves again by the rule.
        library.mac.clock.advance(days: 1)
        try await library.mac.wait("the original to leave") { try here(library) == [] }
        try library.assertInBothPlaces()
    }

    /// A place moved, and the new one lacks only the editing copy: it comes from the copy on this Mac. The original is not
    /// needed for it and does not come back.
    func testANewPlaceGetsTheEditingCopyWithoutTheOriginal() async throws {
        let library = try await SpaceLibrary(self)
        var engine = try await library.open(limit: 0)
        let id = try library.mac.id("A.JPG")
        let reason = await engine.removeOriginal(assetID: id)
        XCTAssertNil(reason)
        let old = RemoteKeys.editing(try library.mac.asset("A.JPG"))
        try library.clouds.cold.remove(old)
        try engine.catalog.resetJobsForNewLocation(destinationID: "cold", now: library.mac.clock.now())
        library.clouds.all.forEach { $0.forgetLog() }
        engine = try await library.open(limit: 0, start: true)
        try await library.mac.wait("the editing copy in cloud copy 2") {
            try engine.catalog.jobs(assetID: id).contains { $0.role == .editing && $0.destinationID == "cold" && $0.status == .verified }
        }
        XCTAssertEqual(library.clouds.cold.names().filter { $0.hasSuffix(RemoteKeys.editingEnding) }.count, 1)
        XCTAssertEqual(try here(library), [])
        XCTAssertEqual(library.clouds.all.flatMap(\.downloads).filter { $0.hasSuffix(".JPG.age") }, [], "the original stays in the backup")
        try library.assertInBothPlaces()
    }
}
