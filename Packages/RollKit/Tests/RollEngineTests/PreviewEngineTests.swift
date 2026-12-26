import Foundation
import ImageIO
@testable import RollCore
@testable import RollEngine
import RollIngest
import XCTest

final class PreviewEngineTests: XCTestCase {
    func testOneCardWithTwentyNineItems() async throws {
        let engine = PreviewEngine()
        let cards = await engine.cards()
        XCTAssertEqual(cards.count, 1)
        let card = try XCTUnwrap(cards.first)
        let items = try await engine.reviewItems(cardID: card.id)
        XCTAssertEqual(items.count, 29)
        XCTAssertEqual(card.newCount + card.alreadyBackedUpCount, 29)
        XCTAssertTrue(items.contains { $0.kind == .video })
        XCTAssertTrue(items.contains { $0.kind == .photo })
    }

    func testThumbnailIsAnImageWithinMaxPixel() async throws {
        let engine = PreviewEngine()
        let item = try await engine.reviewItems(cardID: PreviewEngine.cardID)[0]
        let thumbnail = try await engine.reviewThumbnail(cardID: PreviewEngine.cardID, itemID: item.id, maxPixel: 120)
        let data = try XCTUnwrap(thumbnail)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertEqual(max(image.width, image.height), 120)
    }

    func testUnknownCardThrows() async {
        let engine = PreviewEngine()
        do {
            _ = try await engine.reviewItems(cardID: "nope")
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error as? PreviewEngineError, .unknownCard("nope"))
        }
    }

    func testStartImportEmitsBackupProgressOnATimerAndEndsSafe() async throws {
        let engine = PreviewEngine(tickInterval: .milliseconds(1))
        let events = engine.events()
        let items = try await engine.reviewItems(cardID: PreviewEngine.cardID)
        let decisions = items.enumerated().map { index, item in
            ReviewDecision(itemID: item.id, keep: index != 10, collections: index == 5 ? ["Trip"] : [])
        }
        let kept = items.enumerated().filter { $0.offset != 10 && !$0.element.alreadyBackedUp }.count
        try await engine.startImport(cardID: PreviewEngine.cardID, decisions: decisions)

        var importUpdates = 0
        var backupUpdates: [BackupProgress] = []
        var statuses: [EngineStatus] = []
        for await event in events {
            switch event {
            case .importProgress: importUpdates += 1
            case .backupProgress(let progress): backupUpdates.append(progress)
            case .statusChanged(let status): statuses.append(status)
            case .assetsChanged: break
            case .cardInserted, .cardRemoved, .thumbnailsChanged, .recoveryChanged, .sharesChanged, .spaceChanged: continue
            }
            if case .assetsChanged = event { break }
        }

        // One per file, then the last one (`finished`): nothing is left to cancel.
        XCTAssertEqual(importUpdates, kept + 1)
        XCTAssertGreaterThan(backupUpdates.count, 2)
        let last = try XCTUnwrap(backupUpdates.last)
        XCTAssertEqual(last.cold.done, kept)
        XCTAssertEqual(last.hot.bytesDone, last.hot.bytesTotal)
        XCTAssertTrue(last.files.allSatisfy { $0.local == 1 && $0.hot == 1 && $0.cold == 1 })
        XCTAssertEqual(statuses.first?.health, .backingUp)
        XCTAssertEqual(statuses.last?.health, .safe)

        let cards = await engine.cards()
        let card = try XCTUnwrap(cards.first)
        XCTAssertEqual(card.newCount, 1, "Only the skipped item stays new")
        let clean = try await engine.cleanCard(cardID: card.id, includeOlderBackedUp: false)
        XCTAssertEqual(clean, CleanResult(deleted: kept, refused: 0, skippedNotKept: 1))
    }

    func testItEmptiesItsCard() async throws {
        let engine = PreviewEngine()
        let items = try await engine.reviewItems(cardID: PreviewEngine.cardID)
        let new = items.filter { !$0.alreadyBackedUp }.count
        let before = await engine.importStatus(cardID: PreviewEngine.cardID)
        XCTAssertEqual([before?.onCard, before?.notInAlbum, before?.inAlbumNotSafe], [items.count, new, 0])
        let mark = try XCTUnwrap(before?.notInAlbumMark)
        do {
            _ = try await engine.emptyCard(cardID: PreviewEngine.cardID, notInAlbum: new - 1, mark: mark)
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error as? EngineError, .moreFilesOnlyOnCard(new))
        }
        do {
            _ = try await engine.emptyCard(cardID: PreviewEngine.cardID, notInAlbum: new, mark: mark + 1)
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error as? EngineError, .otherFilesOnlyOnCard)
        }
        let result = try await engine.emptyCard(cardID: PreviewEngine.cardID, notInAlbum: new, mark: mark)
        XCTAssertEqual(result, CleanResult(deleted: items.count, refused: 0, skippedNotKept: 0, deletedNotInAlbum: new))
        let after = await engine.importStatus(cardID: PreviewEngine.cardID)
        XCTAssertEqual(after?.onCard, 0)
    }

    func testSecondImportWhileRunningIsRefused() async throws {
        let engine = PreviewEngine(tickInterval: .seconds(60))
        let decisions = [ReviewDecision(itemID: "item-10", keep: true)]
        try await engine.startImport(cardID: PreviewEngine.cardID, decisions: decisions)
        do {
            try await engine.startImport(cardID: PreviewEngine.cardID, decisions: decisions)
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error as? PreviewEngineError, .importInProgress)
        }
    }

    func testEjectEmitsCardRemoved() async throws {
        let engine = PreviewEngine()
        var iterator = engine.events().makeAsyncIterator()
        try await engine.ejectCard(cardID: PreviewEngine.cardID)
        let event = await iterator.next()
        XCTAssertEqual(event, .cardRemoved(id: PreviewEngine.cardID))
        let cards = await engine.cards()
        XCTAssertTrue(cards.isEmpty)
    }

    func testSavedDestinationCanBeTested() async throws {
        let engine = PreviewEngine()
        try await engine.saveDestination(DestinationSettings(id: "nas", kind: .local, path: "/Volumes/NAS"), secret: nil)
        let result = try await engine.testDestination(id: "nas")
        XCTAssertTrue(result.ok)
        let status = await engine.status()
        XCTAssertTrue(status.destinations.contains { $0.id == "nas" })
        let missing = try await engine.testDestination(id: "missing")
        XCTAssertFalse(missing.ok)
    }
}

/// The sample library that UI work shows.
final class PreviewLibraryTests: XCTestCase {
    /// A sample catalog of the last version (`m2-faces`), with a thumbnail for each photo.
    private func sample() throws -> (catalog: URL, thumbnails: URL) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "preview-sample-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "catalog.sqlite"), thumbnails = folder.appending(path: "thumbs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "OldCatalogs/m2-faces.sqlite")
        try FileManager.default.copyItem(at: old, to: file)
        for n in 1...8 {
            let url = ImportPipeline.thumbnailURL(root: thumbnails, contentHash: String(format: "%064x", n), tier: .medium)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try AIEditsEngineTests.picture(at: url, shade: CGFloat(n) / 10)
        }
        return (file, thumbnails)
    }

    func testTheSampleGetsFavouritesAndTwoAIEditsAndStaysAsItIs() async throws {
        let (file, thumbnails) = try sample()
        let before = try Data(contentsOf: file)
        let made = await PreviewLibrary.forUIWork(environment: [
            "ROLL_DEV_CATALOG": file.path, "ROLL_DEV_THUMBS": thumbnails.path, "ROLL_DEV_BACKUP": "1",
        ])
        let library = try XCTUnwrap(made)
        let engine = PreviewEngine(library: library)
        XCTAssertNotEqual(engine.catalogPath, file)
        let shown = try Catalog.openReadOnly(path: engine.catalogPath)
        XCTAssertTrue(try shown.isUpToDate())
        XCTAssertFalse(try shown.search(SearchQuery(tokens: [.favourites])).isEmpty)
        let edits = try shown.search(SearchQuery()).filter(\.isAIEdit)
        XCTAssertEqual(edits.count, 2)
        let family = try shown.family(of: edits[0].id!)
        XCTAssertEqual(family.count, 3)

        // A new AI edit shows: its row, its thumbnails and its file.
        let answer = file.deletingLastPathComponent().appending(path: "answer.jpg")
        try AIEditsEngineTests.picture(at: answer, shade: 0.95)
        let id = try await engine.addAIEdit(sourceID: family[0].id!, imageFile: answer, prompt: "Fog")
        let added = try XCTUnwrap(try shown.asset(id: id))
        XCTAssertEqual(try shown.family(of: id).last?.aiPrompt, "Fog")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: ImportPipeline.thumbnailURL(root: thumbnails, contentHash: added.contentHash, tier: .medium).path))
        let original = try await engine.originalURL(assetID: id)
        XCTAssertEqual(try Data(contentsOf: original), try Data(contentsOf: answer))

        try await engine.deleteAssets(ids: [id])
        XCTAssertEqual(try shown.family(of: family[0].id!).count, 3)
        try await engine.restoreAssets(ids: [id])
        XCTAssertEqual(try shown.family(of: family[0].id!).count, 4)
        try await engine.setFavourite(assetIDs: [id], isFavourite: true)
        XCTAssertEqual(try shown.asset(id: id)?.isFavourite, true)
        let presets = Array(AlbumPresets.all.prefix(2))
        try await engine.savePresets(presets)
        XCTAssertEqual(Set(try shown.presets()), Set(presets))
        try await engine.deletePresets(ids: presets.map(\.id))
        XCTAssertEqual(try shown.presets(), [])

        XCTAssertEqual(try Data(contentsOf: file), before, "the sample is not changed")
    }

    /// `ROLL_DEV_BACKUP=live`: the photos of the sample go to the clouds one after the other, and then all is safe.
    func testTheBackupOfTheSampleGoesOnAndEnds() async throws {
        let (file, thumbnails) = try sample()
        let library = try PreviewLibrary(copying: file, thumbnails: thumbnails)
        let clouds = ["hot", "cold"]
        try await library.catalog.database.write { try $0.execute(sql: "UPDATE uploadJob SET status = 'verified'") }
        let total = try library.catalog.assetCount()
        try library.letNewestWait(goesOn: true)
        XCTAssertLessThan(try library.catalog.backupOverview(destinationIDs: clouds).inBothClouds, total)

        let engine = PreviewEngine(tickInterval: .milliseconds(5), library: library)
        let first = await engine.status()
        XCTAssertEqual(first.health, .backingUp)
        for _ in 0..<600 {
            if await engine.status().health == .safe { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let last = await engine.status()
        XCTAssertEqual(last.health, .safe)
        XCTAssertEqual(try library.catalog.backupOverview(destinationIDs: clouds).inBothClouds, total)
    }

    func testPeopleChangeInTheSample() async throws {
        let (file, thumbnails) = try sample()
        let made = await PreviewLibrary.forUIWork(environment: [
            "ROLL_DEV_CATALOG": file.path, "ROLL_DEV_THUMBS": thumbnails.path, "ROLL_DEV_MANY_PEOPLE": "100",
        ])
        let engine = PreviewEngine(library: try XCTUnwrap(made))
        let shown = try Catalog.openReadOnly(path: engine.catalogPath)
        let people = try shown.people()
        XCTAssertGreaterThanOrEqual(people.count, 100, "a page full of faces")
        XCTAssertTrue(people.contains { $0.name == nil })
        XCTAssertGreaterThan(Set(people.map(\.count)).count, 2, "some are in many photos, most in a few")
        XCTAssertGreaterThanOrEqual(people.count { $0.coverFaceID != nil }, 100, "with pictures")

        let first = people[0], second = people[1], third = people[2]
        try await engine.setPersonHidden(id: first.id, hidden: true)
        XCTAssertEqual(try shown.hiddenPeople().map(\.id), [first.id])
        try await engine.setPersonHidden(id: first.id, hidden: false)
        XCTAssertTrue(try shown.hiddenPeople().isEmpty)
        try await engine.renamePerson(id: second.id, name: "Somebody new")
        XCTAssertEqual(try shown.people().first { $0.id == second.id }?.name, "Somebody new")
        try await engine.mergePeople([third.id], into: second.id)
        XCTAssertFalse(try shown.people().contains { $0.id == third.id })
    }

    /// The user's own library is never a sample.
    func testARealLibraryIsRefused() throws {
        let home = FileManager.default.homeDirectoryForCurrentUser
        for path in [
            "Library/Application Support/Roll/catalog.sqlite", "Library/Application Support/Roll-dev/x", "pictures/roll library/a",
        ] {
            XCTAssertTrue(PreviewLibrary.isRealLibrary(home.appending(path: path)), path)
        }
        let (file, thumbnails) = try sample()
        XCTAssertFalse(PreviewLibrary.isRealLibrary(file))
        let live = home.appending(path: "Library/Application Support/Roll/thumbs")
        XCTAssertThrowsError(try PreviewLibrary(copying: file, thumbnails: live)) { error in
            XCTAssertEqual(error as? PreviewLibrary.Failure, .notASample(live.path))
        }
        XCTAssertNoThrow(try PreviewLibrary(copying: file, thumbnails: thumbnails))
    }
}

// MARK: - Sharing

extension PreviewEngineTests {
    /// The app's pictures and tests use these states: a storage first, then a test, and a stop that takes a moment.
    func testSharingInThePreview() async throws {
        let engine = PreviewEngine(tickInterval: .milliseconds(5))
        let none = await engine.shareStorage()
        XCTAssertNil(none)
        _ = try await engine.testShareStorage(
            .init(endpoint: "s3.example.test", region: "r", bucket: "shares", accessKeyID: "AK"), secret: "SK")
        let storage = await engine.shareStorage()
        XCTAssertEqual(storage?.isTested, true)
        let share = PreviewEngine.previewShare("Rome", state: .ready, isOpen: true)
        engine.setSharing(storage: storage, shares: [share])
        try await engine.stopShare(id: share.id)
        let stopping = try await engine.shares()
        XCTAssertEqual(stopping.map(\.state), [.stopping])
        for _ in 0..<400 where try await !engine.shares().isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let gone = try await engine.shares()
        XCTAssertEqual(gone, [])
    }
}
