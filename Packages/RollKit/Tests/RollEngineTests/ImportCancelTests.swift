import CoreGraphics
import Foundation
import ImageIO
import RollCore
@testable import RollEngine
import RollIngest
import Synchronization
import UniformTypeIdentifiers
import XCTest

/// Import cancel and drag-in. Cancelling an import stops the copy to this Mac: every file that already became an
/// asset stays and backs up as normal; every file not imported yet gets no asset and no jobs, and stays new on the
/// card. Dropped files and folders import without a review, skip duplicates and unsupported files, and back up
/// like a card import.
final class ImportCancelTests: XCTestCase {
    // MARK: - Cancel a card import

    func testCancelKeepsImportedFilesAndLeavesTheRestNewOnTheCard() async throws {
        let h = try EngineHarness(self)
        let card = try h.makeDistinctCard(names: ["P1000001.RW2", "P1000002.RW2", "P1000003.RW2", "P1000004.RW2"])
        let gate = CopyGate(holdCopy: 2)
        let engine = try h.makeEngine(copySinkFactory: gate.factory)
        await engine.handleMountedForTesting(card)
        let cardIDValue = await engine.cards().first?.id
        let cardID = try XCTUnwrap(cardIDValue)
        let items = try await engine.reviewItems(cardID: cardID)
        let finished = ProgressRecorder(engine: engine)

        try await engine.startImport(cardID: cardID, decisions: items.map { ReviewDecision(itemID: $0.id, keep: true) })
        try await h.wait("the second copy to start") { gate.isHolding }
        try await cancelWhileHeld(engine, importID: cardID, gate: gate, h: h)

        // The first file is in the library with its jobs; the other three are not.
        let assets = try engine.catalog.search(SearchQuery())
        XCTAssertEqual(assets.map(\.originalName), ["P1000001.RW2"])
        let assetID = try XCTUnwrap(assets.first?.id)
        XCTAssertEqual(try engine.catalog.jobs(assetID: assetID).count, 4, "original and sidecar on hot and cold")
        XCTAssertEqual(regularFiles(under: h.library).count, 1, "\(regularFiles(under: h.library))")
        XCTAssertEqual(regularFiles(under: h.library).filter { $0.contains(".partial") }, [])

        // The rest stays new on the card: no card file row, not "already backed up", counted as new.
        let serialValue = await engine.cards().first?.cameraSerial
        let serial = try XCTUnwrap(serialValue)
        let after = try await engine.reviewItems(cardID: cardID)
        XCTAssertEqual(after.filter(\.alreadyBackedUp).map(\.fileName), ["P1000001.RW2"])
        for item in after where item.fileName != "P1000001.RW2" {
            let file = try XCTUnwrap(try CardScanner.scan(CameraCard(volume: card, cameraModel: "DC-S5M2X", cameraSerial: serial))
                .first { $0.relativePath == item.id })
            XCTAssertNil(try engine.catalog.cardFile(cameraSerial: serial, quickKey: file.quickKey), item.fileName)
        }
        let summaryValue = await engine.cards().first
        let summary = try XCTUnwrap(summaryValue)
        XCTAssertEqual(summary.newCount, 3)
        XCTAssertEqual(summary.alreadyBackedUpCount, 1)

        // The card status counts only the imported file; the last progress says the import was cancelled.
        let statusValue = await engine.importStatus(cardID: cardID)
        let status = try XCTUnwrap(statusValue)
        XCTAssertEqual(status.kept, 1)
        let lastValue = await finished.last(importID: cardID)
        let last = try XCTUnwrap(lastValue)
        XCTAssertTrue(last.finished)
        XCTAssertTrue(last.cancelled)
        XCTAssertEqual(last.copied, 1)
        XCTAssertEqual(last.total, 1)

        // A cancel is no failure: the imported file backs up and the health becomes safe.
        try await h.drain(engine)
        XCTAssertTrue(try engine.catalog.isFullyBackedUp(assetID: assetID, destinationIDs: ["hot", "cold"]))
        try await h.wait("health safe") { await engine.status().health == .safe }
        let fullValue = await engine.importStatus(cardID: cardID)
        let full = try XCTUnwrap(fullValue)
        XCTAssertEqual(full.fullyBackedUp, 1)
        XCTAssertTrue(full.everyKeptFileIsSafe)

        // The files left on the card import the next time.
        try await engine.startImport(
            cardID: cardID, decisions: after.filter { !$0.alreadyBackedUp }.map { ReviewDecision(itemID: $0.id, keep: true) })
        await engine.waitForImport()
        XCTAssertEqual(try engine.catalog.search(SearchQuery()).count, 4)
    }

    func testCancelDuringTheFirstFileLeavesEveryFileNew() async throws {
        let h = try EngineHarness(self)
        let card = try h.makeDistinctCard(names: ["P1000001.RW2", "P1000002.RW2"])
        let gate = CopyGate(holdCopy: 1)
        let engine = try h.makeEngine(copySinkFactory: gate.factory)
        await engine.handleMountedForTesting(card)
        let cardIDValue = await engine.cards().first?.id
        let cardID = try XCTUnwrap(cardIDValue)
        let items = try await engine.reviewItems(cardID: cardID)
        let recorder = ProgressRecorder(engine: engine)

        try await engine.startImport(cardID: cardID, decisions: items.map { ReviewDecision(itemID: $0.id, keep: true) })
        try await h.wait("the first copy to start") { gate.isHolding }
        try await cancelWhileHeld(engine, importID: cardID, gate: gate, h: h)

        XCTAssertEqual(try engine.catalog.search(SearchQuery()).count, 0)
        XCTAssertEqual(regularFiles(under: h.library), [])
        let statusValue = await engine.importStatus(cardID: cardID)
        XCTAssertEqual(statusValue?.kept, 0)
        let summaryValue = await engine.cards().first
        XCTAssertEqual(summaryValue?.newCount, 2)
        let lastValue = await recorder.last(importID: cardID)
        let last = try XCTUnwrap(lastValue)
        XCTAssertTrue(last.cancelled)
        XCTAssertEqual(last.copied, 0)
        XCTAssertEqual(last.total, 0)
    }

    func testCancelAfterTheCardWasRemovedKeepsTheImportedFiles() async throws {
        let h = try EngineHarness(self)
        let card = try h.makeDistinctCard(names: ["P1000001.RW2", "P1000002.RW2", "P1000003.RW2"])
        let gate = CopyGate(holdCopy: 2)
        let engine = try h.makeEngine(copySinkFactory: gate.factory)
        await engine.handleMountedForTesting(card)
        let cardIDValue = await engine.cards().first?.id
        let cardID = try XCTUnwrap(cardIDValue)
        let items = try await engine.reviewItems(cardID: cardID)

        try await engine.startImport(cardID: cardID, decisions: items.map { ReviewDecision(itemID: $0.id, keep: true) })
        try await h.wait("the second copy to start") { gate.isHolding }
        // The card leaves while the second file is copied (its files stay readable in this test).
        await engine.handleUnmounted(card.url)
        try await cancelWhileHeld(engine, importID: cardID, gate: gate, h: h)

        XCTAssertEqual(try engine.catalog.search(SearchQuery()).map(\.originalName), ["P1000001.RW2"])
        let statusValue = await engine.importStatus(cardID: cardID)
        XCTAssertEqual(statusValue?.kept, 1, "the imported file still counts for the removed card")
    }

    func testCancelWithNoImportRunningDoesNothing() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        try await engine.cancelImport(importID: "no-such-import")
        let card = try h.makeCard(names: ["P1000001.RW2"])
        let cardID = try await h.importCard(card, into: engine)
        // After the import ended there is nothing to cancel: its file stays.
        try await engine.cancelImport(importID: cardID)
        XCTAssertEqual(try engine.catalog.search(SearchQuery()).count, 1)
    }

    // MARK: - Drag-in

    func testDroppedFilesImportWithoutReviewAndBackUp() async throws {
        let h = try EngineHarness(self)
        // Dropped files are not filtered by camera model: the user chose them.
        h.config.allowedCameraModels = ["SOME-OTHER-CAMERA"]
        let engine = try h.makeEngine()
        let drop = h.root.appendingPathComponent("Drop", isDirectory: true)
        let sub = drop.appendingPathComponent("More", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try h.writeDistinctRW2(to: drop.appendingPathComponent("A.RW2"), tag: 1)
        try writeJPEG(to: sub.appendingPathComponent("b.jpg"))
        let mov = try Fixtures.require(Fixtures.directory.appendingPathComponent("clip_hevc.mov"))
        try FileManager.default.copyItem(at: mov, to: sub.appendingPathComponent("c.mov"))
        try Data("notes".utf8).write(to: drop.appendingPathComponent("notes.txt"))
        let recorder = ProgressRecorder(engine: engine)

        let id = try await engine.startFileImport(urls: [drop])
        await engine.waitForImport()

        let assets = try engine.catalog.search(SearchQuery())
        XCTAssertEqual(Set(assets.map(\.originalName)), ["A.RW2", "b.jpg", "c.mov"])
        XCTAssertEqual(Set(assets.map(\.kind)), [.photo, .video])
        for asset in assets {
            XCTAssertTrue(asset.localVerified)
            XCTAssertTrue(try XCTUnwrap(asset.localPath).hasPrefix(h.library.path))
            XCTAssertEqual(try engine.catalog.jobs(assetID: asset.id!).count, 4, asset.originalName)
        }
        // The dropped originals are not touched.
        XCTAssertTrue(FileManager.default.fileExists(atPath: drop.appendingPathComponent("A.RW2").path))
        let lastValue = await recorder.last(importID: id)
        let last = try XCTUnwrap(lastValue)
        XCTAssertTrue(last.finished)
        XCTAssertFalse(last.cancelled)
        XCTAssertEqual(last.total, 3)
        XCTAssertEqual(last.copied, 3)
        XCTAssertEqual(last.unsupported, 1)
        XCTAssertEqual(last.duplicates, 0)
        let kept8 = await engine.importStatus(cardID: id)?.kept
        XCTAssertEqual(kept8, 3)

        try await h.drain(engine)
        for asset in assets {
            XCTAssertTrue(try engine.catalog.isFullyBackedUp(assetID: asset.id!, destinationIDs: ["hot", "cold"]))
        }
        let statusValue = await engine.importStatus(cardID: id)
        let status = try XCTUnwrap(statusValue)
        XCTAssertTrue(status.everyKeptFileIsSafe)
        XCTAssertEqual(status.deletableNow, 0, "a drop has no card to clean")
    }

    func testDroppedDuplicatesAreSkipped() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let first = h.root.appendingPathComponent("first.RW2")
        try h.writeDistinctRW2(to: first, tag: 1)
        _ = try await engine.startFileImport(urls: [first])
        await engine.waitForImport()
        XCTAssertEqual(try engine.catalog.search(SearchQuery()).count, 1)

        // The same content under another name, a new file, and the same new file twice in one drop.
        let drop = h.root.appendingPathComponent("Again", isDirectory: true)
        try FileManager.default.createDirectory(at: drop, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: first, to: drop.appendingPathComponent("renamed.RW2"))
        try h.writeDistinctRW2(to: drop.appendingPathComponent("new.RW2"), tag: 2)
        try FileManager.default.copyItem(at: drop.appendingPathComponent("new.RW2"), to: drop.appendingPathComponent("new copy.RW2"))
        let recorder = ProgressRecorder(engine: engine)

        let id = try await engine.startFileImport(urls: [drop])
        await engine.waitForImport()

        // One of the two identical new files is imported; the other one is a duplicate.
        let names = Set(try engine.catalog.search(SearchQuery()).map(\.originalName))
        XCTAssertEqual(names.count, 2)
        XCTAssertTrue(names.contains("first.RW2"))
        XCTAssertEqual(regularFiles(under: h.library).count, 2, "\(regularFiles(under: h.library))")
        let lastValue = await recorder.last(importID: id)
        let last = try XCTUnwrap(lastValue)
        XCTAssertEqual(last.duplicates, 2)
        let kept11 = await engine.importStatus(cardID: id)?.kept
        XCTAssertEqual(kept11, 1)
        let health = await engine.status().health
        if case .attention(let message) = health { XCTFail("a duplicate is no failure: \(message)") }
    }

    func testDroppedFileOfADeletedAssetIsSkipped() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let file = h.root.appendingPathComponent("gone.RW2")
        try h.writeDistinctRW2(to: file, tag: 3)
        _ = try await engine.startFileImport(urls: [file])
        await engine.waitForImport()
        let assetID = try XCTUnwrap(try engine.catalog.search(SearchQuery()).first?.id)
        try await engine.deleteAssets(ids: [assetID])

        _ = try await engine.startFileImport(urls: [file])
        await engine.waitForImport()
        XCTAssertEqual(try engine.catalog.search(SearchQuery()).count, 0, "the deleted asset is not brought back")
        XCTAssertEqual(regularFiles(under: h.library).count, 1)
    }

    /// The app says for each file where its photo is: in the library, in Recently Deleted, or deleted for good.
    func testADropCountsDeletedPhotosApart() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine(change: { $0.trashItem = { try FileManager.default.removeItem(at: $0) } })
        let drop = h.root.appendingPathComponent("Drop", isDirectory: true)
        try FileManager.default.createDirectory(at: drop, withIntermediateDirectories: true)
        for tag in 1...4 { try h.writeDistinctRW2(to: drop.appendingPathComponent("P\(tag).RW2"), tag: tag) }
        _ = try await engine.startFileImport(urls: [drop])
        await engine.waitForImport()
        try await h.drain(engine)
        let ids = try Dictionary(uniqueKeysWithValues: engine.catalog.search(SearchQuery()).map { ($0.originalName, try XCTUnwrap($0.id)) })
        let forGood = try [XCTUnwrap(ids["P3.RW2"]), XCTUnwrap(ids["P4.RW2"])]
        try await engine.deleteAssets(ids: forGood + [XCTUnwrap(ids["P2.RW2"])])
        let purged = try await engine.purgeDeleted(ids: forGood)
        XCTAssertEqual(purged.purged, 2)

        let recorder = ProgressRecorder(engine: engine)
        let again = try await engine.startFileImport(urls: [drop])
        await engine.waitForImport()
        let lastValue = await recorder.last(importID: again), last = try XCTUnwrap(lastValue)
        XCTAssertEqual([last.duplicates, last.inRecentlyDeleted, last.deletedForGood], [4, 1, 2])
        XCTAssertEqual(try engine.catalog.search(SearchQuery()).map(\.originalName), ["P1.RW2"], "what is imported does not change")
    }

    func testDropWithNoSupportedFileThrows() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let text = h.root.appendingPathComponent("notes.txt")
        try Data("x".utf8).write(to: text)
        do {
            _ = try await engine.startFileImport(urls: [text])
            XCTFail("expected noSupportedFiles")
        } catch let error as EngineError {
            XCTAssertEqual(error, .noSupportedFiles(1))
            XCTAssertEqual(error.errorDescription, "The dropped file is not a photo or video that Album imports.")
        }
    }

    func testDropOfOnlyUnreadableItemsSaysSo() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let locked = h.root.appendingPathComponent("Locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try h.writeDistinctRW2(to: locked.appendingPathComponent("a.RW2"), tag: 1)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        do {
            _ = try await engine.startFileImport(urls: [locked])
            XCTFail("expected unreadableDrop")
        } catch let error as EngineError {
            XCTAssertEqual(error, .unreadableDrop(1))
            XCTAssertEqual(
                error.errorDescription,
                "Album cannot read 1 of the dropped items. Allow Album in System Settings → Privacy & Security → Files and "
                    + "Folders, or drag them from another folder.")
        }
    }

    func testDropWithSomeUnreadableItemsImportsTheRestAndCountsThem() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let drop = h.root.appendingPathComponent("Drop", isDirectory: true)
        try FileManager.default.createDirectory(at: drop, withIntermediateDirectories: true)
        try h.writeDistinctRW2(to: drop.appendingPathComponent("ok.RW2"), tag: 1)
        let closed = drop.appendingPathComponent("closed.RW2")
        try h.writeDistinctRW2(to: closed, tag: 2)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: closed.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: closed.path) }
        let recorder = ProgressRecorder(engine: engine)

        let id = try await engine.startFileImport(urls: [drop])
        await engine.waitForImport()

        XCTAssertEqual(try engine.catalog.search(SearchQuery()).map(\.originalName), ["ok.RW2"])
        let lastValue = await recorder.last(importID: id)
        XCTAssertEqual(lastValue?.unreadable, 1)
    }

    func testCancelOfADroppedImport() async throws {
        let h = try EngineHarness(self)
        let gate = CopyGate(holdCopy: 2)
        let engine = try h.makeEngine(copySinkFactory: gate.factory)
        let drop = h.root.appendingPathComponent("Drop", isDirectory: true)
        try FileManager.default.createDirectory(at: drop, withIntermediateDirectories: true)
        for tag in 1...3 { try h.writeDistinctRW2(to: drop.appendingPathComponent("F\(tag).RW2"), tag: tag) }
        let recorder = ProgressRecorder(engine: engine)

        let id = try await engine.startFileImport(urls: [drop])
        try await h.wait("the second copy to start") { gate.isHolding }
        // Another import cannot start meanwhile.
        do {
            _ = try await engine.startFileImport(urls: [drop])
            XCTFail("expected importInProgress")
        } catch let error as EngineError {
            XCTAssertEqual(error, .importInProgress)
        }
        try await cancelWhileHeld(engine, importID: id, gate: gate, h: h)

        let assets = try engine.catalog.search(SearchQuery())
        XCTAssertEqual(assets.map(\.originalName), ["F1.RW2"])
        XCTAssertEqual(try engine.catalog.jobs(assetID: assets[0].id!).count, 4)
        XCTAssertEqual(regularFiles(under: h.library).count, 1)
        let kept12 = await engine.importStatus(cardID: id)?.kept
        XCTAssertEqual(kept12, 1)
        let lastValue = await recorder.last(importID: id)
        let last = try XCTUnwrap(lastValue)
        XCTAssertTrue(last.cancelled)
        XCTAssertTrue(last.finished)
        try await h.drain(engine)
        XCTAssertTrue(try engine.catalog.isFullyBackedUp(assetID: assets[0].id!, destinationIDs: ["hot", "cold"]))
    }

    // MARK: - Retry after a failed copy

    /// A copy can fail after its rename; the one retry then finds the file in place. That retry does not stop for a
    /// cancel, so a file that has its name in the library always gets its asset.
    func testTheRetryOfAFailedCopyIgnoresACancel() async throws {
        let h = try EngineHarness(self)
        let card = try h.makeDistinctCard(names: ["P1000001.RW2"])
        let file = try XCTUnwrap(try CardScanner.scan(CameraCard(volume: card, cameraModel: "DC-S5M2X", cameraSerial: "S")).first)
        let catalog = try Catalog.inMemory()
        let cancelled = Mutex(false)
        let attempts = Mutex(0)
        let pipeline = ImportPipeline(
            catalog: catalog, libraryRoot: h.library, thumbsRoot: h.appSupport.appendingPathComponent("thumbs"),
            staging: StagingStore(directory: h.staging, catalog: catalog), clock: Date.init,
            copySinkFactory: { handle in
                let first = attempts.withLock { count -> Bool in
                    count += 1
                    return count == 1
                }
                // The first copy fails, and the user cancels at the same moment.
                return first ? FailingSink(onFail: { cancelled.withLock { $0 = true } }) : PlainSink(handle: handle)
            })

        let outcome = try await pipeline.importItem(
            file, cameraSerial: "S", collections: [], progress: { _ in }, isCancelled: { cancelled.withLock { $0 } })

        guard case .imported = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(attempts.withLock { $0 }, 2)
        XCTAssertEqual(try catalog.search(SearchQuery()).count, 1)
    }

    // MARK: - Preview engine
    // MARK: - A file that this import did not make

    /// The disk of a Mac sees one name in `p1000001.rw2` and `P1000001.RW2`: the original that is there already is no copy
    /// of this import, whether its photo is in the library or in Recently Deleted.
    func testAnImportRemovesOnlyACopyThatItMade() async throws {
        for isDeleted in [false, true] {
            let h = try EngineHarness(self)
            let catalog = try Catalog.inMemory()
            let pipeline = ImportPipeline(
                catalog: catalog, libraryRoot: h.library, thumbsRoot: h.appSupport.appendingPathComponent("thumbs"),
                staging: StagingStore(directory: h.staging, catalog: catalog), clock: Date.init, copySinkFactory: nil)
            func file(_ card: MountedVolume) throws -> CardMediaFile {
                try XCTUnwrap(try CardScanner.scan(CameraCard(volume: card, cameraModel: "DC-S5M2X", cameraSerial: "S")).first)
            }
            let dropped = try file(h.makeCard("first", names: ["p1000001.rw2"]))
            guard case .imported(let id) = try await pipeline.importFile(dropped, progress: { _ in }, isCancelled: { false })
            else { return XCTFail("nothing imported") }
            let path = try XCTUnwrap(try catalog.asset(id: id)?.localPath)
            let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
            if isDeleted { _ = try catalog.markDeleted(ids: [id], now: Date()) }

            let onCard = try file(h.makeCard("second", names: ["P1000001.RW2"]))
            let outcome = try await pipeline.importItem(onCard, cameraSerial: "S", collections: [], progress: { _ in })
            XCTAssertEqual(outcome, .duplicate(id))
            XCTAssertEqual(try? Data(contentsOf: URL(fileURLWithPath: path)), bytes, "the original is gone, deleted: \(isDeleted)")
            XCTAssertEqual(regularFiles(under: h.library).count, 1)

            // A copy with a name of its own goes, as before.
            let other = try file(h.makeCard("third", names: ["P1000777.RW2"]))
            _ = try await pipeline.importItem(other, cameraSerial: "T", collections: [], progress: { _ in })
            XCTAssertEqual(regularFiles(under: h.library).map { $0.lowercased().hasSuffix("p1000001.rw2") }, [true])
        }
    }

    // MARK: - Preview engine

    func testPreviewEngineCancelsAnImportAndBacksUpTheCopiedFiles() async throws {
        let engine = PreviewEngine(tickInterval: .milliseconds(20))
        let items = try await engine.reviewItems(cardID: PreviewEngine.cardID)
        let newItems = items.filter { !$0.alreadyBackedUp }
        try await engine.startImport(
            cardID: PreviewEngine.cardID, decisions: newItems.map { ReviewDecision(itemID: $0.id, keep: true) })
        let deadline = Date().addingTimeInterval(10)
        while await engine.importStatus(cardID: PreviewEngine.cardID)?.localVerified ?? 0 < 2, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await engine.cancelImport(importID: PreviewEngine.cardID)
        let statusValue = await engine.importStatus(cardID: PreviewEngine.cardID)
        let status = try XCTUnwrap(statusValue)
        XCTAssertGreaterThanOrEqual(status.kept, 2)
        XCTAssertLessThan(status.kept, newItems.count, "the files not copied yet are not imported")
        let cardValue = await engine.cards().first
        let card = try XCTUnwrap(cardValue)
        XCTAssertEqual(card.newCount, newItems.count - status.kept)
    }

    func testPreviewEngineImportsDroppedFiles() async throws {
        let engine = PreviewEngine(tickInterval: .milliseconds(5))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("RollDrop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try writeJPEG(to: folder.appendingPathComponent("a.jpg"))
        try Data("x".utf8).write(to: folder.appendingPathComponent("b.txt"))
        let id = try await engine.startFileImport(urls: [folder])
        let deadline = Date().addingTimeInterval(10)
        while await engine.importStatus(cardID: id)?.everyKeptFileIsSafe != true, Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let kept16 = await engine.importStatus(cardID: id)?.kept
        XCTAssertEqual(kept16, 1)
        do {
            _ = try await engine.startFileImport(urls: [folder.appendingPathComponent("b.txt")])
            XCTFail("expected an error")
        } catch {}
    }

    func testImportProgressDecodesWithoutTheNewFields() throws {
        let old = Data(#"{"cardID":"c","copied":1,"total":2,"bytesCopied":3,"bytesTotal":4}"#.utf8)
        let progress = try JSONDecoder().decode(ImportProgress.self, from: old)
        XCTAssertFalse(progress.finished)
        XCTAssertFalse(progress.cancelled)
        XCTAssertEqual(progress.duplicates, 0)
        XCTAssertEqual(progress.unsupported, 0)
        XCTAssertEqual(progress.unreadable, 0)
        var full = progress
        full.unreadable = 4
        full.finished = true
        full.cancelled = true
        full.duplicates = 2
        XCTAssertEqual([full.inRecentlyDeleted, full.deletedForGood], [0, 0])
        full.inRecentlyDeleted = 1
        full.deletedForGood = 1
        full.unsupported = 3
        XCTAssertEqual(try JSONDecoder().decode(ImportProgress.self, from: JSONEncoder().encode(full)), full)
    }

    // MARK: - Helpers

    /// Cancels the import while the gate holds a copy: the cancel is asked first, then the copy may go on (and
    /// stops at its next block).
    private func cancelWhileHeld(_ engine: Engine, importID: String, gate: CopyGate, h: EngineHarness) async throws {
        let cancel = Task { try await engine.cancelImport(importID: importID) }
        try await h.wait("the cancel to be asked") { await engine.importCancelRequestedForTesting() }
        gate.release()
        try await cancel.value
        await engine.waitForImport()
    }

    private func writeJPEG(to url: URL) throws {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.3, green: 0.3, blue: 0.3, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }
}

/// Holds the copy number `holdCopy` (counted from 1) at its first write until `release()`.
final class CopyGate: Sendable {
    private let holdCopy: Int
    private let copies = Mutex(0)
    private let holding = Mutex(false)
    private let released = DispatchSemaphore(value: 0)

    init(holdCopy: Int) { self.holdCopy = holdCopy }

    var isHolding: Bool { holding.withLock { $0 } }

    func release() { released.signal() }

    var factory: @Sendable (FileHandle) -> any RollIngest.FileSink {
        { [self] handle in
            let number = copies.withLock { count -> Int in
                count += 1
                return count
            }
            return GatedSink(handle: handle, gate: number == holdCopy ? self : nil)
        }
    }

    fileprivate func hold() {
        holding.withLock { $0 = true }
        released.wait()
    }
}

/// Writes through the handle; the first write waits for the gate when there is one.
private final class GatedSink: RollIngest.FileSink, @unchecked Sendable {
    let handle: FileHandle
    var gate: CopyGate?

    init(handle: FileHandle, gate: CopyGate?) {
        self.handle = handle
        self.gate = gate
    }

    func write(_ data: UnsafeRawBufferPointer) throws {
        if let gate {
            self.gate = nil
            gate.hold()
        }
        try handle.write(contentsOf: Data(data))
    }
}

/// Collects the engine's `.importProgress` events.
final class ProgressRecorder: Sendable {
    private final class Store: Sendable {
        let events = Mutex<[ImportProgress]>([])
    }

    private let store: Store
    private let task: Task<Void, Never>

    init(engine: Engine) {
        let stream = engine.events()
        let store = Store()
        self.store = store
        task = Task {
            for await event in stream {
                if case .importProgress(let progress) = event { store.events.withLock { $0.append(progress) } }
            }
        }
    }

    deinit { task.cancel() }

    /// The last progress of an import, after its final event arrived (waits up to 5 s for it).
    func last(importID: String) async -> ImportProgress? {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let final = store.events.withLock({ $0.last { $0.cardID == importID && $0.finished } }) { return final }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return store.events.withLock { $0.last { $0.cardID == importID } }
    }
}

extension EngineHarness {
    /// A card folder with copies of the RW2 fixture that each have other content (a different trailer), so every
    /// file becomes its own asset.
    func makeDistinctCard(_ label: String = "card", names: [String]) throws -> MountedVolume {
        let card = root.appendingPathComponent(label, isDirectory: true)
        let dir = card.appendingPathComponent("DCIM/100_PANA", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (index, name) in names.enumerated() {
            try writeDistinctRW2(to: dir.appendingPathComponent(name), tag: index + 1)
        }
        return MountedVolume(url: card, name: "LUMIX", volumeUUID: nil, isRemovable: true)
    }

    /// The RW2 fixture with `tag` appended: the same picture, another SHA-256.
    func writeDistinctRW2(to url: URL, tag: Int) throws {
        let rw2 = try Fixtures.require(Fixtures.rw2)
        try FileManager.default.copyItem(at: rw2, to: url)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("roll-test-\(tag)".utf8))
    }
}

/// Fails its first write with EIO and calls `onFail`.
private struct FailingSink: RollIngest.FileSink {
    var onFail: @Sendable () -> Void
    func write(_ data: UnsafeRawBufferPointer) throws {
        onFail()
        throw POSIXError(.EIO)
    }
}

/// Writes through the handle.
struct PlainSink: RollIngest.FileSink {
    let handle: FileHandle
    func write(_ data: UnsafeRawBufferPointer) throws { try handle.write(contentsOf: Data(data)) }
}
