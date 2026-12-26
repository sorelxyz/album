import Foundation
@testable import RollCore
@testable import RollEngine
import RollIngest
@testable import RollSync
import Synchronization
import XCTest

/// Review fix round 1 of Task 1: restore during a purge, a destination move, and uploads that may have finished.
extension DeleteTests {
    // MARK: - Restore during the purge

    func testRestoreDuringPurgeKeepsTheAsset() async throws {
        let h = try EngineHarness(self)
        let clock = TestClock()
        let trash = TrashRecorder(folder: h.root.appendingPathComponent("Trash", isDirectory: true))
        let box = EngineBox()
        let engine = try makeEngine(h, clock: clock.now, trash: trash, beforePurgeClaim: {
            // The purge waits for the workers here; the user restores meanwhile.
            guard let engine = box.engine, let ids = box.ids else { return }
            try? await engine.restoreAssets(ids: ids)
        })
        box.engine = engine
        let card = try makeCard(h, names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        try await h.drain(engine)
        let catalog = engine.catalog
        let asset = try XCTUnwrap(try catalog.search(SearchQuery()).first)
        let id = try XCTUnwrap(asset.id)
        let keys = Set(try catalog.jobs(assetID: id).map(\.remoteKey))

        try await engine.deleteAssets(ids: [id])
        clock.advance(by: 30 * 86_400 + 1)
        box.ids = [id]
        let result = try await engine.purgeDeleted(ids: nil)

        XCTAssertEqual(result.purged, 0)
        XCTAssertTrue(trash.calls.isEmpty, "a restored photo never goes to the Trash")
        XCTAssertTrue(try catalog.remoteDeletions().isEmpty)
        for key in keys {
            XCTAssertTrue(FileManager.default.fileExists(atPath: h.hot.appendingPathComponent(key).path), "hot \(key)")
        }
        let after = try XCTUnwrap(try catalog.asset(id: id))
        XCTAssertNil(after.deletedAt)
        XCTAssertNil(after.purgedAt)
        XCTAssertEqual(after.localPath, asset.localPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(asset.localPath)))
        XCTAssertTrue(try catalog.jobs(assetID: id).allSatisfy { $0.status == .verified })
        XCTAssertEqual(try catalog.search(SearchQuery()).compactMap(\.id), [id])
    }

    func testAPurgedAssetCannotBeRestored() async throws {
        let h = try EngineHarness(self)
        let trash = TrashRecorder(folder: h.root.appendingPathComponent("Trash", isDirectory: true))
        let engine = try makeEngine(h, trash: trash)
        let card = try makeCard(h, names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        try await h.drain(engine)
        let catalog = engine.catalog
        let id = try XCTUnwrap(try catalog.search(SearchQuery()).first?.id)
        try await engine.deleteAssets(ids: [id])
        let purgeResult = try await engine.purgeDeleted(ids: [id])
        XCTAssertEqual(purgeResult.purged, 1)
        try await engine.restoreAssets(ids: [id])
        XCTAssertNotNil(try catalog.asset(id: id)?.purgedAt)
        XCTAssertTrue(try catalog.search(SearchQuery()).isEmpty)
    }

    // MARK: - A destination moves

    func testDestinationMoveDoesNotReuploadDeletedOrPurgedAssets() async throws {
        let h = try EngineHarness(self)
        let trash = TrashRecorder(folder: h.root.appendingPathComponent("Trash", isDirectory: true))
        let engine = try makeEngine(h, trash: trash)
        let card = try makeCard(h, names: ["P1000001.RW2", "P1000002.RW2", "P1000003.RW2"])
        try await h.importCard(card, into: engine)
        try await h.drain(engine)
        let catalog = engine.catalog
        let assets = try catalog.search(SearchQuery())
        func id(_ name: String) throws -> Int64 { try XCTUnwrap(assets.first { $0.originalName == name }?.id) }
        let kept = try id("P1000001.RW2")
        let deleted = try id("P1000002.RW2")
        let purged = try id("P1000003.RW2")
        try await engine.deleteAssets(ids: [deleted, purged])
        let purgeResult = try await engine.purgeDeleted(ids: [purged])
        XCTAssertEqual(purgeResult.purged, 1)
        try await h.waitForRemoval(engine)

        // Cloud copy 1 moves to another folder.
        let moved = h.root.appendingPathComponent("hot-moved", isDirectory: true)
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        try await engine.saveDestination(DestinationSettings(id: "hot", kind: .local, path: moved.path), secret: nil)

        func hotJobs(_ assetID: Int64) throws -> [UploadJob] {
            try catalog.jobs(assetID: assetID).filter { $0.destinationID == "hot" }
        }
        XCTAssertEqual(Set(try hotJobs(deleted).map(\.status)), [.cancelled], "a deleted file waits, it is not uploaded")
        XCTAssertEqual(Set(try hotJobs(purged).map(\.status)), [.retired], "a purged file is never uploaded again")
        let due = try catalog.dueJobs(destinationID: "hot", now: .distantFuture, limit: .max)
        XCTAssertFalse(due.contains { $0.assetID == deleted || $0.assetID == purged })
        // The purged file's hot copy is deleted again at the new place (a missing object is success).
        let hotRows = try catalog.remoteDeletions().filter { $0.destinationID == "hot" }
        XCTAssertEqual(Set(hotRows.map(\.status)), [.pending])

        try await h.drain(engine)
        try await h.wait(timeout: 60, "the kept file to be verified at the new place") {
            try catalog.isFullyBackedUp(assetID: kept, destinationIDs: ["hot", "cold"])
        }
        let movedFiles = regularFiles(under: moved)
        for job in try catalog.jobs(assetID: deleted) + catalog.jobs(assetID: purged) {
            XCTAssertFalse(movedFiles.contains(job.remoteKey), "\(job.remoteKey) was uploaded to the new place")
        }
        XCTAssertEqual(Set(try hotJobs(deleted).map(\.status)), [.cancelled])
        _ = try await engine.purgeDeleted(ids: nil)
        try await h.waitForRemoval(engine)

        // Restored, the deleted file goes to the new place.
        try await engine.restoreAssets(ids: [deleted])
        try await h.wait(timeout: 60, "the restored file to be verified at the new place") {
            try catalog.isFullyBackedUp(assetID: deleted, destinationIDs: ["hot", "cold"])
        }
    }

    // MARK: - An upload that may have finished

    func testMayHaveReachedCountsInterruptedUploadsOnBothTiers() {
        func job(_ status: UploadStatus, attempts: Int = 0, resume: Data? = nil, lastError: String? = nil) -> UploadJob {
            UploadJob(
                assetID: 1, role: .original, destinationID: "cold", remoteKey: "2026/12/a.age", localFile: "/x",
                byteCount: 1, sha256Hex: "", crc64: 0, status: status, attempts: attempts, lastError: lastError,
                resumeState: resume)
        }
        for tier in [Tier.hot, .cold] {
            XCTAssertFalse(Engine.mayHaveReached(job(.pending), tier: tier))
            XCTAssertTrue(Engine.mayHaveReached(job(.pending, attempts: 1), tier: tier))
            XCTAssertTrue(Engine.mayHaveReached(job(.pending, resume: Data([1])), tier: tier))
            XCTAssertFalse(Engine.mayHaveReached(job(.cancelled, lastError: "[cancelled from pending] "), tier: tier))
            XCTAssertTrue(
                Engine.mayHaveReached(job(.cancelled, attempts: 1, lastError: "[cancelled from pending] "), tier: tier))
            XCTAssertTrue(
                Engine.mayHaveReached(job(.cancelled, resume: Data([1]), lastError: "[cancelled from pending] "), tier: tier))
            XCTAssertTrue(Engine.mayHaveReached(job(.cancelled, lastError: "[cancelled from uploaded] "), tier: tier))
            XCTAssertTrue(Engine.mayHaveReached(job(.verified), tier: tier))
            XCTAssertFalse(Engine.mayHaveReached(job(.retired, attempts: 3), tier: tier))
        }
    }

    func testAStopDuringVerifyCountsAsAnAttempt() async throws {
        let h = try EngineHarness(self)
        let engine = try makeEngine(h, destination: { settings, _ in
            HangingVerifyDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!))
        })
        let card = try makeCard(h, names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        let catalog = engine.catalog
        let id = try XCTUnwrap(try catalog.search(SearchQuery()).first?.id)
        try await h.wait(timeout: 30, "a complete upload that waits for its verify") {
            try catalog.jobs(assetID: id).contains { $0.status == .uploaded }
        }
        let uploadedKeys = Set(try catalog.jobs(assetID: id).filter { $0.status == .uploaded }.map(\.remoteKey))
        await engine.stop()

        let stopped = try catalog.jobs(assetID: id).filter { uploadedKeys.contains($0.remoteKey) }
        XCTAssertFalse(stopped.isEmpty)
        for job in stopped {
            XCTAssertEqual(job.status, .pending)
            XCTAssertGreaterThanOrEqual(job.attempts, 1, "the object may be stored: the purge must remove it")
        }
    }

    func testDeletedAfterAnInterruptedUploadIsRecordedForOVH() async throws {
        let h = try EngineHarness(self)
        let trash = TrashRecorder(folder: h.root.appendingPathComponent("Trash", isDirectory: true))
        let engine = try makeEngine(h, trash: trash)
        try await engine.setUploadsPaused(true)
        let card = try makeCard(h, names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        let catalog = engine.catalog
        let id = try XCTUnwrap(try catalog.search(SearchQuery()).first?.id)
        // The cold original was PUT completely, then the engine stopped before its verify.
        var interrupted = try XCTUnwrap(try catalog.jobs(assetID: id).first { $0.destinationID == "cold" && $0.role == .original })
        interrupted.attempts = 1
        try catalog.update(interrupted)

        try await engine.deleteAssets(ids: [id])
        _ = try await engine.purgeDeleted(ids: [id])
        let rows = try catalog.remoteDeletions()
        XCTAssertEqual(rows.map(\.remoteKey), [interrupted.remoteKey])
        XCTAssertEqual(rows.map(\.destinationID), ["cold"])
        let status = await engine.ovhRemovalStatus()
        XCTAssertEqual(status.ready + status.waiting, 1)
    }

    // MARK: - The daily purge uses the engine clock

    func testDailyPurgeFollowsTheEngineClock() async throws {
        let h = try EngineHarness(self)
        let clock = TestClock()
        let trash = TrashRecorder(folder: h.root.appendingPathComponent("Trash", isDirectory: true))
        let engine = try makeEngine(h, clock: clock.now, trash: trash)
        let card = try makeCard(h, names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        // A purge leaves a photo whose upload still stops for the next day.
        try await h.drain(engine)
        // The first hourly work of the engine runs a purge too. Its next one is an hour of real time away, so from here only
        // this test runs one. The purges wait for each other: the empty one ends after that of the engine.
        try await h.wait(timeout: 20, "the first purge of the engine") { await engine.purgeLastRun != .distantPast }
        _ = try await engine.purgeDeleted(ids: [])
        let catalog = engine.catalog
        let id = try XCTUnwrap(try catalog.search(SearchQuery()).first?.id)
        try await engine.deleteAssets(ids: [id])

        clock.advance(by: 29.5 * 86_400)
        await engine.runDailyPurgeIfDue()
        XCTAssertTrue(trash.calls.isEmpty, "not yet 30 days")
        clock.advance(by: 0.5 * 86_400 + 60)
        await engine.runDailyPurgeIfDue()
        XCTAssertTrue(trash.calls.isEmpty, "the photo is due, but it is not yet a day since the last purge")
        clock.advance(by: 0.5 * 86_400)
        await engine.runDailyPurgeIfDue()
        XCTAssertEqual(trash.calls.count, 1, "a day passed on the engine clock: the purge runs again, and ends in this call")
    }
}

/// Lets a hook reach the engine it belongs to.
final class EngineBox: @unchecked Sendable {
    var engine: Engine?
    var ids: [Int64]?
}

/// Stores in a local folder; `verify` never returns until cancelled.
final class HangingVerifyDestination: Destination {
    let id: String
    let inner: LocalFolderDestination
    init(id: String, root: URL) {
        self.id = id
        inner = LocalFolderDestination(id: id, root: root)
    }
    func upload(
        _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        try await inner.upload(r, resume: resume, saveResume: saveResume, progress: progress)
    }
    func verify(_ r: UploadRequest) async throws -> Bool {
        try await Task.sleep(for: .seconds(3600))
        return false
    }
    func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
        try await inner.download(key: key, to: url, progress: progress)
    }
    func list(prefix: String) async throws -> [RemoteObject] { try await inner.list(prefix: prefix) }
    func checkConnection() async throws { try await inner.checkConnection() }
}
