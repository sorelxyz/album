import Foundation
import RollCore
@testable import RollEngine
import RollIngest
import Synchronization
import XCTest

/// "Delete all from the card": every photo and video goes, also one that is only on the card, but never more of those than
/// the user saw, and never one that is in Album without a checked backup.
final class EmptyCardTests: XCTestCase {
    private func path(_ card: MountedVolume, _ name: String) -> URL {
        card.url.appendingPathComponent("DCIM/100_PANA/\(name)")
    }

    private func names(_ card: MountedVolume) -> [String] {
        regularFiles(under: card.url).map { ($0 as NSString).lastPathComponent }.sorted()
    }

    /// The status of the card; its three numbers about "all" are what the sheet shows.
    /// The mark of the last status that the user read: `counts` keeps it.
    private var mark = 0

    private func counts(_ engine: Engine, _ cardID: String) async -> [Int?] {
        let status = await engine.importStatus(cardID: cardID)
        mark = status?.notInAlbumMark ?? 0
        return [status?.onCard, status?.notInAlbum, status?.inAlbumNotSafe]
    }

    /// The same once the engine knows them: it may have to read files of the card first.
    private func settledCounts(_ h: EngineHarness, _ engine: Engine, _ cardID: String) async throws -> [Int?] {
        try await h.wait(timeout: 30, "the numbers of the card") { await counts(engine, cardID)[0] != nil }
        return await counts(engine, cardID)
    }

    private func mount(_ card: MountedVolume, _ engine: Engine) async -> String {
        await engine.handleMountedForTesting(card)
        return card.cardID
    }

    /// A card with `P1000001.RW2` imported and safe, and the other files as `skips` says: skipped, or never decided.
    private func card(
        _ h: EngineHarness, _ engine: Engine, names: [String], skips: Set<String> = []
    ) async throws -> (card: MountedVolume, id: String) {
        let card = try h.makeDistinctCard(names: names)
        let id = await mount(card, engine)
        let decisions = try await engine.reviewItems(cardID: id).compactMap { item -> ReviewDecision? in
            if skips.contains(item.fileName) { return ReviewDecision(itemID: item.id, keep: false) }
            return item.fileName == "P1000001.RW2" ? ReviewDecision(itemID: item.id, keep: true) : nil
        }
        try await engine.startImport(cardID: id, decisions: decisions)
        await engine.waitForImport()
        try await h.drain(engine)
        // The app shows the number before the user can say yes.
        _ = try await settledCounts(h, engine, id)
        return (card, id)
    }

    private func assertRefused(
        _ engine: Engine, _ cardID: String, notInAlbum: Int, _ expected: EngineError, file: StaticString = #filePath, line: UInt = #line
    ) async {
        do {
            let result = try await engine.emptyCard(cardID: cardID, notInAlbum: notInAlbum, mark: mark)
            XCTFail("must be refused, not \(result)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? EngineError, expected, file: file, line: line)
        }
    }

    // MARK: - What goes

    func testItDeletesSkippedAndNeverImportedFiles() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let (card, id) = try await card(
            h, engine, names: ["P1000001.RW2", "P1000002.RW2", "P1000003.RW2"], skips: ["P1000002.RW2"])
        let before = await counts(engine, id)
        XCTAssertEqual(before, [3, 2, 0])

        let result = try await engine.emptyCard(cardID: id, notInAlbum: 2, mark: mark)

        XCTAssertEqual(result, CleanResult(deleted: 3, refused: 0, skippedNotKept: 0, deletedNotInAlbum: 2))
        XCTAssertTrue(result.cardIsEmpty)
        XCTAssertEqual(names(card), [])
        let after = await counts(engine, id)
        XCTAssertEqual(after, [0, 0, 0])
        let summary = await engine.cards().first
        XCTAssertEqual(summary?.newCount, 0)
        // The library has its photo, and Album knows that the card does not hold it any more.
        let asset = try XCTUnwrap(engine.catalog.search(SearchQuery()).first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(asset.localPath)))
        let cleaned = try await engine.catalog.database.read { db in
            try CardFile.fetchAll(db).filter { $0.cleanedAt != nil }.count
        }
        XCTAssertEqual(cleaned, 1)
    }

    /// A kept file whose import failed or was cancelled is only on the card. Nobody waits for its backup afterwards.
    func testAFileOfACancelledImportCountsAsOnlyOnTheCard() async throws {
        let h = try EngineHarness(self)
        let gate = CopyGate(holdCopy: 2)
        let engine = try h.makeEngine(copySinkFactory: gate.factory)
        let card = try h.makeDistinctCard(names: ["P1000001.RW2", "P1000002.RW2"])
        let id = await mount(card, engine)
        let items = try await engine.reviewItems(cardID: id)
        try await engine.startImport(cardID: id, decisions: items.map { ReviewDecision(itemID: $0.id, keep: true) })
        try await h.wait("the second copy to start") { gate.isHolding }
        let during = await counts(engine, id)
        XCTAssertEqual(during, [nil, nil, nil], "nobody reads the card for a number while an import copies from it")
        let cancel = Task { try await engine.cancelImport(importID: id) }
        try await h.wait("the cancel to be asked") { await engine.importCancelRequestedForTesting() }
        gate.release()
        try await cancel.value
        try await h.drain(engine)

        let after = try await settledCounts(h, engine, id)
        XCTAssertEqual(after, [2, 1, 0])
        await assertRefused(engine, id, notInAlbum: 0, .moreFilesOnlyOnCard(1))
        let result = try await engine.emptyCard(cardID: id, notInAlbum: 1, mark: mark)
        XCTAssertEqual(result, CleanResult(deleted: 2, refused: 0, skippedNotKept: 0, deletedNotInAlbum: 1))
        let status = await engine.importStatus(cardID: id)
        XCTAssertEqual(status?.kept, 1)
        XCTAssertEqual(status?.everyKeptFileIsSafe, true)
    }

    func testAFileDeletedInAlbumCountsAsOnlyOnTheCard() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine(change: { $0.trashItem = { try FileManager.default.removeItem(at: $0) } })
        let card = try h.makeDistinctCard(names: ["P1000001.RW2", "P1000002.RW2", "P1000003.RW2"])
        let id = try await h.importCard(card, into: engine)
        try await h.drain(engine)
        let assets = try engine.catalog.search(SearchQuery()).sorted { $0.originalName < $1.originalName }
        let ids = assets.compactMap(\.id)
        try await engine.deleteAssets(ids: [ids[0], ids[1]])
        _ = try await engine.purgeDeleted(ids: [ids[1]])

        let before = try await settledCounts(h, engine, id)
        XCTAssertEqual(before, [3, 2, 0], "one is in Recently Deleted, one is deleted for good")
        await assertRefused(engine, id, notInAlbum: 1, .moreFilesOnlyOnCard(2))
        XCTAssertEqual(names(card).count, 3)
        let result = try await engine.emptyCard(cardID: id, notInAlbum: 2, mark: mark)
        XCTAssertEqual(result, CleanResult(deleted: 3, refused: 0, skippedNotKept: 0, deletedNotInAlbum: 2))
        XCTAssertEqual(names(card), [])
    }

    // MARK: - What stays

    func testAFileWhoseBackupIsNotCheckedStays() async throws {
        let h = try EngineHarness(self)
        // cold is unreachable: its folder does not exist.
        try FileManager.default.removeItem(at: h.cold)
        let engine = try h.makeEngine()
        let card = try h.makeDistinctCard(names: ["P1000001.RW2", "P1000002.RW2"])
        let id = try await h.importCard(card, into: engine) { $0.fileName == "P1000001.RW2" }
        let catalog = engine.catalog
        try await h.wait(timeout: 60, "hot to verify and cold to fail") {
            let jobs = try catalog.allJobs().filter { $0.assetID != nil }
            return jobs.filter { $0.destinationID == "hot" }.allSatisfy { $0.status == .verified }
                && jobs.contains { $0.destinationID == "cold" && $0.status == .failed }
        }
        let before = try await settledCounts(h, engine, id)
        XCTAssertEqual(before, [2, 1, 1])

        let result = try await engine.emptyCard(cardID: id, notInAlbum: 1, mark: mark)

        XCTAssertEqual(result, CleanResult(deleted: 1, refused: 1, skippedNotKept: 0, deletedNotInAlbum: 1))
        XCTAssertFalse(result.cardIsEmpty)
        XCTAssertEqual(names(card), ["P1000001.RW2"])
        let after = await counts(engine, id)
        XCTAssertEqual(after, [1, 0, 1])
    }

    /// The key of a card file has the serial number of the first photo on the card. Without that photo, the key of a video is
    /// another one, and only its content says that Album has it.
    func testAVideoWhosePhotoIsGoneStays() async throws {
        let h = try EngineHarness(self)
        try FileManager.default.removeItem(at: h.cold)
        let engine = try h.makeEngine()
        let card = try h.makeDistinctCard(names: ["P1000001.RW2"])
        let video = path(card, "P1000002.MP4")
        try FileManager.default.copyItem(at: Fixtures.require(Fixtures.directory.appendingPathComponent("clip_h264.mp4")), to: video)
        let id = try await h.importCard(card, into: engine)
        let before = try await settledCounts(h, engine, id)
        XCTAssertEqual(before, [2, 0, 2])
        await engine.handleUnmounted(card.url)
        try FileManager.default.removeItem(at: path(card, "P1000001.RW2"))
        _ = await mount(card, engine)

        let after = try await settledCounts(h, engine, id)
        XCTAssertEqual(after, [1, 0, 1])
        let result = try await engine.emptyCard(cardID: id, notInAlbum: 0, mark: mark)

        XCTAssertEqual(result, CleanResult(deleted: 0, refused: 1, skippedNotKept: 0))
        XCTAssertEqual(names(card), ["P1000002.MP4"])
    }

    /// A photo that came in by drag-in has no card file in the catalog.
    func testAPhotoThatCameInByDragInStaysUntilItIsSafe() async throws {
        let h = try EngineHarness(self)
        try FileManager.default.removeItem(at: h.cold)
        let engine = try h.makeEngine()
        let card = try h.makeDistinctCard(names: ["P1000001.RW2"])
        _ = try await engine.startFileImport(urls: [path(card, "P1000001.RW2")])
        await engine.waitForImport()
        let id = await mount(card, engine)

        let before = try await settledCounts(h, engine, id)
        XCTAssertEqual(before, [1, 0, 1])
        let result = try await engine.emptyCard(cardID: id, notInAlbum: 0, mark: mark)

        XCTAssertEqual(result, CleanResult(deleted: 0, refused: 1, skippedNotKept: 0))
        XCTAssertEqual(names(card), ["P1000001.RW2"])
    }

    /// With a checked backup in both places it goes, through the same gate as every photo of Album.
    func testAPhotoThatCameInByDragInGoesWhenItIsSafe() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let card = try h.makeDistinctCard(names: ["P1000001.RW2"])
        _ = try await engine.startFileImport(urls: [path(card, "P1000001.RW2")])
        await engine.waitForImport()
        try await h.drain(engine)
        let id = await mount(card, engine)
        let before = try await settledCounts(h, engine, id)
        XCTAssertEqual(before, [1, 0, 0])

        let result = try await engine.emptyCard(cardID: id, notInAlbum: 0, mark: mark)

        XCTAssertEqual(result, CleanResult(deleted: 1, refused: 0, skippedNotKept: 0))
        XCTAssertEqual(names(card), [])
    }

    /// A link on the card leads to photos that are somewhere else.
    func testNothingBehindALinkGoes() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let (card, id) = try await card(h, engine, names: ["P1000001.RW2"])
        let outside = h.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try h.writeDistinctRW2(to: outside.appendingPathComponent("P1000005.RW2"), tag: 5)
        try FileManager.default.createSymbolicLink(
            at: card.url.appendingPathComponent("DCIM/101_PANA"), withDestinationURL: outside)
        await engine.handleUnmounted(card.url)
        _ = await mount(card, engine)

        let before = try await settledCounts(h, engine, id)
        XCTAssertEqual(before, [1, 0, 0])
        let result = try await engine.emptyCard(cardID: id, notInAlbum: 0, mark: mark)

        XCTAssertEqual(regularFiles(under: outside).count, 1)
        XCTAssertEqual(result, CleanResult(deleted: 1, refused: 0, skippedNotKept: 0, otherFiles: 1))
        XCTAssertFalse(result.cardIsEmpty)
    }

    /// "Delete the backed-up files" does not follow a link either.
    func testCleaningDeletesNothingBehindALink() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let outside = h.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try h.writeDistinctRW2(to: outside.appendingPathComponent("P1000005.RW2"), tag: 5)
        let card = try h.makeDistinctCard(names: ["P1000001.RW2"])
        try FileManager.default.createSymbolicLink(
            at: card.url.appendingPathComponent("DCIM/101_PANA"), withDestinationURL: outside)
        let id = try await h.importCard(card, into: engine)
        try await h.drain(engine)
        XCTAssertEqual(try engine.catalog.search(SearchQuery()).count, 2, "the import is as before")

        let result = try await engine.cleanCard(cardID: id, includeOlderBackedUp: true)

        XCTAssertEqual(result, CleanResult(deleted: 1, refused: 1, skippedNotKept: 0, otherFiles: 1))
        XCTAssertEqual(regularFiles(under: outside).count, 1)
    }

    /// After a recovery Album can wait for the file of a photo that no backup has. The review offers it as new, but it is in
    /// Album, and this card has the last copy.
    func testTheLastCopyOfAPhotoThatAlbumWaitsForStays() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let (card, id) = try await card(h, engine, names: ["P1000001.RW2"])
        await engine.stop()
        try await engine.catalog.database.write { db in
            try db.execute(sql: "UPDATE asset SET localPath = NULL, localVerified = 0")
            try db.execute(sql: "UPDATE uploadJob SET status = 'cancelled' WHERE assetID IS NOT NULL")
            try db.execute(sql: "INSERT INTO recoveryItem (assetID, state) SELECT id, 'waiting' FROM asset")
        }
        let summary = await engine.cards().first
        XCTAssertEqual(summary?.newCount, 1)
        let before = await counts(engine, id)
        XCTAssertEqual(before, [1, 0, 1], "its key says so: nothing is read")

        let result = try await engine.emptyCard(cardID: id, notInAlbum: 0, mark: mark)

        XCTAssertEqual(result, CleanResult(deleted: 0, refused: 1, skippedNotKept: 0))
        XCTAssertEqual(names(card), ["P1000001.RW2"])
    }

    /// The catalog says that it is safe, but the file on the card has other content: only a fresh hash sees it.
    func testAFileThatIsNotWhatWasImportedStays() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let (card, id) = try await card(h, engine, names: ["P1000001.RW2", "P1000002.RW2"])
        let handle = try FileHandle(forUpdating: path(card, "P1000001.RW2"))
        try handle.seek(toOffset: 20_000_000)
        let old = try XCTUnwrap(handle.readData(ofLength: 1).first)
        try handle.seek(toOffset: 20_000_000)
        handle.write(Data([old ^ 0xFF]))
        try handle.close()

        let result = try await engine.emptyCard(cardID: id, notInAlbum: 1, mark: mark)

        XCTAssertEqual(result, CleanResult(deleted: 1, refused: 1, skippedNotKept: 0, deletedNotInAlbum: 1))
        XCTAssertEqual(names(card), ["P1000001.RW2"])
    }

    func testOtherFilesStay() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let (card, id) = try await card(h, engine, names: ["P1000001.RW2", "P1000002.RW2"])
        for relative in ["PRIVATE/AVCHD/BDMV/STREAM/00000.MTS", "DCIM/100_PANA/P1000002.XMP"] {
            let url = card.url.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("x".utf8).write(to: url)
        }

        let result = try await engine.emptyCard(cardID: id, notInAlbum: 1, mark: mark)

        XCTAssertEqual(result, CleanResult(deleted: 2, refused: 0, skippedNotKept: 0, otherFiles: 2, deletedNotInAlbum: 1))
        XCTAssertFalse(result.cardIsEmpty)
        XCTAssertEqual(names(card), ["00000.MTS", "P1000002.XMP"])
    }

    /// Locked in the camera: the card refuses the delete.
    func testALockedFileStaysAndIsCounted() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let (card, id) = try await card(h, engine, names: ["P1000001.RW2", "P1000002.RW2", "P1000003.RW2"])
        let locked = path(card, "P1000002.RW2").path
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: locked)
        addTeardownBlock { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: locked) }

        let result = try await engine.emptyCard(cardID: id, notInAlbum: 2, mark: mark)

        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: locked)
        XCTAssertEqual(result, CleanResult(deleted: 2, refused: 0, skippedNotKept: 0, deletedNotInAlbum: 1, notDeleted: 1))
        XCTAssertFalse(result.cardIsEmpty)
        XCTAssertEqual(names(card), ["P1000002.RW2"])
    }

    /// Another card can be at the same place by the time a file goes, or a program can write to this one.
    func testAFileThatCameOrChangedAfterTheCountStays() async throws {
        let h = try EngineHarness(self)
        let folder = h.root.appendingPathComponent("card/DCIM/100_PANA")
        let engine = try h.makeEngine(change: {
            $0.beforeCardDelete = { path in
                guard path.hasSuffix("P1000002.RW2") else { return }
                try? h.writeDistinctRW2(to: folder.appendingPathComponent("P1000009.RW2"), tag: 9)
                let same = folder.appendingPathComponent("P1000003.RW2")
                try? FileManager.default.removeItem(at: same)
                // The same name and the same size.
                try? h.writeDistinctRW2(to: same, tag: 7)
            }
        })
        let (card, id) = try await card(h, engine, names: ["P1000001.RW2", "P1000002.RW2", "P1000003.RW2"])

        let result = try await engine.emptyCard(cardID: id, notInAlbum: 2, mark: mark)

        XCTAssertEqual(result, CleanResult(deleted: 2, refused: 0, skippedNotKept: 0, deletedNotInAlbum: 1, notDeleted: 2))
        XCTAssertFalse(result.cardIsEmpty)
        XCTAssertEqual(names(card), ["P1000003.RW2", "P1000009.RW2"])
        let after = try await settledCounts(h, engine, id)
        XCTAssertEqual(after, [2, 2, 0])
    }

    /// The same between the scan and the look at the content: the content of the new file says nothing about the old one.
    func testAFileThatChangedDuringTheCountStays() async throws {
        let h = try EngineHarness(self)
        let folder = h.root.appendingPathComponent("card/DCIM/100_PANA")
        let replaces = Flag(false)
        let engine = try h.makeEngine(change: {
            $0.willReadCardFile = { path in
                guard replaces.isSet, path.hasSuffix("P1000002.RW2") else { return }
                replaces.set(false)
                let same = folder.appendingPathComponent("P1000003.RW2")
                try? FileManager.default.removeItem(at: same)
                try? h.writeDistinctRW2(to: same, tag: 7)
            }
        })
        let (card, id) = try await card(h, engine, names: ["P1000001.RW2", "P1000002.RW2", "P1000003.RW2"])
        replaces.set(true)

        // Nobody read the new file, so it counts as in Album: the number is not the one that the user read.
        await assertRefused(engine, id, notInAlbum: 2, .otherFilesOnlyOnCard)

        XCTAssertFalse(replaces.isSet)
        XCTAssertEqual(names(card), ["P1000001.RW2", "P1000002.RW2", "P1000003.RW2"])
    }

    /// The user takes a photo out of Recently Deleted while the card is emptied.
    func testAPhotoThatCameBackToAlbumMeanwhileStays() async throws {
        let h = try EngineHarness(self)
        let box = WeakEngine()
        let engine = try h.makeEngine(change: {
            $0.beforeCardDelete = { _ in
                guard let engine = box.engine, let asset = try? engine.catalog.asset(id: 1) else { return }
                try? await engine.restoreAssets(ids: [asset.id ?? 0])
            }
        })
        box.engine = engine
        let (card, id) = try await card(h, engine, names: ["P1000001.RW2"])
        try await engine.deleteAssets(ids: [1])
        let before = try await settledCounts(h, engine, id)
        XCTAssertEqual(before, [1, 1, 0])

        let result = try await engine.emptyCard(cardID: id, notInAlbum: 1, mark: mark)

        XCTAssertEqual(result, CleanResult(deleted: 0, refused: 0, skippedNotKept: 0, notDeleted: 1))
        XCTAssertEqual(names(card), ["P1000001.RW2"])
    }

    // MARK: - When it does nothing

    func testItRefusesWhenMoreFilesAreNotInAlbum() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let (card, id) = try await card(h, engine, names: ["P1000001.RW2", "P1000002.RW2"])
        let seen = await counts(engine, id)
        XCTAssertEqual(seen, [2, 1, 0])
        await assertRefused(engine, id, notInAlbum: 0, .moreFilesOnlyOnCard(1))

        // One more photo after the user saw the number.
        try h.writeDistinctRW2(to: path(card, "P1000003.RW2"), tag: 3)
        await assertRefused(engine, id, notInAlbum: 1, .moreFilesOnlyOnCard(2))

        XCTAssertEqual(names(card), ["P1000001.RW2", "P1000002.RW2", "P1000003.RW2"], "nothing goes, also not the safe one")
        let now = await counts(engine, id)
        XCTAssertEqual(now, [3, 2, 0], "the sheet can show the new number at once: the files are read already")
        let result = try await engine.emptyCard(cardID: id, notInAlbum: 2, mark: mark)
        XCTAssertEqual(result.deleted, 3)
    }

    /// The engine has counted the other card already, but the user still reads the numbers of the first one.
    func testTheYesIsForTheCountThatTheUserRead() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let card = try h.makeDistinctCard(names: ["P1000001.RW2", "P1000002.RW2"])
        let id = await mount(card, engine)
        let seen = try await settledCounts(h, engine, id)
        XCTAssertEqual(seen, [2, 2, 0])
        let read = mark
        await engine.handleUnmounted(card.url)
        for (name, tag) in [("P1000001.RW2", 5), ("P1000002.RW2", 6)] {
            try FileManager.default.removeItem(at: path(card, name))
            try h.writeDistinctRW2(to: path(card, name), tag: tag)
        }
        _ = await mount(card, engine)
        let now = try await settledCounts(h, engine, id)
        XCTAssertEqual(now, seen, "as many files as before")
        let new = mark
        XCTAssertNotEqual(new, read)

        mark = read
        await assertRefused(engine, id, notInAlbum: 2, .otherFilesOnlyOnCard)
        XCTAssertEqual(names(card), ["P1000001.RW2", "P1000002.RW2"])
        // Another number is no yes either, also when it is higher.
        mark = new
        await assertRefused(engine, id, notInAlbum: 3, .otherFilesOnlyOnCard)
        XCTAssertEqual(names(card), ["P1000001.RW2", "P1000002.RW2"])

        let result = try await engine.emptyCard(cardID: id, notInAlbum: 2, mark: new)
        XCTAssertEqual(result.deleted, 2)
    }

    /// Cards without a volume UUID share the id of their place. The user said yes to the photos of the first one.
    func testAnotherCardWithTheSameIDIsRefused() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let card = try h.makeDistinctCard(names: ["P1000001.RW2", "P1000002.RW2"])
        let id = await mount(card, engine)
        let seen = try await settledCounts(h, engine, id)
        XCTAssertEqual(seen, [2, 2, 0])
        await engine.handleUnmounted(card.url)
        for name in names(card) { try FileManager.default.removeItem(at: path(card, name)) }
        for (name, tag) in [("P1000001.RW2", 5), ("P1000002.RW2", 6)] {
            try h.writeDistinctRW2(to: path(card, name), tag: tag)
        }
        _ = await mount(card, engine)

        await assertRefused(engine, id, notInAlbum: 2, .otherFilesOnlyOnCard)

        // After a look at the number of this card.
        let now = try await settledCounts(h, engine, id)
        XCTAssertEqual(now, [2, 2, 0])
        let result = try await engine.emptyCard(cardID: id, notInAlbum: 2, mark: mark)
        XCTAssertEqual(result.deleted, 2)
    }

    // MARK: - Reading the card for the numbers

    /// All photos of one camera can have the same size, so many are read. Each one is read once.
    func testEachFileIsReadOnceForTheNumbers() async throws {
        let h = try EngineHarness(self)
        let reads = Mutex<[String]>([])
        let engine = try h.makeEngine(change: {
            $0.willReadCardFile = { path in reads.withLock { $0.append((path as NSString).lastPathComponent) } }
        })
        let (card, id) = try await card(h, engine, names: ["P1000001.RW2", "P1000002.RW2", "P1000003.RW2"])
        XCTAssertEqual(reads.withLock { $0.sorted() }, ["P1000002.RW2", "P1000003.RW2"], "the key of the first one is enough")

        await engine.handleUnmounted(card.url)
        let out = await counts(engine, id)
        XCTAssertEqual(out, [nil, nil, nil], "not \"0 files\" while the card is out")
        _ = await mount(card, engine)
        let again = try await settledCounts(h, engine, id)
        XCTAssertEqual(again, [3, 2, 0])
        XCTAssertEqual(reads.withLock { $0.count }, 2)

        // Another photo with the same name and size is another file.
        try FileManager.default.removeItem(at: path(card, "P1000003.RW2"))
        try h.writeDistinctRW2(to: path(card, "P1000003.RW2"), tag: 1)
        await engine.handleUnmounted(card.url)
        _ = await mount(card, engine)
        let changed = try await settledCounts(h, engine, id)
        XCTAssertEqual(changed, [3, 1, 0], "it is a second copy of the first one")
        XCTAssertEqual(reads.withLock { $0.count }, 3)
    }

    /// An import does not wait for the reading, and the reading goes on after it.
    func testAnImportGoesBeforeTheReading() async throws {
        let h = try EngineHarness(self)
        let holds = Flag(false), isReading = Flag(false)
        let engine = try h.makeEngine(change: {
            $0.willReadCardFile = { _ in
                isReading.set(true)
                while holds.isSet { usleep(10_000) }
            }
        })
        let first = try h.makeDistinctCard("first", names: ["P1000001.RW2"])
        try await h.importCard(first, into: engine)
        holds.set(true)
        let card = try h.makeDistinctCard(names: ["P1000008.RW2", "P1000009.RW2"])
        let id = await mount(card, engine)
        let unknown = await counts(engine, id)
        XCTAssertEqual(unknown, [nil, nil, nil])
        try await h.wait("the reading") { isReading.isSet }

        try await engine.startImport(
            cardID: id, decisions: [ReviewDecision(itemID: "DCIM/100_PANA/P1000009.RW2", keep: true)])
        try await h.wait("the import to end") { try engine.catalog.search(SearchQuery()).count == 2 }
        holds.set(false)

        let after = try await settledCounts(h, engine, id)
        XCTAssertEqual(after[0], 2)
        XCTAssertEqual(after[1], 0, "P1000008 has the content of the first card")
    }

    /// An open file would make the unmount fail. After a failed eject the card is still here, so the reading begins again.
    func testAStatusDuringAnEjectOpensNoFile() async throws {
        let h = try EngineHarness(self)
        let reads = Mutex<[String]>([])
        let isEjecting = Flag(false), ends = Flag(false)
        let engine = try h.makeEngine(change: {
            $0.willReadCardFile = { path in reads.withLock { $0.append((path as NSString).lastPathComponent) } }
            $0.unmountCard = { _ in
                isEjecting.set(true)
                while !ends.isSet { usleep(10_000) }
                throw CocoaError(.fileLocking)
            }
        })
        let first = try h.makeDistinctCard("first", names: ["P1000001.RW2"])
        try await h.importCard(first, into: engine)
        try await h.drain(engine)
        let card = try h.makeDistinctCard(names: ["P1000008.RW2", "P1000009.RW2"])
        let id = await mount(card, engine)
        XCTAssertEqual(reads.withLock { $0 }, [])

        let eject = Task { try await engine.ejectCard(cardID: id) }
        try await h.wait("the eject") { isEjecting.isSet }
        let during = await counts(engine, id)
        XCTAssertEqual(during, [nil, nil, nil])
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(reads.withLock { $0 }, [], "nobody opens a file while the card goes")
        ends.set(true)
        do {
            try await eject.value
            XCTFail("must fail")
        } catch {
            guard case .ejectFailed = error as? EngineError else { return XCTFail("\(error)") }
        }

        // Nobody has to ask for the status first.
        try await h.wait("the reading") { reads.withLock { $0.sorted() } == ["P1000008.RW2", "P1000009.RW2"] }
        let after = try await settledCounts(h, engine, id)
        XCTAssertEqual(after, [2, 1, 0])
    }

    func testNothingDuringAnImport() async throws {
        let h = try EngineHarness(self)
        let gate = CopyGate(holdCopy: 1)
        let engine = try h.makeEngine(copySinkFactory: gate.factory)
        let card = try h.makeDistinctCard(names: ["P1000001.RW2", "P1000002.RW2"])
        let id = await mount(card, engine)
        let first = try await engine.reviewItems(cardID: id)[0]
        try await engine.startImport(cardID: id, decisions: [ReviewDecision(itemID: first.id, keep: true)])
        try await h.wait("the copy to start") { gate.isHolding }

        await assertRefused(engine, id, notInAlbum: 2, .importInProgress)

        XCTAssertEqual(names(card).count, 2)
        gate.release()
        await engine.waitForImport()
    }

    /// An import that starts while the card is emptied (files dropped on the window): the rest of the card stays.
    func testItStopsWhenAnImportStarts() async throws {
        let h = try EngineHarness(self)
        let gate = CopyGate(holdCopy: 2)
        let dropped = h.root.appendingPathComponent("dropped.RW2")
        try h.writeDistinctRW2(to: dropped, tag: 20)
        let running = Flag(false)
        let box = WeakEngine()
        let engine = try h.makeEngine(copySinkFactory: gate.factory, change: {
            $0.beforeCardDelete = { path in
                guard path.hasSuffix("P1000003.RW2") else { return }
                if (try? await box.engine?.startFileImport(urls: [dropped])) != nil { running.set(true) }
            }
        })
        box.engine = engine
        let (card, id) = try await card(h, engine, names: ["P1000001.RW2", "P1000002.RW2", "P1000003.RW2"])

        let result = try await engine.emptyCard(cardID: id, notInAlbum: 2, mark: mark)

        XCTAssertTrue(running.isSet)
        XCTAssertEqual(result, CleanResult(deleted: 1, refused: 0, skippedNotKept: 0, deletedNotInAlbum: 1, notDeleted: 2))
        XCTAssertEqual(names(card), ["P1000001.RW2", "P1000003.RW2"])
        gate.release()
        await engine.waitForImport()
    }

    /// A card that cannot be read completely gives no true number.
    func testAnUnreadableFolderDeletesNothing() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let (card, id) = try await card(h, engine, names: ["P1000001.RW2", "P1000002.RW2"])
        let folder = card.url.appendingPathComponent("DCIM/101_PANA")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }

        do {
            _ = try await engine.emptyCard(cardID: id, notInAlbum: 5, mark: mark)
            XCTFail("must be refused")
        } catch {}
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        XCTAssertEqual(names(card), ["P1000001.RW2", "P1000002.RW2"])
        await assertRefused(engine, "no-such-card", notInAlbum: 5, .unknownCard("no-such-card"))
    }

    // MARK: - The answer of the engine

    func testAnOldEngineSaysNothingAboutAllFiles() throws {
        let old = Data(#"{"kept":3,"localVerified":3,"fullyBackedUp":3,"deletableNow":3,"olderBackedUp":0}"#.utf8)
        let status = try JSONDecoder().decode(CardImportStatus.self, from: old)
        XCTAssertNil(status.onCard)
        XCTAssertNil(status.notInAlbum)
        XCTAssertNil(status.inAlbumNotSafe)
        XCTAssertNil(status.notInAlbumMark)
    }

    func testTheRefusalSaysHowMany() {
        XCTAssertEqual(
            EngineError.moreFilesOnlyOnCard(14).localizedDescription,
            "14 photos on the card are not in Album now. Look at the number again.")
        XCTAssertEqual(
            EngineError.moreFilesOnlyOnCard(1).localizedDescription,
            "1 photo on the card is not in Album now. Look at the number again.")
        XCTAssertEqual(
            EngineError.otherFilesOnlyOnCard.localizedDescription, "The photos on the card changed. Look at the number again.")
    }
}

/// The engine for a hook that is made before it.
private final class WeakEngine: @unchecked Sendable {
    weak var engine: Engine?
}
