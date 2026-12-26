import Foundation
import RollCore
@testable import RollEngine
import RollIngest
@testable import RollSync
import XCTest

/// "Pause uploads": paused stays paused across restarts until "Resume uploads"; copies to the Mac go on.
final class PauseTests: XCTestCase {
    func testPausedStaysPausedAcrossRestart() async throws {
        let h = try EngineHarness(self)
        let first = try h.makeEngine()
        try await first.setUploadsPaused(true)
        let pausedNow = await first.status().uploadsPaused
        XCTAssertTrue(pausedNow)
        await first.stop()

        // The app loads the saved config at launch.
        h.config = try EngineConfig.load(from: h.appSupport.appendingPathComponent("config.json"))
        XCTAssertTrue(h.config.uploadsPaused)
        let engine = try h.makeEngine()
        let status = await engine.status()
        XCTAssertTrue(status.uploadsPaused)

        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        try await h.wait(timeout: 30, "both workers to report the pause") {
            let pauses = await engine.workerPausesForTesting()
            return pauses.count == 2 && pauses.values.allSatisfy { $0 == .userPaused }
        }
        let progress = await engine.backupProgress()
        XCTAssertEqual(progress.pause, .userPaused)
        // Workers poll every 100 ms in tests: give them time to (wrongly) start a job.
        try await Task.sleep(for: .seconds(1))
        let jobs = try engine.catalog.allJobs()
        XCTAssertFalse(jobs.isEmpty)
        XCTAssertTrue(jobs.allSatisfy { $0.status == .pending }, "\(jobs.map(\.status))")
        XCTAssertTrue(regularFiles(under: h.hot).isEmpty)

        // Resume uploads: everything goes up, and the saved config says so.
        try await engine.setUploadsPaused(false)
        try await h.drain(engine)
        let resumed = await engine.status()
        XCTAssertFalse(resumed.uploadsPaused)
        XCTAssertFalse(try EngineConfig.load(from: h.appSupport.appendingPathComponent("config.json")).uploadsPaused)
        let after = await engine.backupProgress()
        XCTAssertNotEqual(after.pause, .userPaused)
    }

    func testPauseDoesNotStopMacCopies() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        try await engine.setUploadsPaused(true)
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)

        let asset = try XCTUnwrap(try engine.catalog.search(SearchQuery()).first)
        XCTAssertTrue(asset.localVerified)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(asset.localPath)))
        try await Task.sleep(for: .milliseconds(500))
        let jobs = try engine.catalog.jobs(assetID: try XCTUnwrap(asset.id))
        XCTAssertEqual(jobs.count, 4)
        XCTAssertTrue(jobs.allSatisfy { $0.status == .pending })
    }

    func testUserPauseWinsOverEveryOtherReason() {
        let policy = PowerNetworkPolicy(
            keysPresent: { false }, network: { .unsatisfied }, battery: { BatteryState(onBattery: true, level: 0.05) })
        XCTAssertEqual(policy.pauseReason(), .missingKeys)
        policy.setUserPaused(true)
        XCTAssertEqual(policy.pauseReason(), .userPaused)
        XCTAssertEqual(policy.pauseReason(needsNetwork: false), .userPaused)
        policy.setUserPaused(false)
        XCTAssertEqual(policy.pauseReason(), .missingKeys)
    }

    func testOldConfigDecodesAsNotPaused() throws {
        let json = #"{"appSupport":"file:///tmp/a/","libraryRoot":"file:///tmp/b/","recipients":[],"destinations":[]}"#
        let config = try JSONDecoder().decode(EngineConfig.self, from: Data(json.utf8))
        XCTAssertFalse(config.uploadsPaused)
    }

    func testOldStatusDecodesAsNotPaused() throws {
        let json = #"{"health":{"safe":{}},"pendingUploads":0,"destinations":[]}"#
        let status = try JSONDecoder().decode(EngineStatus.self, from: Data(json.utf8))
        XCTAssertFalse(status.uploadsPaused)
    }
}
