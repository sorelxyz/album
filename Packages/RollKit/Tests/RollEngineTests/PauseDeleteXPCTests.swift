import Foundation
import RollCore
@testable import RollEngine
import XCTest

/// The pause and delete calls cross XPC as JSON, and the preview engine answers them.
final class PauseDeleteXPCTests: XCTestCase {
    func testRequestsAndResponsesRoundTripJSON() throws {
        let requests: [EngineRequest] = [
            .setUploadsPaused(true),
            .deleteAssets(ids: [1, 2]),
            .restoreAssets(ids: [2]),
            .purgeDeleted(ids: nil),
            .purgeDeleted(ids: [3]),
            .ovhRemovalStatus,
            .removeFromOVH(accessKeyID: "k", secret: "s"),
        ]
        let data = try JSONEncoder().encode(requests)
        XCTAssertEqual(try JSONDecoder().decode([EngineRequest].self, from: data), requests)
        XCTAssertEqual(
            Set(requests.map(\.method)),
            ["setUploadsPaused", "deleteAssets", "restoreAssets", "purgeDeleted", "ovhRemovalStatus", "removeFromOVH"])

        let responses: [EngineResponse] = [
            .purgeResult(PurgeResult(purged: 1, skipped: 2, failed: 3, message: "m")),
            .ovhRemovalStatus(OVHRemovalStatus(ready: 1, waiting: 2, nextReadyDate: Date(timeIntervalSince1970: 1_800_000_000))),
            .ovhRemovalResult(OVHRemovalResult(removed: 1, stillLocked: 2, failed: 0, message: nil)),
            .status(EngineStatus(health: .safe, pendingUploads: 0, lastSnapshotAt: nil, destinations: [], uploadsPaused: true)),
            .backupProgress(BackupProgress(local: .idle, hot: .idle, cold: .idle, files: [], pause: .userPaused)),
        ]
        let encoded = try JSONEncoder().encode(responses)
        XCTAssertEqual(try JSONDecoder().decode([EngineResponse].self, from: encoded), responses)
    }

    func testTheSecretIsNotInTheMethodName() {
        XCTAssertEqual(EngineRequest.removeFromOVH(accessKeyID: "KEY", secret: "SECRET").method, "removeFromOVH")
    }

    func testClientCallsReachThePreviewEngine() async throws {
        let engine = PreviewEngine(tickInterval: .milliseconds(5))
        let server = XPCEngineServer(engine: engine, listener: .anonymous(), policy: .acceptAll)
        server.resume()
        defer { server.invalidate() }
        let client = XPCEngineClient(endpoint: server.endpoint, catalogPath: engine.catalogPath)
        defer { client.invalidate() }

        try await client.setUploadsPaused(true)
        let paused = await client.status()
        XCTAssertTrue(paused.uploadsPaused)
        let progress = await client.backupProgress()
        XCTAssertEqual(progress.pause, .userPaused)
        try await client.setUploadsPaused(false)
        let resumed = await client.status()
        XCTAssertFalse(resumed.uploadsPaused)

        try await client.deleteAssets(ids: [1001, 1002])
        try await client.restoreAssets(ids: [1002])
        let purge = try await client.purgeDeleted(ids: [1001, 1002])
        XCTAssertEqual(purge.purged, 1)
        let status = await client.ovhRemovalStatus()
        XCTAssertEqual(status.ready, 2)
        let removal = try await client.removeFromOVH(accessKeyID: "k", secret: "s")
        XCTAssertEqual(removal.removed, 2)
        let after = await client.ovhRemovalStatus()
        XCTAssertEqual(after, .none)
    }
}
