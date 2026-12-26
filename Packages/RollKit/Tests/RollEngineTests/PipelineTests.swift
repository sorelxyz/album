import Foundation
import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import Synchronization
import XCTest

final class PipelineTests: XCTestCase {
    func testImportBacksUpToBothDestinations() async throws {
        let h = try EngineHarness(self)
        let card = try h.makeCard(names: ["P1000001.RW2"])
        let source = card.url.appendingPathComponent("DCIM/100_PANA/P1000001.RW2")
        let sourceHash = try sha256Hex(of: source)
        let engine = try h.makeEngine()

        try await h.importCard(card, into: engine)
        try await h.drain(engine)

        let assets = try engine.catalog.search(SearchQuery())
        XCTAssertEqual(assets.count, 1)
        let asset = try XCTUnwrap(assets.first)
        XCTAssertEqual(asset.contentHash, sourceHash)
        XCTAssertEqual(asset.originalName, "P1000001.RW2")
        XCTAssertTrue(asset.localVerified)
        XCTAssertEqual(asset.remoteID.count, 26)
        let localPath = try XCTUnwrap(asset.localPath)
        XCTAssertTrue(localPath.hasPrefix(h.library.path))
        XCTAssertEqual(try sha256Hex(of: URL(fileURLWithPath: localPath)), sourceHash)
        XCTAssertTrue(try engine.catalog.isFullyBackedUp(assetID: asset.id!, destinationIDs: ["hot", "cold"]))

        // Thumbnails: thumbs/<hash[0..2]>/<hash>-<tier>.jpg
        let thumbs = h.appSupport.appendingPathComponent("thumbs/\(sourceHash.prefix(2))", isDirectory: true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: thumbs.appendingPathComponent("\(sourceHash)-512.jpg").path))

        for destination in [h.hot, h.cold] {
            let files = regularFiles(under: destination)
            let original = try XCTUnwrap(files.first { $0.hasSuffix("/\(asset.remoteID).age") }, "\(files)")
            XCTAssertNotNil(original.wholeMatch(of: /\d{4}\/\d{2}\/[0-9a-z]{26}\.age/), original)
            XCTAssertTrue(files.contains(String(original.dropLast(4)) + ".json.age"), "\(files)")

            let stored = destination.appendingPathComponent(original)
            let plain = h.root.appendingPathComponent("plain-\(UUID().uuidString)")
            try Age.decrypt(file: stored, to: plain, identities: [h.recovery])
            XCTAssertEqual(try sha256Hex(of: plain), sourceHash)
            if let cli = try h.ageCLIDecrypt(stored, identity: h.daily) {
                XCTAssertEqual(try sha256Hex(of: cli), sourceHash)
            }

            let sidecarData = try Data(contentsOf: destination.appendingPathComponent(String(original.dropLast(4)) + ".json.age"))
            let json = try Age.decrypt(sidecarData, identities: [h.daily])
            let sidecar = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
            XCTAssertEqual(sidecar["schema"] as? Int, 1)
            XCTAssertEqual(sidecar["contentHash"] as? String, sourceHash)
            XCTAssertEqual(sidecar["originalName"] as? String, "P1000001.RW2")
            XCTAssertEqual(sidecar["kind"] as? String, "photo")
        }

        XCTAssertEqual(regularFiles(under: h.staging), [], "staging must be empty after every job is verified")
        XCTAssertEqual(regularFiles(under: h.library).filter { $0.contains(".partial") }, [])
        let status = await engine.status()
        XCTAssertEqual(status.health, .safe)
        XCTAssertEqual(status.destinations.map(\.id).sorted(), ["cold", "hot"])
        XCTAssertTrue(status.destinations.allSatisfy { $0.verifiedBytes > asset.byteSize })
        XCTAssertNotNil(status.lastSnapshotAt)
    }

    func testReimportingSameContentCreatesNoDuplicate() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let first = try h.makeCard("first", names: ["P1000001.RW2"])
        try await h.importCard(first, into: engine)
        try await h.drain(engine)
        let assetJobs = try engine.catalog.allJobs().filter { $0.assetID != nil }
        XCTAssertEqual(assetJobs.count, 4)

        // The same card again: known by its quick key.
        try await h.importCard(first, into: engine)
        // The same content under another name (card formatted, numbers reset, second slot).
        let second = try h.makeCard("second", names: ["P1000777.RW2"])
        try await h.importCard(second, into: engine, collections: ["Trip"])
        try await h.drain(engine)

        let assets = try engine.catalog.search(SearchQuery())
        XCTAssertEqual(assets.count, 1)
        XCTAssertEqual(try engine.catalog.allJobs().filter { $0.assetID != nil }, assetJobs)
        XCTAssertEqual(try engine.catalog.collections(assetID: assets[0].id!), ["Trip"])
        // The duplicate local copy was removed; the library holds one original.
        XCTAssertEqual(regularFiles(under: h.library).count, 1, "\(regularFiles(under: h.library))")
        let status = await engine.status()
        XCTAssertEqual(status.health, .safe)
        let summaryCards = await engine.cards()
        let summary = try XCTUnwrap(summaryCards.first { $0.id.contains("second") })
        XCTAssertEqual(summary.newCount, 0)
        XCTAssertEqual(summary.alreadyBackedUpCount, 1)
    }

    func testPipelineSurvivesRestartMidUpload() async throws {
        let h = try EngineHarness(self)
        let card = try h.makeCard(names: ["P1000001.RW2"])
        let failing = try h.makeEngine(destination: { settings, _ in
            LocalFolderDestination(
                id: settings.id, root: URL(fileURLWithPath: settings.path!),
                failAfterBytes: settings.id == "hot" ? 3 << 20 : nil)
        })
        try await h.importCard(card, into: failing)
        let catalog = failing.catalog
        try await h.wait(timeout: 60, "the first hot upload to fail") {
            try catalog.allJobs().contains {
                $0.destinationID == "hot" && $0.role == .original && $0.status == .failed && $0.attempts >= 1
            }
        }
        await failing.stop()
        let interrupted = try XCTUnwrap(catalog.allJobs().first { $0.destinationID == "hot" && $0.role == .original })
        XCTAssertNotNil(interrupted.resumeState, "the resume offset must be saved")
        XCTAssertNotNil(interrupted.nextAttemptAt)
        XCTAssertNotNil(interrupted.lastError)

        // A new engine on the same folders, two hours later (past the back-off).
        let later = try h.makeEngine(clock: { Date().addingTimeInterval(7200) })
        try await h.drain(later)

        let job = try XCTUnwrap(later.catalog.allJobs().first { $0.id == interrupted.id })
        XCTAssertEqual(job.status, .verified)
        let hotObject = h.hot.appendingPathComponent(job.remoteKey)
        let coldObject = h.cold.appendingPathComponent(job.remoteKey)
        XCTAssertEqual(try sha256Hex(of: hotObject), job.sha256Hex)
        XCTAssertEqual(try sha256Hex(of: coldObject), job.sha256Hex)
        XCTAssertEqual(regularFiles(under: h.hot).filter { $0.hasSuffix(".partial") }, [])
        XCTAssertEqual(regularFiles(under: h.staging), [])
    }

    func testSkippedItemsAreNotImported() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let card = try h.makeCard(names: ["P1000001.RW2", "P1000002.RW2"])
        // Make the second file different content so it would be a second asset.
        let second = card.url.appendingPathComponent("DCIM/100_PANA/P1000002.RW2")
        let handle = try FileHandle(forWritingTo: second)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("x".utf8))
        try handle.close()

        try await h.importCard(card, into: engine) { $0.fileName == "P1000001.RW2" }
        try await h.drain(engine)

        let assets = try engine.catalog.search(SearchQuery())
        XCTAssertEqual(assets.map(\.originalName), ["P1000001.RW2"])
        XCTAssertEqual(regularFiles(under: h.library).map { ($0 as NSString).lastPathComponent }, ["P1000001.RW2"])
        let summaryCards = await engine.cards()
        let summary = try XCTUnwrap(summaryCards.first)
        XCTAssertEqual(summary.newCount, 1)
        XCTAssertEqual(summary.alreadyBackedUpCount, 1)
    }

    func testCollectionsFromDecisions() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine, collections: ["Lisbon 2026", " Family "])

        let asset = try XCTUnwrap(engine.catalog.search(SearchQuery()).first)
        XCTAssertEqual(try engine.catalog.collections(assetID: asset.id!), ["Family", "Lisbon 2026"])
    }

    func testImportReportsDiskFull() async throws {
        let h = try EngineHarness(self)
        let card = try h.makeCard(names: ["P1000001.RW2", "P1000002.RW2"])
        let before = try regularFiles(under: card.url).map { try sha256Hex(of: card.url.appendingPathComponent($0)) }
        let engine = try h.makeEngine(copySinkFactory: { _ in DiskFullSink() })

        try await h.importCard(card, into: engine)

        let status = await engine.status()
        guard case .attention(let message) = status.health else {
            return XCTFail("expected attention, got \(status.health)")
        }
        XCTAssertTrue(message.localizedCaseInsensitiveContains("disk"), message)
        XCTAssertEqual(try engine.catalog.search(SearchQuery()), [])
        XCTAssertEqual(regularFiles(under: h.library), [], "no partial or final file may remain")
        let after = try regularFiles(under: card.url).map { try sha256Hex(of: card.url.appendingPathComponent($0)) }
        XCTAssertEqual(after, before, "the card is untouched")
        let summaryCards = await engine.cards()
        let summary = try XCTUnwrap(summaryCards.first)
        XCTAssertEqual(summary.newCount, 2)
    }

    /// The app says "N photos were not copied" from this count, and the user formats the card after it.
    func testAFullDiskCountsOnlyThePhotosThatCameIn() async throws {
        let h = try EngineHarness(self)
        let card = try h.makeDistinctCard(names: (1...5).map { "P100000\($0).RW2" })
        let copies = Mutex(0)
        let engine = try h.makeEngine(copySinkFactory: { handle in
            let number = copies.withLock { count -> Int in
                count += 1
                return count
            }
            return number > 2 ? DiskFullSink() : PlainSink(handle: handle)
        })
        let recorder = ProgressRecorder(engine: engine)

        let id = try await h.importCard(card, into: engine)

        let last = await recorder.last(importID: id)
        let final = try XCTUnwrap(last)
        XCTAssertEqual(final.total, 5)
        XCTAssertEqual(final.copied, 2, "three photos are still on the card, not only the one that failed")
        guard case .attention(let message) = await engine.status().health else { return XCTFail("expected attention") }
        XCTAssertTrue(message.contains("3 of 5 files were not imported"), message)
        let cards = await engine.cards()
        XCTAssertEqual(cards.first?.newCount, 3)
    }

    func testStalePartialFilesAreSweptAtStart() async throws {
        let h = try EngineHarness(self)
        let month = h.library.appendingPathComponent("2026/12", isDirectory: true)
        try FileManager.default.createDirectory(at: month, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: h.staging, withIntermediateDirectories: true)
        let stale = [
            month.appendingPathComponent("P1000001.RW2.1a2b3c4d.partial"),
            h.staging.appendingPathComponent("0123456789abcdefghjkmnpqrs.age.partial"),
        ]
        for url in stale { try Data("x".utf8).write(to: url) }
        let keep = month.appendingPathComponent("P1000009.RW2")
        try Data("keep".utf8).write(to: keep)
        // Files of the user that only have ".partial" in their names are not the copier's temporary files.
        let userFiles = [
            month.appendingPathComponent("x.partial.jpg"),
            month.appendingPathComponent("holiday.partial"),
            month.appendingPathComponent("P1000010.RW2.notahexid.partial"),
            h.library.appendingPathComponent("restored.partial.mov"),
        ]
        for url in userFiles { try Data("mine".utf8).write(to: url) }

        let engine = try h.makeEngine(start: false)
        await engine.start()

        for url in stale { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), url.lastPathComponent) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: keep.path))
        for url in userFiles { XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), url.lastPathComponent) }
    }

    func testStalledDestinationIsCancelledByWatchdog() async throws {
        let h = try EngineHarness(self)
        let card = try h.makeCard(names: ["P1000001.RW2"])
        let engine = try h.makeEngine(
            destination: { settings, _ in
                settings.id == "cold"
                    ? StalledDestination(id: settings.id) as any Destination
                    : LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!))
            },
            watchdog: WatchdogTimings(firstByte: .milliseconds(300), stall: .milliseconds(300), tick: .milliseconds(50)))
        try await h.importCard(card, into: engine)
        let catalog = engine.catalog
        try await h.wait(timeout: 30, "the stalled cold upload to time out") {
            try catalog.allJobs().contains { $0.destinationID == "cold" && $0.status == .failed && $0.attempts >= 1 }
        }
        let job = try XCTUnwrap(catalog.allJobs().first { $0.destinationID == "cold" && $0.status == .failed })
        XCTAssertTrue(job.lastError?.localizedCaseInsensitiveContains("no response") ?? false, job.lastError ?? "")
        XCTAssertGreaterThan(job.nextAttemptAt ?? .distantPast, Date())
        let progress = await engine.backupProgress()
        guard case .destinationError(id: "cold", message: _)? = progress.pause else {
            return XCTFail("expected a cold destination error, got \(String(describing: progress.pause))")
        }
    }

    func testMissingStagingFileNeedsAttention() async throws {
        let h = try EngineHarness(self)
        let card = try h.makeCard(names: ["P1000001.RW2"])
        // Import with no destinations reachable yet: hot's folder is missing, cold is stalled.
        try FileManager.default.removeItem(at: h.hot)
        let engine = try h.makeEngine(
            destination: { settings, _ in
                settings.id == "cold"
                    ? StalledDestination(id: settings.id) as any Destination
                    : LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!))
            })
        try await h.importCard(card, into: engine)
        await engine.stop()
        // Someone deletes the staging folder.
        try FileManager.default.removeItem(at: h.staging)
        try FileManager.default.createDirectory(at: h.hot, withIntermediateDirectories: true)

        let later = try h.makeEngine(clock: { Date().addingTimeInterval(7200) })
        let catalog = later.catalog
        try await h.wait(timeout: 30, "hot jobs to need attention") {
            let hot = try catalog.allJobs().filter { $0.destinationID == "hot" && $0.assetID != nil }
            return hot.count == 2 && hot.allSatisfy { $0.nextAttemptAt == .distantFuture }
        }
        let status = await later.status()
        guard case .attention = status.health else { return XCTFail("expected attention, got \(status.health)") }
    }
}
