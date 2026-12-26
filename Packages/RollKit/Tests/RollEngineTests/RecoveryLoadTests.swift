import Foundation
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import XCTest

/// What comes back when the last catalog copy and the clouds do not agree.
final class RecoveryLoadTests: XCTestCase {
    /// Photos that only their details files know.
    func testPhotosAddedAfterTheLastCopyComeBack() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        try await old.mac.open()
        // The Mac is lost before the copy that follows this import reaches a cloud.
        for cloud in old.clouds.all { cloud.holdUploads { $0.hasPrefix("catalog/") } }
        let files = try TestPictures.files(["NEW1.JPG", "NEW2.JPG"], in: old.clouds.root.appendingPathComponent("drop"))
        try await old.mac.add(files)
        try await old.mac.wait("the photos in both clouds") {
            try ["NEW1.JPG", "NEW2.JPG"].allSatisfy { name in
                try old.mac.engine!.catalog.jobs(assetID: old.mac.id(name)).filter { $0.status == .verified }.count == 4
            }
        }
        let new = try old.mac.asset("NEW1.JPG")
        await old.mac.quit()
        for cloud in old.clouds.all { cloud.holdUploads(nil) }

        let mac = try old.newMac(self)
        let engine = try await mac.open()
        let found = try await engine.findLibrary(key: old.passphrase)
        XCTAssertEqual(found.copies.first?.addedLater, 2)
        try await engine.recoverLibrary(foundID: found.id, copyID: found.copies[0].id)
        XCTAssertEqual(try mac.names(), (OldLibrary.names + ["NEW1.JPG", "NEW2.JPG"]).sorted())
        try await mac.settle()
        let back = try mac.asset("NEW1.JPG")
        XCTAssertEqual(back.contentHash, new.contentHash)
        XCTAssertEqual(back.remoteID, new.remoteID)
        XCTAssertEqual(back.captureDate, new.captureDate)
        XCTAssertEqual(back.timeZoneOffsetSeconds, new.timeZoneOffsetSeconds)
        XCTAssertEqual([back.pixelWidth, back.pixelHeight], [240, 160])
        XCTAssertEqual(try sha256Hex(of: URL(fileURLWithPath: XCTUnwrap(back.localPath))), new.contentHash)
        // Their objects are the same ones: nothing was sent again.
        XCTAssertEqual(old.clouds.hot.names("2025/06/").count, 2 * 10)
    }

    /// The pages of a recovery only read. When the library is back, every place gets the full test, as in the settings.
    func testTheFullTestOfThePlacesFollowsTheRecovery() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let mac = try old.newMac(self)
        let engine = try await mac.open()
        let before = old.clouds.all.map(\.connectionTests)
        let found = try await engine.findLibrary(key: old.passphrase)
        XCTAssertEqual(old.clouds.all.map(\.connectionTests), before, "a search only reads")
        try await engine.recoverLibrary(foundID: found.id, copyID: found.copies[0].id)
        try await mac.wait("the test of both places") {
            zip(old.clouds.all.map(\.connectionTests), before).allSatisfy { $0 > $1 }
        }
    }

    /// A photo that never reached a cloud stays with what the user did to it, and its file completes it: from its card, or
    /// dropped on the window.
    func testAWaitingPhotoComesBackFromItsFile() async throws {
        let raw = try Fixtures.require(Fixtures.rw2)
        let old = try OldLibrary(self)
        try await old.update()
        try await old.mac.open()
        for cloud in old.clouds.all { cloud.holdUploads { $0.hasPrefix("20") } }
        let drop = old.clouds.root.appendingPathComponent("drop")
        let dropped = try TestPictures.files(["Q-DROP.JPG"], in: drop)
        let onCard = drop.appendingPathComponent("P1009001.RW2")
        try FileManager.default.copyItem(at: raw, to: onCard)
        try await old.mac.add(dropped + [onCard])
        let oldEngine = try XCTUnwrap(old.mac.engine)
        var recipe = EditRecipe()
        recipe.light.exposure = -0.4
        let names = ["P1009001.RW2", "Q-DROP.JPG"]
        let oldIDs = try names.map { try old.mac.id($0) }
        for id in oldIDs { try await oldEngine.saveEdit(assetID: id, recipe: recipe) }
        try await oldEngine.addToCollection(assetIDs: oldIDs, name: "Trip")
        try await oldEngine.setFavourite(assetIDs: oldIDs, isFavourite: true)
        try await oldEngine.runCatalogBackup()
        let copy = try XCTUnwrap(try oldEngine.catalog.newestCatalogCopy())
        try await old.mac.wait("the catalog copy") { old.clouds.all.allSatisfy { !$0.names(copy).isEmpty } }
        await old.mac.quit()
        for cloud in old.clouds.all { cloud.holdUploads(nil) }

        let mac = try old.newMac(self)
        let engine = try await mac.open()
        try await mac.recover(old.passphrase)
        try await mac.settle()
        let ids = try names.map { try mac.id($0) }
        var status = await engine.recoveryStatus()
        XCTAssertEqual(status.waiting.map(\.name).sorted(), names)
        XCTAssertEqual(Set(status.waiting.map(\.reason)), [.neverUploaded])
        let health = await engine.status().health
        XCTAssertEqual(health, .attention(Engine.waitingMessage(neverUploaded: 2)))
        XCTAssertEqual(Set(status.waiting.map(\.assetID)), Set(ids))
        for (name, id) in zip(names, ids) {
            XCTAssertNil(try mac.asset(name).localPath)
            // It is in the library all the same, and nobody counts it as safe.
            XCTAssertTrue(try mac.names().contains(name))
            XCTAssertEqual(try engine.catalog.jobs(assetID: id).filter { $0.status == .verified }, [])
        }

        // The card: the review offers the file, as for a new photo.
        let card = old.clouds.root.appendingPathComponent("card", isDirectory: true)
        let folder = card.appendingPathComponent("DCIM/100_PANA", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: onCard, to: folder.appendingPathComponent("P1009001.RW2"))
        await engine.handleMountedForTesting(MountedVolume(url: card, name: "LUMIX", volumeUUID: nil, isRemovable: true))
        let cards = await engine.cards()
        let summary = try XCTUnwrap(cards.first)
        XCTAssertEqual(summary.newCount, 1)
        let items = try await engine.reviewItems(cardID: summary.id)
        XCTAssertEqual(items.map(\.alreadyBackedUp), [false])
        try await engine.startImport(cardID: summary.id, decisions: items.map { ReviewDecision(itemID: $0.id, keep: true) })
        await engine.waitForImport()
        try await mac.add(dropped)
        try await mac.settle()

        for (name, id) in zip(names, ids) {
            XCTAssertEqual(try mac.id(name), id, "the same photo, not a second one")
            XCTAssertEqual(try engine.catalog.edit(assetID: id), recipe)
            XCTAssertEqual(try engine.catalog.collections(assetID: id), ["Trip"])
            XCTAssertTrue(try mac.asset(name).isFavourite)
            XCTAssertNotNil(try mac.asset(name).localPath)
            XCTAssertEqual(try engine.catalog.jobs(assetID: id).filter { $0.status == .verified }.count, 4)
        }
        status = await engine.recoveryStatus()
        XCTAssertEqual(status.waiting, [])
        // The card can be cleaned only now.
        let clean = try await engine.cleanCard(cardID: summary.id, includeOlderBackedUp: true)
        XCTAssertEqual(clean.deleted, 1)
    }

    /// The card of the last trip is still in the camera. It is not cleaned on a guess: only after both clouds were asked.
    func testACardIsCleanedOnlyAfterBothCloudsWereAsked() async throws {
        let raw = try Fixtures.require(Fixtures.rw2)
        let old = try OldLibrary(self)
        let card = old.clouds.root.appendingPathComponent("card", isDirectory: true)
        let folder = card.appendingPathComponent("DCIM/100_PANA", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("P1009001.RW2")
        try FileManager.default.copyItem(at: raw, to: file)
        let volume = MountedVolume(url: card, name: "LUMIX", volumeUUID: nil, isRemovable: true)
        let oldEngine = try await old.mac.open()
        await oldEngine.handleMountedForTesting(volume)
        let oldCards = await oldEngine.cards()
        let oldID = try XCTUnwrap(oldCards.first?.id)
        let items = try await oldEngine.reviewItems(cardID: oldID)
        try await oldEngine.startImport(cardID: oldID, decisions: items.map { ReviewDecision(itemID: $0.id, keep: true) })
        await oldEngine.waitForImport()
        try await old.mac.copyCatalog()
        await old.mac.quit()

        let mac = try old.newMac(self)
        let engine = try await mac.open()
        let found = try await engine.findLibrary(key: old.passphrase)
        old.clouds.cold.isDown = true
        try await engine.recoverLibrary(foundID: found.id, copyID: found.copies[0].id)
        try await mac.wait("the original") { try mac.asset("P1009001.RW2").localPath != nil }
        await engine.handleMountedForTesting(volume)
        let cards = await engine.cards()
        let id = try XCTUnwrap(cards.first?.id)
        let first = try? await engine.cleanCard(cardID: id, includeOlderBackedUp: true)
        XCTAssertEqual(first?.deleted ?? 0, 0, "cloud copy 2 was not asked yet")
        try await mac.wait("the numbers of the card") { await engine.importStatus(cardID: id)?.notInAlbumMark != nil }
        let status = await engine.importStatus(cardID: id)
        let all = try await engine.emptyCard(cardID: id, notInAlbum: 0, mark: XCTUnwrap(status?.notInAlbumMark))
        XCTAssertEqual(all, CleanResult(deleted: 0, refused: 1, skippedNotKept: 0), "it is in Album, so \"delete all\" asks the same")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))

        old.clouds.cold.isDown = false
        await engine.reconcileSoon()
        try await mac.settle()
        try await mac.wait("a library that is safe") { await engine.status().health == .safe }
        let clean = try await engine.cleanCard(cardID: id, includeOlderBackedUp: true)
        XCTAssertEqual(clean.deleted, 1)
    }

    /// Missing in one cloud: it comes back from the other and is sent there again. Missing in both: the photo stays, and
    /// Album says so.
    func testObjectsThatAreMissing() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let (one, both, details) = try (old.asset("P1015.JPG"), old.asset("P1016.JPG"), old.asset("P1017.JPG"))
        try old.clouds.hot.remove(RemoteKeys.original(one))
        for cloud in old.clouds.all { try cloud.remove(RemoteKeys.original(both)) }
        try old.clouds.cold.remove(RemoteKeys.sidecar(details))
        let coldBefore = try old.clouds.cold.objects()

        let mac = try old.newMac(self)
        let engine = try await mac.open()
        try await mac.recover(old.passphrase)
        try await mac.settle()
        XCTAssertEqual(try mac.names(), OldLibrary.names, "no photo disappears")
        XCTAssertNotNil(try mac.asset("P1015.JPG").localPath)
        let status = await engine.recoveryStatus()
        XCTAssertEqual(status.waiting.map(\.name), ["P1016.JPG"])
        XCTAssertEqual(status.waiting.first?.reason, .missing)
        let health = await engine.status().health
        XCTAssertEqual(health, .attention(Engine.missingMessage(1)))

        // Complete pairs in both places again, and nothing was removed or replaced.
        for name in ["P1015.JPG", "P1017.JPG"] {
            let jobs = try engine.catalog.jobs(assetID: mac.id(name)).filter { $0.status == .verified }
            for id in ["hot", "cold"] {
                XCTAssertTrue(StagingStore.hasCompletePair(jobs, destination: id, directory: URL(fileURLWithPath: "/")), "\(name) \(id)")
            }
        }
        let coldNow = try old.clouds.cold.objects()
        for (name, digest) in coldBefore { XCTAssertEqual(coldNow[name], digest, name) }
        for cloud in old.clouds.all { XCTAssertEqual(cloud.deletes, []) }
    }

    /// A photo that waits for its file is never called safe, whatever it waits for.
    func testALibraryWithAWaitingPhotoIsNotSafe() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let photo = try old.asset("P1015.JPG")
        // Only the cold archive has the original of one photo. No file can be read there, but all of them can be checked.
        try old.clouds.hot.remove(RemoteKeys.original(photo))
        let mac = try old.newMac(self)
        mac.config.destinations[1].storageClass = "DEEP_ARCHIVE"
        var engine = try await mac.open()
        try await mac.recover(old.passphrase)
        try await mac.settle()
        try await mac.wait("the original and its details in the archive, checked") {
            try engine.catalog.jobs(assetID: mac.id("P1015.JPG")).filter { $0.destinationID == "cold" && $0.status == .verified }.count == 2
        }
        var status = await engine.status()
        XCTAssertEqual(status.health, .attention(Engine.waitingMessage(archived: 1)))
        let waiting = await engine.recoveryStatus().waiting
        XCTAssertEqual(waiting.map(\.reason), [.archived])
        engine = try await mac.open()
        try await mac.settle()
        status = await engine.status()
        XCTAssertEqual(status.health, .attention(Engine.waitingMessage(archived: 1)), "after a restart too")

        for reason in [RecoveryItem.Reason.neverUploaded, .otherCopy, .missing] {
            var item = try XCTUnwrap(engine.catalog.recoveryItem(assetID: mac.id("P1015.JPG")))
            item.reason = reason
            try engine.catalog.saveRecoveryItem(item)
            let health = await engine.status().health
            guard case .attention(let message) = health else { XCTFail("\(reason): \(health)"); continue }
            XCTAssertTrue(message.hasPrefix("1 photo "), message)
        }
    }

    /// Cloud copy 2 takes every question and answers none. New photos go to cloud copy 1 all the same, and the place that
    /// hangs is asked once, not once for each photo.
    func testNewPhotosDoNotWaitForAPlaceThatHangs() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let mac = try old.newMac(self, places: ["hot"])
        var engine = try await mac.open()
        try await mac.recover(old.passphrase)
        try await mac.settle()
        await mac.quit()
        var config = try mac.savedConfig()
        config.destinations.append(TestMac.place(old.clouds.cold))
        try config.save(to: config.configURL)
        engine = try await mac.open(start: false)
        try engine.catalog.requestPlaceCheck(destinationID: "cold", now: mac.clock.now())
        old.clouds.cold.hangs = true
        await engine.start()
        let names = (1...6).map { "NEW\($0).JPG" }
        try await mac.add(TestPictures.files(names, in: old.clouds.root.appendingPathComponent("drop")))
        try await mac.wait("the photos in cloud copy 1", timeout: 20) {
            try names.allSatisfy { name in
                try engine.catalog.jobs(assetID: mac.id(name)).filter { $0.destinationID == "hot" && $0.status == .verified }.count == 2
            }
        }
        // Its keys for the look through the place and for its first upload, the library information, and the short question of the
        // catalog copy, which does not wait for the long one. None of them comes again with the next photo.
        XCTAssertLessThanOrEqual(old.clouds.cold.hung, 4)
        let status = await engine.status()
        XCTAssertNotEqual(status.health, .safe)
        old.clouds.cold.hangs = false
        try await mac.settle()
        try await mac.wait("a library that is safe") { await engine.status().health == .safe }
        for asset in try engine.catalog.search(SearchQuery()) {
            let pairs = old.clouds.cold.names().filter { $0.contains(asset.remoteID) }.count
            XCTAssertEqual(pairs, names.contains(asset.originalName) ? pairs : 2, asset.originalName)
        }
        XCTAssertEqual(old.clouds.cold.uploads.filter { $0.hasPrefix("20") }.count, 2 * names.count, "only the new photos")
    }

    /// One cloud does not answer during the recovery. When it does again, it gets nothing that it has already.
    func testOneCloudDoesNotAnswer() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let before = try old.clouds.cold.objects()
        old.clouds.cold.isDown = true
        let mac = try old.newMac(self)
        let engine = try await mac.open()
        let found = try await engine.findLibrary(key: old.passphrase)
        XCTAssertTrue(found.copies[0].note?.contains("Cloud copy 2 did not answer.") == true, found.copies[0].note ?? "")
        try await engine.recoverLibrary(foundID: found.id, copyID: found.copies[0].id)
        XCTAssertEqual(try mac.names(), OldLibrary.names)
        try await mac.wait("the originals") { try engine.catalog.search(SearchQuery()).allSatisfy { $0.localPath != nil } }
        // Not known is not missing, and not safe.
        let status = await engine.status()
        XCTAssertEqual(status.health == .safe, false)

        old.clouds.cold.forgetLog()
        old.clouds.cold.isDown = false
        // Album tries again every minute, and here at once.
        await engine.reconcileSoon()
        try await mac.settle()
        try await mac.wait("a library that is safe") { await engine.status().health == .safe }
        let now = try old.clouds.cold.objects()
        for (name, digest) in before { XCTAssertEqual(now[name], digest, name) }
        // This Mac was opened with the passphrase, so it cannot say what is in the copy for the paper key: it adds its own.
        let own = KeyObjects.paperCopy(recipient: try old.daily.recipient.bech32, number: 2)
        XCTAssertEqual(old.clouds.cold.uploads.filter { $0.hasPrefix("20") || $0.hasPrefix("keys/") }, [own], "nothing twice")
    }

    /// A second cloud that is connected a day later, with the backup in it already.
    func testASecondCloudADayLaterGetsNothingTwice() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        // The catalog copies do not know that this photo is in cloud copy 2: only the place itself can say it.
        try await old.mac.open()
        for cloud in old.clouds.all { cloud.holdUploads { $0.hasPrefix("catalog/") } }
        try await old.mac.add(TestPictures.files(["LAST.JPG"], in: old.clouds.root.appendingPathComponent("drop")))
        let last = String(try RemoteKeys.original(old.mac.asset("LAST.JPG")).dropLast(4))
        try await old.mac.wait("the photo in both clouds") { old.clouds.all.allSatisfy { $0.names(last).count == 2 } }
        await old.mac.quit()
        for cloud in old.clouds.all { cloud.holdUploads(nil) }
        let gone = try old.asset("P1012.JPG")
        try old.clouds.cold.remove(RemoteKeys.original(gone))
        let before = try old.clouds.cold.objects()

        let mac = try old.newMac(self, places: ["hot"])
        try await mac.open()
        try await mac.recover(old.paperKey)
        try await mac.wait("the originals") { try mac.engine!.catalog.search(SearchQuery()).allSatisfy { $0.localPath != nil } }
        mac.clock.advance(days: 1)
        let engine = try await mac.open()
        old.clouds.cold.forgetLog()
        try await engine.saveDestination(TestMac.place(old.clouds.cold), secret: nil)
        try await mac.settle()
        try await mac.wait("a library that is safe") { await engine.status().health == .safe }

        XCTAssertEqual(try mac.names(), (OldLibrary.names + ["LAST.JPG"]).sorted())
        let now = try old.clouds.cold.objects()
        for (name, digest) in before { XCTAssertEqual(now[name], digest, name) }
        // Only the photo whose original was missing got a new pair.
        XCTAssertEqual(old.clouds.cold.uploads.filter { $0.hasPrefix("20") }.count, 2, "\(old.clouds.cold.uploads)")
        XCTAssertEqual(old.clouds.cold.uploads.filter { $0.hasPrefix("keys/") }, [])
        for asset in try engine.catalog.allAssets() where asset.purgedAt == nil && asset.deletedAt == nil {
            let jobs = try engine.catalog.jobs(assetID: asset.id!).filter { $0.status == .verified }
            XCTAssertTrue(StagingStore.hasCompletePair(jobs, destination: "cold", directory: URL(fileURLWithPath: "/")), asset.originalName)
        }
    }

    /// Photos of "Set up later", with their edits and collections, join the recovered library. One of them is in both.
    func testPhotosFromBeforeTheKeysAreKept() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let mac = try old.newMac(self)
        let engine = try await mac.open()
        let drop = old.clouds.root.appendingPathComponent("drop", isDirectory: true)
        var files = try TestPictures.files(["LATER1.JPG", "LATER2.JPG"], in: drop)
        let same = drop.appendingPathComponent("P1015 copy.JPG")
        try FileManager.default.copyItem(at: OldLibrary.source.appendingPathComponent("Library/2025/06/P1015.JPG"), to: same)
        files.append(same)
        let purged = try purgedFile(old, in: drop)
        files.append(purged)
        try await mac.add(files)
        var recipe = EditRecipe()
        recipe.light.contrast = 0.3
        for name in ["LATER1.JPG", "P1015 copy.JPG"] {
            try await engine.saveEdit(assetID: mac.id(name), recipe: recipe)
            try await engine.addToCollection(assetIDs: [mac.id(name)], name: "Mine")
        }
        let paths = try Dictionary(uniqueKeysWithValues: engine.catalog.allAssets().map { ($0.originalName, $0.localPath) })
        let hashes = try Dictionary(uniqueKeysWithValues: engine.catalog.allAssets().map { ($0.originalName, $0.contentHash) })

        try await mac.recover(old.passphrase)
        try await mac.settle()
        XCTAssertEqual(try mac.names(), (OldLibrary.names + ["LATER1.JPG", "LATER2.JPG"]).sorted())
        XCTAssertEqual(try engine.catalog.edit(assetID: mac.id("LATER1.JPG")), recipe)
        XCTAssertEqual(try engine.catalog.collections(assetID: mac.id("LATER1.JPG")), ["Mine"])
        // The photo that both have is one photo, with the collections of both and the edit that this Mac made.
        XCTAssertEqual(try engine.catalog.edit(assetID: mac.id("P1015.JPG")), recipe)
        XCTAssertEqual(try engine.catalog.collections(assetID: mac.id("P1015.JPG")), ["Mine"])
        // No file was moved, changed or copied for nothing.
        for name in ["LATER1.JPG", "LATER2.JPG"] { XCTAssertEqual(try mac.asset(name).localPath, paths[name]) }
        XCTAssertEqual(try mac.asset("P1015.JPG").localPath, paths["P1015 copy.JPG"])
        for (name, path) in paths { XCTAssertEqual(try sha256Hex(of: URL(fileURLWithPath: XCTUnwrap(path))), hashes[name], name) }
        // They are in both clouds now.
        try await mac.wait("a library that is safe") { await engine.status().health == .safe }
        XCTAssertEqual(try engine.catalog.jobs(assetID: mac.id("LATER2.JPG")).filter { $0.status == .verified }.count, 4)
        // The catalog from before stays in a file.
        XCTAssertTrue(FileManager.default.fileExists(atPath: mac.appSupport.appendingPathComponent("catalog-before-recovery.sqlite").path))
    }

    /// The content of P1014, which the old library deleted for good. Only its encrypted copy in cloud copy 2 is left.
    private func purgedFile(_ old: OldLibrary, in folder: URL) throws -> URL {
        let asset = try old.asset("P1014.JPG")
        let file = folder.appendingPathComponent("P1014 again.JPG")
        try Age.decrypt(Data(contentsOf: old.clouds.cold.file(RemoteKeys.original(asset))), identities: [old.daily]).write(to: file)
        XCTAssertEqual(try sha256Hex(of: file), asset.contentHash)
        return file
    }

    /// A photo that was deleted for good never comes back by itself: not from the clouds and not from a card.
    func testAPurgeJustBeforeTheLossStays() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        try await old.mac.open()
        let gone = try old.mac.asset("P1016.JPG")
        try await old.mac.engine!.deleteAssets(ids: [XCTUnwrap(gone.id)])
        _ = try await old.mac.engine!.purgeDeleted(ids: [XCTUnwrap(gone.id)])
        // The clouds delete only when one of them knows it: the loss can come at any moment around that.
        try await old.mac.wait("the removal from cloud copy 1") { old.clouds.hot.names(RemoteKeys.original(gone)).isEmpty }
        await old.mac.quit()

        let mac = try old.newMac(self)
        let engine = try await mac.open()
        try await mac.recover(old.passphrase)
        try await mac.settle()
        XCTAssertEqual(try mac.names(), OldLibrary.names.filter { $0 != "P1016.JPG" })
        XCTAssertNotNil(try mac.asset("P1016.JPG").purgedAt)
        let status = await engine.recoveryStatus()
        XCTAssertEqual(status.waiting, [])
        // Its file on a card counts as handled.
        let file = old.clouds.root.appendingPathComponent("P1016.JPG")
        try FileManager.default.copyItem(at: OldLibrary.source.appendingPathComponent("Library/2025/06/P1016.JPG"), to: file)
        try? await mac.add([file])
        XCTAssertEqual(try mac.names(), OldLibrary.names.filter { $0 != "P1016.JPG" })
    }

    /// An old copy with photos that are long in Recently Deleted: their 30 days start again.
    func testRecentlyDeletedStartsAgain() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        old.mac.clock.advance(days: 60)
        let mac = try old.newMac(self)
        try await mac.open()
        try await mac.recover(old.passphrase)
        try await mac.settle()
        let engine = try await mac.open()
        try await mac.settle()
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(try engine.catalog.recentlyDeleted().map(\.originalName), ["P1013.JPG"])
        XCTAssertNil(try mac.asset("P1013.JPG").purgedAt)
        XCTAssertNotNil(try mac.asset("P1013.JPG").localPath)
        XCTAssertEqual(old.clouds.hot.deletes + old.clouds.cold.deletes, [])
        // It can be restored.
        try await engine.restoreAssets(ids: [mac.id("P1013.JPG")])
        XCTAssertTrue(try mac.names().contains("P1013.JPG"))
    }

    /// The photo was encrypted a second time under another name; the content decides.
    func testAPhotoWithTwoNamesInTheCloudsIsOnePhoto() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let asset = try old.asset("P1011.JPG")
        // A pair that no catalog knows, with the content of P1011 (an upload that nobody recorded).
        let twin = RemoteID.make()
        for (from, ending) in [(RemoteKeys.original(asset), ".age"), (RemoteKeys.sidecar(asset), ".json.age")] {
            try FileManager.default.copyItem(at: old.clouds.hot.file(from), to: old.clouds.hot.file("2025/06/\(twin)\(ending)"))
        }
        let mac = try old.newMac(self)
        let engine = try await mac.open()
        let found = try await engine.findLibrary(key: old.passphrase)
        XCTAssertEqual(found.copies[0].addedLater, 0)
        try await mac.recover(old.passphrase)
        try await mac.settle()
        XCTAssertEqual(try mac.names(), OldLibrary.names)
        XCTAssertEqual(old.clouds.hot.uploads.filter { $0.hasPrefix("20") }, [])
    }

    /// The Mac that has the library, and is the active one, gets no older state of it by mistake.
    func testTheLibraryOfTheActiveMacIsNotReplaced() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let engine = try await old.mac.open()
        try await old.mac.settle()
        try await engine.addToCollection(assetIDs: [old.mac.id("P1012.JPG")], name: "Since the last copy")
        let content = try LibraryContent.of(engine.catalog)
        let found = try await engine.findLibrary(key: old.passphrase)
        for copy in found.copies {
            do {
                try await engine.recoverLibrary(foundID: found.id, copyID: copy.id)
                XCTFail("the library of this Mac must stay")
            } catch {
                XCTAssertEqual(error as? EngineError, .keysAlreadySetUp)
            }
        }
        try await engine.takeOverLibrary()
        assertSame(try LibraryContent.of(engine.catalog), content)
        XCTAssertEqual(try old.mac.asset("P1012.JPG").localPath != nil, true)
    }

    /// Album asks which keys belong together before it brings anything in.
    func testAMacWithItsOwnLibraryIsNotReplaced() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let clouds = try TestClouds(self)
        let mac = try TestMac(self, clouds: clouds, name: "Other Mac")
        let engine = try await mac.open()
        let kit = try await engine.setupKeys(passphrase: "another library")
        try await engine.confirmRecoveryKey(recoveryRecipient: kit.recoveryRecipient)
        try await mac.add(TestPictures.files(["MINE.JPG"], in: clouds.root.appendingPathComponent("drop")))
        try await mac.settle()
        // Its places are changed to the ones of the old library.
        for cloud in old.clouds.all {
            for name in cloud.names() {
                let file = clouds[cloud.id].file(name)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: cloud.file(name), to: file)
            }
        }
        let found = try await engine.findLibrary(key: old.passphrase)
        do {
            try await engine.recoverLibrary(foundID: found.id, copyID: found.copies[0].id)
            XCTFail("the library of this Mac must stay")
        } catch {
            XCTAssertEqual(error as? EngineError, .keysAlreadySetUp)
        }
        XCTAssertEqual(try mac.names(), ["MINE.JPG"])
        XCTAssertEqual(try mac.vault.dailyIdentity()?.recipient.bech32, kit.dailyRecipient)
    }
}
