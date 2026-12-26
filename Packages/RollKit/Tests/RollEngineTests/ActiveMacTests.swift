import Foundation
import GRDB
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import Synchronization
import XCTest

/// Two Macs with one library: one of them is the active one.
final class ActiveMacTests: XCTestCase {
    private func expectNotActive(_ name: String?, _ what: String, _ body: () async throws -> some Any, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await body()
            XCTFail("\(what) must be refused", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? EngineError, .notActiveMac(name: name), what, file: file, line: line)
        }
    }

    /// The whole story: a new Mac takes the library, the old one finishes its uploads and only shows it, the new one gets
    /// what came late, and then the old one is used again.
    func testTheLibraryMovesToANewMacAndBack() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let oldEngine = try await old.mac.open()
        let drop = old.clouds.root.appendingPathComponent("drop")
        try await importWithHeldUploads(["LATE1.JPG", "LATE2.JPG"], old)

        let new = try old.newMac(self)
        let newEngine = try await new.open()
        try await new.recover(old.passphrase)
        try await new.settle()
        XCTAssertEqual(try new.names(), OldLibrary.names)
        var active = await newEngine.keysStatus().activeMac
        XCTAssertEqual(active, .init(isThisMac: true, name: "New Mac"))
        var since = await newEngine.keysStatus().activeSince
        XCTAssertNil(since)

        // The old Mac reads it (every hour; here now).
        await oldEngine.readLibraryInformation()
        active = await oldEngine.keysStatus().activeMac
        XCTAssertEqual(active, .init(isThisMac: false, name: "New Mac"))
        let hasNewerWork = await oldEngine.keysStatus().otherMacHasNewerWork
        XCTAssertNil(hasNewerWork, "it did not give anything up")
        since = await oldEngine.keysStatus().activeSince
        XCTAssertEqual(
            try XCTUnwrap(since).timeIntervalSinceReferenceDate, new.clock.now().timeIntervalSinceReferenceDate, accuracy: 60,
            "since the new Mac took the library")
        let id = try old.mac.id("P1011.JPG")
        await expectNotActive("New Mac", "import") {
            try await oldEngine.startFileImport(urls: TestPictures.files(["NO.JPG"], seed: 300, in: drop))
        }
        await expectNotActive("New Mac", "edit") { try await oldEngine.saveEdit(assetID: id, recipe: EditRecipe()) }
        await expectNotActive("New Mac", "revert") { try await oldEngine.revertEdit(assetID: old.mac.id("P1010.JPG")) }
        await expectNotActive("New Mac", "collection") { try await oldEngine.addToCollection(assetIDs: [id], name: "No") }
        await expectNotActive("New Mac", "collection") {
            try await oldEngine.removeFromCollection(assetIDs: [id], name: "Lisbon", deletingIfEmpty: true)
        }
        await expectNotActive("New Mac", "favourite") { try await oldEngine.setFavourite(assetIDs: [id], isFavourite: false) }
        await expectNotActive("New Mac", "presets") { try await oldEngine.savePresets(AlbumPresets.all) }
        await expectNotActive("New Mac", "presets") { try await oldEngine.deletePresets(ids: [UUID()]) }
        await expectNotActive("New Mac", "group") { try await oldEngine.groupPhotos(ids: [id]) }
        await expectNotActive("New Mac", "out of a group") { try await oldEngine.takeOutOfGroup(ids: [id]) }
        await expectNotActive("New Mac", "on top") { try await oldEngine.putOnTop(assetID: id) }
        await expectNotActive("New Mac", "location") { try await oldEngine.setLocation(assetIDs: [id], place: "No") }
        await expectNotActive("New Mac", "many edits") {
            try await oldEngine.saveEdits([SavedEdit(assetID: id, recipe: EditRecipe())])
        }
        await expectNotActive("New Mac", "delete") { try await oldEngine.deleteAssets(ids: [id]) }
        await expectNotActive("New Mac", "restore") { try await oldEngine.restoreAssets(ids: [id]) }
        await expectNotActive("New Mac", "purge") { try await oldEngine.purgeDeleted(ids: nil) }
        await expectNotActive("New Mac", "AI edit") {
            try await oldEngine.addAIEdit(sourceID: id, imageFile: drop.appendingPathComponent("LATE1.JPG"), prompt: "x")
        }
        let firstPerson = try await oldEngine.catalog.database.read { try Int64.fetchOne($0, sql: "SELECT MIN(id) FROM person") }
        let person = try XCTUnwrap(firstPerson)
        await expectNotActive("New Mac", "rename") { try await oldEngine.renamePerson(id: person, name: "No") }
        await expectNotActive("New Mac", "hide") { try await oldEngine.setPersonHidden(id: person, hidden: true) }
        await expectNotActive("New Mac", "empty card") { try await oldEngine.emptyCard(cardID: "any", notInAlbum: 9, mark: 1) }
        await expectNotActive("New Mac", "new passphrase") { try await oldEngine.changePassphrase("no") }
        // Looking and exporting work.
        let url = try await oldEngine.originalURL(assetID: id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try oldEngine.catalog.search(SearchQuery(text: "Lisbon")).count, 2)

        // It cannot take the library back while its photos are still on their way.
        do {
            try await oldEngine.takeOverLibrary()
            XCTFail("its uploads come first")
        } catch { XCTAssertEqual(error as? EngineError, .uploadsNotFinished) }

        // Its photos still go to the clouds, its catalog copies do not.
        let held = try oldEngine.catalog.allJobs().filter { $0.role == .snapshot && $0.status != .verified }.map(\.remoteKey)
        XCTAssertFalse(held.isEmpty, "the import of the late photos made a copy that waits")
        for cloud in old.clouds.all { cloud.holdUploads(nil) }
        try await old.mac.wait("the late photos in both clouds") {
            try ["LATE1.JPG", "LATE2.JPG"].allSatisfy { name in
                try oldEngine.catalog.jobs(assetID: old.mac.id(name)).filter { $0.status == .verified }.count == 4
            }
        }
        try await oldEngine.runCatalogBackup()
        try await old.mac.wait("no open upload") { await oldEngine.status().pendingUploads == 0 }
        let stored = Set(old.clouds.hot.names("catalog/") + old.clouds.cold.names("catalog/"))
        XCTAssertTrue(stored.isDisjoint(with: held), "a Mac that is not active adds no copy of its catalog")
        XCTAssertEqual(
            Set(try oldEngine.catalog.allJobs().filter { held.contains($0.remoteKey) }.map(\.status)), [.retired])
        XCTAssertEqual(old.clouds.hot.deletes + old.clouds.cold.deletes, [])

        // The new Mac looks once a day, and takes them.
        let photos = old.clouds.hot.names("2025/06/")
        new.clock.advance(days: 1.1)
        try await newEngine.lookForNewPhotos()
        try await new.settle()
        XCTAssertEqual(try new.names(), (OldLibrary.names + ["LATE1.JPG", "LATE2.JPG"]).sorted())
        XCTAssertNotNil(try new.asset("LATE2.JPG").localPath)
        XCTAssertEqual(old.clouds.hot.names("2025/06/"), photos, "nothing is sent twice")

        // The new Mac changes the library; then the old one is used again.
        try await newEngine.addToCollection(assetIDs: [new.id("LATE1.JPG")], name: "New")
        try await newEngine.setFavourite(assetIDs: [new.id("P1012.JPG")], isFavourite: true)
        try await newEngine.deleteAssets(ids: [new.id("P1017.JPG")])
        try await new.copyCatalog()
        let wanted = try LibraryContent.of(newEngine.catalog)
        let paths = try Dictionary(uniqueKeysWithValues: oldEngine.catalog.allAssets().map { ($0.contentHash, $0.localPath) })
        for cloud in old.clouds.all { cloud.forgetLog() }
        try await oldEngine.takeOverLibrary()
        try await old.mac.settle()
        active = await oldEngine.keysStatus().activeMac
        XCTAssertEqual(active, .init(isThisMac: true, name: "Old Mac"))
        assertSame(try LibraryContent.of(oldEngine.catalog), wanted)
        // The originals that are here were used, where they are, and the earlier catalog is in a file.
        XCTAssertEqual(old.clouds.hot.downloads.filter { $0.hasPrefix("20") && !$0.hasSuffix(".json.age") }, [])
        for asset in try oldEngine.catalog.allAssets() where asset.purgedAt == nil {
            XCTAssertEqual(asset.localPath, paths[asset.contentHash] ?? nil, asset.originalName)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.mac.appSupport.appendingPathComponent("catalog-before-recovery.sqlite").path))
        XCTAssertEqual(old.clouds.hot.names("2025/06/"), photos)
        try await oldEngine.setFavourite(assetIDs: [id], isFavourite: false)

        // Now the other one only shows it.
        await newEngine.readLibraryInformation()
        await expectNotActive("Old Mac", "edit") { try await newEngine.saveEdit(assetID: new.id("P1010.JPG"), recipe: EditRecipe()) }
        XCTAssertEqual(old.clouds.hot.deletes + old.clouds.cold.deletes, [])
    }

    /// The old Mac has photos on their way when another one takes over. They are imported before that: an engine that runs
    /// can hear the news at any moment, and then it imports nothing.
    private func importWithHeldUploads(_ names: [String], _ old: OldLibrary) async throws {
        let engine = try XCTUnwrap(old.mac.engine)
        for cloud in old.clouds.all { cloud.holdUploads { $0.hasPrefix("20") || $0.hasPrefix("catalog/") } }
        try await old.mac.add(TestPictures.files(names, in: old.clouds.root.appendingPathComponent("drop")))
        var late: Set<String> = []
        try await old.mac.wait("the pairs and a catalog copy on their way") {
            late = Set(try engine.catalog.allJobs().filter(\.isOpen).map(\.remoteKey))
            return late.count { $0.hasPrefix("20") } == 2 * names.count && late.contains { $0.hasPrefix("catalog/") }
        }
        // Only what the old Mac sends waits, not the first catalog copy of the new one.
        for cloud in old.clouds.all { cloud.holdUploads { [late] in late.contains($0) } }
    }

    /// No answer from a cloud changes nothing.
    func testNoAnswerChangesNoState() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let new = try old.newMac(self)
        try await new.open()
        try await new.recover(old.passphrase)
        try await new.settle()
        await new.quit()
        for cloud in old.clouds.all { cloud.isDown = true }
        let engine = try await old.mac.open()
        await engine.readLibraryInformation()
        var active = await engine.isActiveMac
        XCTAssertTrue(active, "it does not know better")
        // But it deletes nothing in a cloud, and sends no copy, before it could look.
        old.clouds.cold.isDown = false
        await engine.readLibraryInformation()
        active = await engine.isActiveMac
        XCTAssertFalse(active)
        // And what it knows stays, also when the place that said it is away.
        old.clouds.cold.isDown = true
        old.clouds.hot.isDown = true
        try await old.mac.open()
        active = await old.mac.engine!.isActiveMac
        XCTAssertFalse(active)
    }

    /// A Mac that was offline purges a photo that the new Mac still has: nothing is deleted in a cloud.
    func testAMacThatLostTheLibraryDeletesNothingInACloud() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let new = try old.newMac(self)
        try await new.open()
        try await new.recover(old.passphrase)
        try await new.settle()
        let before = try old.clouds.all.map { try $0.objects() }

        for cloud in old.clouds.all { cloud.isDown = true }
        let engine = try await old.mac.open()
        let id = try old.mac.id("P1012.JPG")
        try await engine.deleteAssets(ids: [id])
        _ = try await engine.purgeDeleted(ids: [id])
        XCTAssertFalse(try engine.catalog.pendingRemoteDeletions(destinationIDs: ["hot"]).isEmpty)
        for cloud in old.clouds.all { cloud.isDown = false }
        try await old.mac.wait("the news") {
            await engine.readLibraryInformation()
            return await !engine.isActiveMac
        }
        try? await engine.runCatalogBackup()
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(old.clouds.hot.deletes + old.clouds.cold.deletes, [])
        for (cloud, objects) in zip(old.clouds.all, before) {
            let now = try cloud.objects()
            for (name, digest) in objects { XCTAssertEqual(now[name], digest, name) }
        }
    }

    /// A delete that failed is left from before the library moved. Right before the next try, this Mac asks who is active:
    /// also when it has not heard the news yet, and nothing goes when the place does not say it.
    func testBeforeADeleteTheMacAsksWhoIsActive() async throws {
        let old = try OldLibrary(self)
        let engine = try await prepareDeleteBeforeAMove(old)
        // The news is only in the place that does not answer.
        for name in old.clouds.cold.names("library/").dropFirst() { try old.clouds.cold.remove(name) }
        old.clouds.hot.refuseLists { $0 == LibraryInformation.prefix }
        _ = await engine.removeKnownUnlockedCopies()
        XCTAssertEqual(old.clouds.hot.deletes, [])
        old.clouds.hot.refuseLists(nil)
        _ = await engine.removeKnownUnlockedCopies()
        XCTAssertEqual(old.clouds.hot.deletes, [])
        let isActiveNow = await engine.isActiveMac
        XCTAssertFalse(isActiveNow)
    }

    /// The keychain does not give the key any more, so this Mac cannot read who is active. The names say that there is news.
    func testWithoutItsKeyAMacDeletesNothingAfterAMove() async throws {
        let old = try OldLibrary(self)
        let engine = try await prepareDeleteBeforeAMove(old)
        try old.mac.vault.delete(account: KeyVault.dailyIdentityAccount)
        let identity = await engine.ownDailyIdentity()
        XCTAssertNil(identity)
        _ = await engine.removeKnownUnlockedCopies()
        XCTAssertEqual(old.clouds.hot.deletes, [])
        old.clouds.hot.refuseLists { $0 == LibraryInformation.prefix }
        _ = await engine.removeKnownUnlockedCopies()
        XCTAssertEqual(old.clouds.hot.deletes, [])
        old.clouds.hot.refuseLists(nil)
        // Without news, its own purge goes on.
        for cloud in old.clouds.all { for name in cloud.names("library/").dropFirst() { try cloud.remove(name) } }
        _ = await engine.removeKnownUnlockedCopies()
        XCTAssertEqual(old.clouds.hot.deletes.count, 2)
    }

    /// It does not send a catalog copy of its own either: that would be the newest one.
    func testWithoutItsKeyAMacSendsNoCatalogCopyAfterAMove() async throws {
        let old = try OldLibrary(self)
        let engine = try await prepareDeleteBeforeAMove(old)
        try old.mac.vault.delete(account: KeyVault.dailyIdentityAccount)
        await engine.readLibraryInformation()
        let afterTheMove = await engine.mayUploadCatalogCopy()
        XCTAssertEqual(afterTheMove, .wait(UploadWorker.shortWait))
        // Without news, its copies go on.
        for cloud in old.clouds.all { for name in cloud.names("library/").dropFirst() { try cloud.remove(name) } }
        await engine.readLibraryInformation()
        let withoutNews = await engine.mayUploadCatalogCopy()
        XCTAssertEqual(withoutNews, .go)
    }

    /// The library moves while "Back up now" waits: it says so at once, and not what happened to its upload.
    func testBackUpNowStopsWhenTheLibraryMoves() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let engine = try await old.mac.open()
        try await old.mac.settle()
        let before = try engine.catalog.newestCatalogCopy()
        for cloud in old.clouds.all { cloud.holdUploads { $0.hasPrefix("catalog/") } }
        let backUp = Task { try await engine.backUpLibraryDataNow() }
        try await old.mac.wait("a copy on its way") { try engine.catalog.newestCatalogCopy() != before }
        let own = try XCTUnwrap(engine.catalog.newestCatalogCopy())
        for cloud in old.clouds.all { cloud.holdUploads { $0 == own } }
        let new = try old.newMac(self)
        try await new.open()
        try await new.recover(old.passphrase)
        try await new.settle()
        await engine.readLibraryInformation()
        await expectNotActive("New Mac", "Back up now") { try await backUp.value }
        XCTAssertEqual(old.clouds.all.flatMap { $0.names(own) }, [])
    }

    /// The news is damaged in cloud copy 1 and good in cloud copy 2.
    func testADamagedInformationDoesNotHideTheNews() async throws {
        let old = try OldLibrary(self)
        let engine = try await prepareDeleteBeforeAMove(old)
        let news = try XCTUnwrap(old.clouds.hot.names("library/").last)
        XCTAssertEqual(old.clouds.cold.names("library/").last, news)
        try old.clouds.hot.damage(news)
        // Cloud copy 2 does not give it now. This Mac does not know what it says, so it deletes nothing.
        old.clouds.cold.refuseDownloads { $0 == news }
        _ = await engine.removeKnownUnlockedCopies()
        XCTAssertEqual(old.clouds.hot.deletes, [])
        old.clouds.cold.refuseDownloads(nil)
        _ = await engine.removeKnownUnlockedCopies()
        XCTAssertEqual(old.clouds.hot.deletes, [])
        let isActive = await engine.isActiveMac
        XCTAssertFalse(isActive)
    }

    /// The news is only in cloud copy 2, and cloud copy 2 does not answer. Then nothing goes in cloud copy 1 either.
    func testADeleteNeedsAnAnswerOfEveryPlace() async throws {
        let old = try OldLibrary(self)
        let engine = try await prepareDeleteBeforeAMove(old)
        for name in old.clouds.hot.names("library/").dropFirst() { try old.clouds.hot.remove(name) }
        old.clouds.cold.isDown = true
        _ = await engine.removeKnownUnlockedCopies()
        XCTAssertEqual(old.clouds.hot.deletes, [])
        try old.mac.vault.delete(account: KeyVault.dailyIdentityAccount)
        _ = await engine.removeKnownUnlockedCopies()
        XCTAssertEqual(old.clouds.hot.deletes, [])
        try old.mac.vault.storeDailyIdentity(old.daily)
        old.clouds.cold.isDown = false
        _ = await engine.removeKnownUnlockedCopies()
        XCTAssertEqual(old.clouds.hot.deletes, [])
        let isActive = await engine.isActiveMac
        XCTAssertFalse(isActive)
    }

    /// The old Mac has a delete in cloud copy 1 that failed, and then a new Mac takes the library over. The old one is closed
    /// meanwhile, and its jobs do not start again: it reads the clouds only when a test asks it to.
    private func prepareDeleteBeforeAMove(_ old: OldLibrary) async throws -> Engine {
        try await old.update()
        let engine = try await old.mac.open()
        try await old.mac.settle()
        old.clouds.hot.refuseDeletes(true)
        let id = try old.mac.id("P1012.JPG")
        try await engine.deleteAssets(ids: [id])
        _ = try await engine.purgeDeleted(ids: [id])
        try await old.mac.wait("a copy that knows the purge") {
            let last = try engine.catalog.pendingRemoteDeletions(destinationIDs: ["hot"]).compactMap(\.id).max()
            return try last.map { try engine.catalog.lastDeletionInACloud() >= $0 } ?? false
        }
        await old.mac.quit()
        let new = try old.newMac(self)
        try await new.open()
        try await new.recover(old.passphrase)
        try await new.settle()
        await new.quit()
        old.clouds.hot.refuseDeletes(false)

        let again = try await old.mac.open(start: false)
        let isActive = await again.isActiveMac
        XCTAssertTrue(isActive, "it has not heard the news")
        return again
    }

    // MARK: - A late claim

    /// The new Mac cannot say in a cloud that it is the active one, and the old Mac goes on meanwhile. The claim would then take
    /// the library with an older state. It is dropped, and the new Mac starts again from the newest state when the user wants it.
    func testALateClaimDoesNotTakeTheLibrary() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let oldEngine = try await old.mac.open()
        try await old.mac.settle()
        let before = Set(old.clouds.hot.names("library/"))
        for cloud in old.clouds.all { cloud.holdUploads { $0.hasPrefix("library/") && !before.contains($0) } }
        let new = try old.newMac(self)
        let engine = try await new.open()
        try await new.recover(old.passphrase)
        try await new.wait("the photos") { await !engine.isRecovering }
        // The user works on both Macs.
        try await engine.addToCollection(assetIDs: [new.id("P1011.JPG")], name: "Work of the new Mac")
        try await oldEngine.addToCollection(assetIDs: [old.mac.id("P1012.JPG")], name: "Work of the old Mac")
        try await old.copyCatalog()
        let copies = Set(old.clouds.hot.names("catalog/"))

        for cloud in old.clouds.all { cloud.holdUploads(nil) }
        try await new.wait("the news") { await !engine.isActiveMac }
        let active = await engine.keysStatus().activeMac
        XCTAssertEqual(active, .init(isThisMac: false, name: "Old Mac"))
        // Not "used on the old Mac since last year": the pages say why this Mac does not use it any more.
        let hasNewerWork = await engine.keysStatus().otherMacHasNewerWork
        XCTAssertEqual(hasNewerWork, true)
        await expectNotActive("Old Mac", "collection") { try await engine.addToCollection(assetIDs: [new.id("P1010.JPG")], name: "No") }
        try await new.wait("no open upload") { await engine.status().pendingUploads == 0 }
        for cloud in old.clouds.all { XCTAssertEqual(Set(cloud.names("library/")), before, cloud.id) }
        XCTAssertEqual(Set(old.clouds.hot.names("catalog/")), copies)
        await oldEngine.readLibraryInformation()
        let isOldActive = await oldEngine.isActiveMac
        XCTAssertTrue(isOldActive)
        // What the user did here is in a file, and Album says so.
        let message = await engine.recoveryStatus().message
        XCTAssertEqual(
            message, "“Old Mac” saved newer work, so this Mac only shows the library now. "
                + "Your changes on this Mac are saved in catalog-before-move.sqlite.")
        let saved = try Catalog.openReadOnly(path: new.appSupport.appendingPathComponent("catalog-before-move.sqlite"))
        XCTAssertEqual(try saved.search(SearchQuery(text: "Work of the new Mac")).count, 1)

        // It stays so after a restart, and "Use this Mac again" is the way on.
        let again = try await new.open()
        let isActive = await again.isActiveMac
        XCTAssertFalse(isActive)
        let stillHasNewerWork = await again.keysStatus().otherMacHasNewerWork
        XCTAssertEqual(stillHasNewerWork, true)
        try await again.takeOverLibrary()
        try await new.settle()
        let isActiveNow = await again.isActiveMac
        XCTAssertTrue(isActiveNow)
        let hasNewerWorkNow = await again.keysStatus().otherMacHasNewerWork
        XCTAssertNil(hasNewerWorkNow)
        XCTAssertEqual(try again.catalog.search(SearchQuery(text: "Work of the old Mac")).count, 1)
        XCTAssertEqual(try new.names(), OldLibrary.names)
        XCTAssertEqual(old.clouds.hot.deletes + old.clouds.cold.deletes, [])
    }

    /// The new Mac gave the library up for work of the old Mac that only cloud copy 2 has. The old Mac is closed again.
    private func newerWorkInCloudCopy2(_ old: OldLibrary, key: RecoveryKey) async throws -> (mac: TestMac, engine: Engine) {
        let oldEngine = try await old.mac.open()
        let before = old.clouds.all.map { Set($0.names("library/")) }
        for (cloud, before) in zip(old.clouds.all, before) { cloud.holdUploads { $0.hasPrefix("library/") && !before.contains($0) } }
        let new = try old.newMac(self)
        let engine = try await new.open()
        try await new.recover(key)
        try await new.wait("the photos") { await !engine.isRecovering }
        old.clouds.hot.holdUploads { $0.hasPrefix("library/") || $0.hasPrefix("catalog/") }
        try await oldEngine.addToCollection(assetIDs: [old.mac.id("P1012.JPG")], name: "Work of the old Mac")
        let copies = old.clouds.cold.names("catalog/").count
        try await oldEngine.runCatalogBackup()
        try await old.mac.wait("the newer copy") { old.clouds.cold.names("catalog/").count > copies }
        await old.mac.quit()
        old.clouds.hot.holdUploads { $0.hasPrefix("library/") }
        new.clock.advance(days: 0.1)
        try await new.wait("the news") { await !engine.isActiveMac }
        for cloud in old.clouds.all { cloud.holdUploads(nil) }
        return (new, engine)
    }

    private func works(of engine: Engine) throws -> Int { try engine.catalog.search(SearchQuery(text: "Work of the old Mac")).count }

    /// The place with the newer work answered once and is silent again. "Use this Mac again" would load an older library, and the
    /// changes since then would be gone. It changes nothing and names the place.
    func testUseThisMacAgainDoesNotTakeAnOlderLibrary() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        var (new, engine) = try await newerWorkInCloudCopy2(old, key: old.passphrase)
        old.clouds.cold.isDown = true
        let content = try LibraryContent.of(engine.catalog), objects = try old.clouds.hot.objects()
        for _ in 0..<2 {
            do {
                try await engine.takeOverLibrary()
                XCTFail("an older library")
            } catch { XCTAssertEqual(error as? EngineError, .newerWorkOutOfReach(mac: "Old Mac", places: "Cloud copy 2")) }
            let isActive = await engine.isActiveMac
            XCTAssertFalse(isActive)
            let hasNewerWork = await engine.keysStatus().otherMacHasNewerWork
            XCTAssertEqual(hasNewerWork, true)
            XCTAssertEqual(try LibraryContent.of(engine.catalog), content)
            XCTAssertEqual(try old.clouds.hot.objects(), objects)
            // It knows it after a restart too.
            engine = try await new.open()
        }
        // The same copy cannot be read: that is no older library either.
        old.clouds.cold.isDown = false
        old.clouds.cold.refuseDownloads { $0.hasPrefix("catalog/") }
        do {
            try await engine.takeOverLibrary()
            XCTFail("an older library")
        } catch { XCTAssertEqual(try LibraryContent.of(engine.catalog), content) }
        old.clouds.cold.refuseDownloads(nil)
        try await engine.takeOverLibrary()
        try await new.settle()
        let isActive = await engine.isActiveMac
        XCTAssertTrue(isActive)
        XCTAssertEqual(try works(of: engine), 1)
        XCTAssertEqual(try new.names(), OldLibrary.names)
    }

    /// The place with the newer work is lost: after a clear yes, the newest library that can be read comes back. A later copy of the
    /// other Mac in another place needs no question.
    func testUseThisMacAgainGoesOnWithoutTheNewerWork() async throws {
        for isLater in [false, true] {
            // Its backup has no library information yet: what this Mac knows of the newer work survives the first one.
            let old = try OldLibrary(self)
            let (new, engine) = try await newerWorkInCloudCopy2(
                old, key: .both(passphrase: old.keys.passphrase, paperKey: old.keys.recovery))
            let known = try XCTUnwrap(old.clouds.cold.names("catalog/").max())
            let oldEngine = try await old.mac.open()
            try await old.mac.settle()
            await engine.readLibraryInformation()
            old.clouds.cold.isDown = true
            if isLater {
                old.mac.clock.advance(days: 1)
                let copies = old.clouds.hot.names("catalog/").count
                try await oldEngine.runCatalogBackup()
                try await old.mac.wait("a later copy in cloud copy 1") { old.clouds.hot.names("catalog/").count > copies }
            }
            await old.mac.quit()
            if !isLater {
                // Only the older ones are left in cloud copy 1.
                for name in old.clouds.hot.names("catalog/") where name >= known { try old.clouds.hot.remove(name) }
                do {
                    try await engine.takeOverLibrary()
                    XCTFail("an older library")
                } catch { XCTAssertEqual(error as? EngineError, .newerWorkOutOfReach(mac: "Old Mac", places: "Cloud copy 2")) }
            }
            try await engine.takeOverLibrary(withoutNewerWork: !isLater)
            let isActive = await engine.isActiveMac
            XCTAssertTrue(isActive)
            XCTAssertEqual(try works(of: engine), isLater ? 1 : 0)
            XCTAssertTrue(try Set(new.names()).isSuperset(of: OldLibrary.names))
            let message = await engine.recoveryStatus().message
            XCTAssertTrue(message?.contains("Album did not look in Cloud copy 2 when your library came back.") == true, message ?? "nil")
            await new.quit()
        }
    }

    /// A third Mac takes the library meanwhile, with the older state that cloud copy 1 has. What this Mac knows of the newer work stays,
    /// and the sentence names the Mac that did that work.
    func testTheNewerWorkStaysKnownWhenAThirdMacTakesTheLibrary() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let (new, engine) = try await newerWorkInCloudCopy2(old, key: old.passphrase)
        old.clouds.cold.isDown = true
        // It stops before its first copy of the catalog is in the backup.
        old.clouds.hot.holdUploads { $0.hasPrefix("catalog/") }
        let third = try old.newMac(self, name: "Third Mac")
        let thirdEngine = try await third.open()
        try await third.recover(old.passphrase)
        try await third.wait("its claim") { try thirdEngine.catalog.libraryRow()?.mustClaim == false }
        await third.quit()
        await engine.readLibraryInformation()
        let active = await engine.keysStatus()
        XCTAssertEqual(active.activeMac, .init(isThisMac: false, name: "Third Mac"))
        XCTAssertNil(active.otherMacHasNewerWork, "nobody knows that of the third Mac")
        do {
            try await engine.takeOverLibrary()
            XCTFail("an older library")
        } catch { XCTAssertEqual(error as? EngineError, .newerWorkOutOfReach(mac: "Old Mac", places: "Cloud copy 2")) }
        var isActive = await engine.isActiveMac
        XCTAssertFalse(isActive)

        // After a clear yes this Mac has the library, and nothing is left to ask about.
        old.clouds.hot.holdUploads(nil)
        try await engine.takeOverLibrary(withoutNewerWork: true)
        try await new.wait("its claim") { try engine.catalog.libraryRow()?.mustClaim == false }
        await engine.readLibraryInformation()
        isActive = await engine.isActiveMac
        XCTAssertTrue(isActive)
        let state = await engine.libraryState.active
        XCTAssertEqual(state?.macName, "New Mac")
        XCTAssertNil(state?.newerCopy)
        XCTAssertNil(state?.newerCopyPlaces)
    }

    /// "Use this Mac again" asks for no key. The date of the last check of the paper key stays as it was, also when there is none.
    func testUseThisMacAgainChecksNoPaperKey() async throws {
        for wasChecked in [false, true] {
            let old = try OldLibrary(self)
            try await old.update()
            let engine = try await old.mac.open()
            try await old.mac.settle()
            if wasChecked {
                let check = try await engine.checkPaperKey(old.keys.recovery)
                XCTAssertTrue(check.isRight)
            }
            let before = await engine.keysStatus().paperKeyCheckedAt
            XCTAssertEqual(before != nil, wasChecked)
            let new = try old.newMac(self)
            try await new.open()
            try await new.recover(old.passphrase)
            try await new.settle()
            await new.quit()
            await engine.readLibraryInformation()
            old.mac.clock.advance(days: 40)
            try await engine.takeOverLibrary()
            let isActive = await engine.isActiveMac
            XCTAssertTrue(isActive)
            let after = await engine.keysStatus().paperKeyCheckedAt
            XCTAssertEqual(after, before)
        }
    }

    /// The only change on the new Mac takes one photo out of a collection and puts another one in: the numbers are as before.
    func testALateClaimSavesASwapInACollection() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let oldEngine = try await old.mac.open()
        try await oldEngine.addToCollection(assetIDs: [old.mac.id("P1010.JPG"), old.mac.id("P1011.JPG")], name: "Swap")
        try await old.copyCatalog()
        let before = Set(old.clouds.hot.names("library/"))
        for cloud in old.clouds.all { cloud.holdUploads { $0.hasPrefix("library/") && !before.contains($0) } }
        let new = try old.newMac(self)
        let engine = try await new.open()
        try await new.recover(old.passphrase)
        try await new.wait("the photos") { await !engine.isRecovering }
        try await engine.addToCollection(assetIDs: [new.id("P1012.JPG")], name: "Swap")
        try await engine.removeFromCollection(assetIDs: [new.id("P1010.JPG")], name: "Swap", deletingIfEmpty: false)
        try await oldEngine.addToCollection(assetIDs: [old.mac.id("P1012.JPG")], name: "Work of the old Mac")
        try await old.copyCatalog()

        for cloud in old.clouds.all { cloud.holdUploads(nil) }
        try await new.wait("the news") { await !engine.isActiveMac }
        let message = await engine.recoveryStatus().message
        XCTAssertEqual(
            message, "“Old Mac” saved newer work, so this Mac only shows the library now. "
                + "Your changes on this Mac are saved in catalog-before-move.sqlite.")
        let saved = try Catalog.openReadOnly(path: new.appSupport.appendingPathComponent("catalog-before-move.sqlite"))
        XCTAssertEqual(try saved.search(SearchQuery(text: "Swap")).map(\.originalName).sorted(), ["P1011.JPG", "P1012.JPG"])
    }

    /// The user chose an earlier copy on purpose. That is no reason to drop the claim; a place that does not list its copies is
    /// one to wait.
    func testAClaimAfterAnEarlierCopyGoesOut() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        try await old.mac.open()
        try await old.copyCatalog()
        await old.mac.quit()
        let before = Set(old.clouds.hot.names("library/"))
        let new = try old.newMac(self)
        let engine = try await new.open()
        let found = try await engine.findLibrary(key: old.passphrase)
        XCTAssertGreaterThan(found.copies.count, 1)
        for cloud in old.clouds.all { cloud.refuseLists { $0 == "catalog/" } }
        try await engine.recoverLibrary(foundID: found.id, copyID: found.copies[1].id)
        try await new.wait("the photos") { await !engine.isRecovering }
        try await Task.sleep(for: .seconds(1))
        for cloud in old.clouds.all { XCTAssertEqual(Set(cloud.names("library/")), before) }
        let isActive = await engine.isActiveMac
        XCTAssertTrue(isActive)
        for cloud in old.clouds.all { cloud.refuseLists(nil) }
        new.clock.advance(days: 0.1)
        try await new.settle()
        XCTAssertEqual(old.clouds.hot.names("library/").count, before.count + 1)
    }

    // MARK: - Before the first answer

    /// The old Mac was off for a month. Meanwhile the new one brought back a photo that the old one had deleted. When the old one
    /// starts, it removes nothing on its own before it knows who is active; what the user asks for works without a network.
    func testNothingGoesOnItsOwnBeforeAnAnswer() async throws {
        for hasMoved in [true, false] {
            let old = try OldLibrary(self)
            try await old.update()
            var engine = try await old.mac.open()
            let (id, other) = try (old.mac.id("P1012.JPG"), old.mac.id("P1015.JPG"))
            try await engine.deleteAssets(ids: [id, other])
            try await old.mac.copyCatalog()
            await old.mac.quit()
            if hasMoved {
                let new = try old.newMac(self)
                let newEngine = try await new.open()
                try await new.recover(old.passphrase)
                try await new.settle()
                try await newEngine.restoreAssets(ids: [new.id("P1012.JPG"), new.id("P1015.JPG")])
                await new.quit()
            }
            old.mac.clock.advance(days: 31)
            for cloud in old.clouds.all { cloud.isDown = true }
            let slept = Mutex(Duration.zero)
            engine = try await old.mac.open { $0.timeAsleep = { slept.withLock { $0 } } }
            let path = try XCTUnwrap(old.mac.asset("P1012.JPG").localPath)
            await engine.runDailyPurgeIfDue()
            XCTAssertNil(try old.mac.asset("P1012.JPG").purgedAt)
            XCTAssertTrue(FileManager.default.fileExists(atPath: path))
            let result = try await engine.purgeDeleted(ids: [other])
            XCTAssertEqual(result.purged, 1)

            for cloud in old.clouds.all { cloud.isDown = false }
            if hasMoved {
                await engine.readLibraryInformation()
                await engine.runDailyPurgeIfDue()
                XCTAssertNil(try old.mac.asset("P1012.JPG").purgedAt)
                XCTAssertTrue(FileManager.default.fileExists(atPath: path))
            } else {
                // The answer that was missing: now the purge runs, without a second hour of waiting.
                old.mac.clock.advance(days: 0.001)
                try await old.mac.wait("the daily purge", timeout: 20) { try old.mac.asset("P1012.JPG").purgedAt != nil }

                // After a sleep an answer from before it says nothing.
                try await engine.deleteAssets(ids: [old.mac.id("P1011.JPG")])
                old.mac.clock.advance(days: 31)
                for cloud in old.clouds.all { cloud.isDown = true }
                slept.withLock { $0 += .seconds(3600) }
                await engine.runDailyPurgeIfDue()
                XCTAssertNil(try old.mac.asset("P1011.JPG").purgedAt)
            }
        }
    }

    /// The first question got no answer. It is asked again after a minute, and at once when the network is back.
    func testAQuestionWithoutAnAnswerIsAskedAgainSoon() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let new = try old.newMac(self)
        try await new.open()
        try await new.recover(old.passphrase)
        try await new.settle()
        await new.quit()
        for hasNetwork in [true, false] {
            let online = Mutex(hasNetwork)
            for cloud in old.clouds.all { cloud.isDown = true }
            old.mac.forgetTheNews()
            let engine = try await old.mac.open { hooks in
                hooks.policyFactory = { keys in
                    PowerNetworkPolicy(
                        keysPresent: keys,
                        network: { online.withLock { $0 } ? .satisfied(expensive: false, constrained: false) : .unsatisfied },
                        battery: { BatteryState(onBattery: false, level: 1) })
                }
            }
            try await Task.sleep(for: .milliseconds(500))
            for cloud in old.clouds.all { cloud.isDown = false }
            try await Task.sleep(for: .milliseconds(500))
            var isActive = await engine.isActiveMac
            XCTAssertTrue(isActive, "nobody asked yet")
            if hasNetwork { old.mac.clock.advance(days: 61 / 86_400) } else { online.withLock { $0 = true } }
            try await old.mac.wait("the news", timeout: 10) { await !engine.isActiveMac }
            isActive = await engine.isActiveMac
            XCTAssertFalse(isActive)
        }
        XCTAssertEqual((0..<9).map(Engine.pauseAfterNoAnswer), [60, 120, 240, 480, 960, 1920, 3600, 3600, 3600])
    }

    /// The news comes while a purge waits for the uploads: nothing is claimed after it.
    func testAPurgeStopsWhenTheNewsComesMeanwhile() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let new = try old.newMac(self)
        try await new.open()
        try await new.recover(old.passphrase)
        try await new.settle()
        await new.quit()
        old.mac.forgetTheNews()
        let reader = Mutex<Engine?>(nil)
        let engine = try await old.mac.open(start: false) { hooks in
            hooks.beforePurgeClaim = { _ = await reader.withLock { $0 }?.readLibraryInformation() }
        }
        reader.withLock { $0 = engine }
        let id = try old.mac.id("P1012.JPG")
        try await engine.deleteAssets(ids: [id])
        await expectNotActive("New Mac", "purge") { try await engine.purgeDeleted(ids: [id]) }
        XCTAssertNil(try old.mac.asset("P1012.JPG").purgedAt)
        XCTAssertNotNil(try old.mac.asset("P1012.JPG").localPath)
        reader.withLock { $0 = nil }
    }

    /// The library was used with a newer Album, in a format that this one does not know.
    func testANewerFormatStopsTheChanges() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        var information = LibraryInformation(
            number: 7, suffix: "abcd", libraryID: "l", dailyRecipient: old.mac.config.recipients[0],
            recoveryRecipient: old.mac.config.recipients[1], activeMac: .init(id: "m", name: "Newer Mac"), date: Date(), appVersion: "9")
        (information.format, information.requiredFormat) = (2, 2)
        let sealed = try information.sealed(daily: old.daily)
        for cloud in old.clouds.all { try sealed.write(to: cloud.file(information.remoteKey)) }
        let engine = try await old.mac.open(start: false)
        await engine.readLibraryInformation()
        do {
            try await engine.setFavourite(assetIDs: [old.mac.id("P1012.JPG")], isFavourite: true)
            XCTFail("this version cannot change the library")
        } catch { XCTAssertEqual(error as? EngineError, .newerAlbumNeeded) }
    }

    /// Another Mac can be in the middle of an upload: a photo that is only in one place waits for the next look.
    func testAPhotoThatIsHalfThereWaitsForTheNextLook() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        try await old.mac.open()
        try await importWithHeldUploads(["HALF.JPG"], old)
        let name = try RemoteKeys.original(old.mac.asset("HALF.JPG"))
        let new = try old.newMac(self)
        let engine = try await new.open()
        try await new.recover(old.passphrase)
        try await new.settle()
        // Finished uploads are counted: a file that is still being written has a name too.
        func pairs(_ cloud: TestCloud) -> [String] { cloud.uploads.filter { $0.hasPrefix("20") } }
        old.clouds.hot.holdUploads(nil)
        old.mac.clock.advance(days: 0.1)
        try await old.mac.wait("the photo in cloud copy 1") { pairs(old.clouds.hot).count == 2 }
        try await engine.lookForNewPhotos()
        // The look saw the photo, and left it: a listing that failed would show nothing too.
        let unfinished = await engine.libraryState.unfinishedAtLastLook
        XCTAssertEqual(unfinished, [String(name.dropLast(4))])
        XCTAssertEqual(try new.names(), OldLibrary.names)
        old.clouds.cold.holdUploads(nil)
        old.mac.clock.advance(days: 0.1)
        try await old.mac.wait("the photo in cloud copy 2") { pairs(old.clouds.cold).count == 2 }
        try await engine.lookForNewPhotos()
        try await new.settle()
        XCTAssertEqual(try new.names(), (OldLibrary.names + ["HALF.JPG"]).sorted())
        for cloud in old.clouds.all { XCTAssertEqual(pairs(cloud).count, 2, "one pair in \(cloud.id)") }
    }

    /// The old Mac needs more than a day for an upload, so the new Mac takes the photo as it is and makes a pair of its own for
    /// cloud copy 2. The first pair arrives before that one goes out: then it is not stored a second time.
    func testAPairThatArrivesLateIsNotStoredTwice() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        try await old.mac.open()
        try await importWithHeldUploads(["HALF.JPG"], old)
        let first = try String(RemoteKeys.original(old.mac.asset("HALF.JPG")).dropLast(4))
        let new = try old.newMac(self)
        let engine = try await new.open()
        try await new.recover(old.passphrase)
        try await new.settle()
        func pairs(_ cloud: TestCloud) -> [String] { cloud.uploads.filter { $0.hasPrefix("20") }.sorted() }
        old.clouds.hot.holdUploads(nil)
        old.mac.clock.advance(days: 0.1)
        try await old.mac.wait("the photo in cloud copy 1") { pairs(old.clouds.hot).count == 2 }
        old.clouds.cold.holdUploads { $0.hasPrefix("20") }
        for _ in 0..<2 { try await engine.lookForNewPhotos() }
        try await new.wait("a pair of the new Mac for cloud copy 2") {
            try engine.catalog.allJobs().contains { $0.destinationID == "cold" && $0.assetID != nil && $0.isOpen && $0.attempts > 0 }
        }
        old.clouds.cold.holdUploads { $0.hasPrefix("20") && !$0.hasPrefix(first) }
        old.mac.clock.advance(days: 0.1)
        try await old.mac.wait("the first pair in cloud copy 2") { pairs(old.clouds.cold).count == 2 }
        old.clouds.cold.holdUploads(nil)
        new.clock.advance(days: 0.1)
        try await new.settle()
        XCTAssertEqual(try new.names(), (OldLibrary.names + ["HALF.JPG"]).sorted())
        for cloud in old.clouds.all { XCTAssertEqual(pairs(cloud), [first + ".age", first + ".json.age"], cloud.id) }
        let rows = try engine.catalog.jobs(assetID: new.id("HALF.JPG")).filter { $0.status == .verified }
        XCTAssertEqual(rows.count, 4)
        XCTAssertTrue(rows.allSatisfy { $0.remoteKey.hasPrefix(first) })
        let health = await engine.status().health
        XCTAssertEqual(health, .safe)
    }

    /// Both Macs were updated without a network, and each thinks it is the first.
    func testTwoMacsWriteTheFirstInformation() async throws {
        let old = try OldLibrary(self)
        let one = old.mac
        // The second Mac has the same library, set up on its own (its catalog came from the same backup in the old days).
        let two = try old.newMac(self, name: "Second Mac")
        two.config.recipients = one.config.recipients
        try two.vault.storeDailyIdentity(old.daily)
        try FileManager.default.copyItem(at: one.config.wrappedKeyURL, to: two.config.wrappedKeyURL)
        try FileManager.default.copyItem(at: one.config.catalogURL, to: two.config.catalogURL)

        for cloud in old.clouds.all { cloud.holdUploads { $0.hasPrefix("library/") } }
        let first = try await one.open()
        let second = try await two.open()
        try await one.wait("two claims") {
            let claims = try [first, second].map { try $0.catalog.libraryRow()?.claimName }
            return claims.allSatisfy { $0 != nil }
        }
        let claims = try [first, second].map { try XCTUnwrap(try $0.catalog.libraryRow()?.claimName) }
        XCTAssertNotEqual(claims[0], claims[1])
        XCTAssertTrue(claims.allSatisfy { $0.hasPrefix("000001-") }, "\(claims)")
        let ids = try [first, second].map { try XCTUnwrap(try $0.catalog.libraryRow()) }
        for cloud in old.clouds.all { cloud.holdUploads(nil) }
        try await one.wait("both in the clouds") { old.clouds.all.allSatisfy { $0.names("library/").count == 2 } }
        for engine in [first, second] { await engine.tendLibrary() }

        let winner = claims[0] < claims[1] ? 0 : 1
        let isActive = await [first.isActiveMac, second.isActiveMac]
        XCTAssertEqual(isActive, [winner == 0, winner == 1], "the smaller random part counts, on both")
        for engine in [first, second] {
            XCTAssertEqual(try engine.catalog.libraryRow()?.libraryID, ids[winner].libraryID, "one library, one ID")
        }
        XCTAssertEqual(old.clouds.hot.names("library/").count, 2)
    }

    // MARK: - Other hardware

    /// Migration Assistant or Time Machine brought the app folder, the library folder and the keychain to another Mac.
    func testACatalogOnOtherHardwareAsksForAKeyFirst() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let before = try old.clouds.all.map { try $0.objects() }
        let content = try LibraryContent.of(Catalog.openReadOnly(path: old.mac.config.catalogURL))
        old.mac.hardware = "a new machine"
        let engine = try await old.mac.open()
        let status = await engine.status().health
        XCTAssertEqual(status, .attention(Engine.movedMessage))
        var keys = await engine.keysStatus()
        XCTAssertTrue(keys.movedFromAnotherMac)
        XCTAssertFalse(keys.activeMac.isThisMac)
        await expectNotActive("Old Mac", "edit") { try await engine.saveEdit(assetID: old.mac.id("P1010.JPG"), recipe: EditRecipe()) }
        // It sends nothing, whatever time passes.
        old.mac.clock.advance(days: 2)
        await engine.tendLibrary()
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertEqual(try old.clouds.all.map { try $0.objects() }, before)
        // The keychain that came along is no answer.
        do {
            try await engine.takeOverLibrary()
            XCTFail("a key is asked for first")
        } catch { XCTAssertEqual(error as? EngineError, .findAgain) }

        for cloud in old.clouds.all { cloud.forgetLog() }
        _ = try await engine.findLibrary(key: old.paperKey)
        try await engine.takeOverLibrary()
        try await old.mac.settle()
        keys = await engine.keysStatus()
        XCTAssertFalse(keys.movedFromAnotherMac)
        XCTAssertTrue(keys.activeMac.isThisMac)
        assertSame(try LibraryContent.of(engine.catalog), content)
        // With the originals that came along.
        XCTAssertEqual(old.clouds.hot.downloads.filter { $0.hasPrefix("20") }, [])
        try await engine.setFavourite(assetIDs: [old.mac.id("P1012.JPG")], isFavourite: true)

        // The machine it came from still works: it is not active any more.
        let name = try XCTUnwrap(old.clouds.hot.names("library/").last)
        let information = try LibraryInformation.open(Data(contentsOf: old.clouds.hot.file(name)), remoteKey: name, daily: old.daily)
        XCTAssertEqual(information.number, 2)
        XCTAssertNotEqual(information.activeMac.id, try firstMacID(old), "the old hardware keeps its own ID")
    }

    private func firstMacID(_ old: OldLibrary) throws -> String {
        let name = try XCTUnwrap(old.clouds.hot.names("library/").first)
        return try LibraryInformation.open(Data(contentsOf: old.clouds.hot.file(name)), remoteKey: name, daily: old.daily).activeMac.id
    }

    /// Hardware that cannot be read is no other hardware.
    func testUnknownHardwareSaysNothing() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let engine = try await old.mac.open { $0.mac = MacIdentity(hardware: { nil }, name: { "Old Mac" }) }
        let isMoved = await engine.isMovedFromAnotherMac
        XCTAssertFalse(isMoved)
        let isActive = await engine.isActiveMac
        XCTAssertTrue(isActive)
    }

    // MARK: - An older build

    /// What a build from before this design does with a new backup: it knows its own key file and no other name of that kind,
    /// and restores with both keys.
    func testAnOlderBuildReadsANewBackup() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        for cloud in old.clouds.all {
            // The old rule for "a backup with other keys".
            let foreign = cloud.names("keys/").filter {
                $0.hasPrefix("keys/daily-identity-") && $0 != RemoteKeys.dailyIdentity(recipient: old.mac.config.recipients[0])
            }
            XCTAssertEqual(foreign, [])
            // The old restore: the first passphrase file, then a proof with the header of a catalog copy.
            let wrapped = try XCTUnwrap(cloud.names("keys/daily-identity-").first)
            let plain = try Age.decrypt(Data(contentsOf: cloud.file(wrapped)), passphrase: old.keys.passphrase)
            XCTAssertEqual(KeyObjects.identity(in: plain)?.bech32, old.keys.daily)
            let header = try Data(contentsOf: cloud.file(XCTUnwrap(cloud.names("catalog/").last))).prefix(4096)
            XCTAssertTrue(Age.opensHeader(of: header, identities: [try AgeIdentity(bech32: old.keys.recovery)]))
        }
    }
}
