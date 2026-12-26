import Foundation
import RollCore
import RollEngine
import XCTest

final class EngineTypesTests: XCTestCase {
    func testEveryEventRoundTripsJSON() throws {
        let card = CardSummary(
            id: "c", volumeName: "LUMIX", cameraModel: "DC-S5M2X", cameraSerial: nil,
            newCount: 2, newBytes: 10, alreadyBackedUpCount: 1
        )
        let stage = StageProgress(done: 1, total: 2, bytesDone: 3, bytesTotal: 4, bytesPerSecond: 5.5)
        let progress = BackupProgress(
            local: stage, hot: stage, cold: .idle,
            files: [FileBackupState(assetID: 1, fileName: "P1.RW2", local: 1, hot: 0.5, cold: 0, note: nil)],
            pause: .destinationError(id: "hot", message: "Timed out")
        )
        let status = EngineStatus(
            health: .attention("Disk full"), pendingUploads: 3, lastSnapshotAt: Date(timeIntervalSince1970: 0),
            destinations: [DestinationStatus(id: "hot", kind: .sftp, reachable: nil, verifiedBytes: 9)]
        )
        let events: [EngineEvent] = [
            .cardInserted(card), .cardRemoved(id: "c"),
            .importProgress(ImportProgress(cardID: "c", copied: 1, total: 2, bytesCopied: 3, bytesTotal: 4, currentFile: "P1.RW2")),
            .backupProgress(progress), .statusChanged(status), .assetsChanged,
        ]
        let data = try JSONEncoder().encode(events)
        XCTAssertEqual(try JSONDecoder().decode([EngineEvent].self, from: data), events)
    }

    func testPauseReasonsRoundTripJSON() throws {
        let reasons: [PauseReason] = [
            .noNetwork, .expensiveNetwork, .lowBattery, .missingKeys,
            .destinationError(id: "cold", message: "Bad key"),
        ]
        let data = try JSONEncoder().encode(reasons)
        XCTAssertEqual(try JSONDecoder().decode([PauseReason].self, from: data), reasons)
    }
}
