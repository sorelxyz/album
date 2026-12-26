import Foundation
import RollCore
@testable import RollEngine
import RollIngest
@testable import RollSync
import XCTest

final class CleanGateTests: XCTestCase {
    private func cardFiles(_ card: MountedVolume) -> [String] {
        regularFiles(under: card.url).map { ($0 as NSString).lastPathComponent }
    }

    /// Appends a byte so the copy has new content (a different asset).
    private func makeDistinct(_ card: MountedVolume, _ name: String, byte: UInt8) throws {
        let handle = try FileHandle(forWritingTo: card.url.appendingPathComponent("DCIM/100_PANA/\(name)"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([byte]))
        try handle.close()
    }

    func testCleanCardDeletesOnlyVerified() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let card = try h.makeCard(names: ["P1000001.RW2", "P1000002.RW2", "P1000003.RW2"])
        try makeDistinct(card, "P1000002.RW2", byte: 1)
        try makeDistinct(card, "P1000003.RW2", byte: 2)
        let cardID = try await h.importCard(card, into: engine) { $0.fileName != "P1000003.RW2" }
        try await h.drain(engine)

        let result = try await engine.cleanCard(cardID: cardID, includeOlderBackedUp: false)

        XCTAssertEqual(result, CleanResult(deleted: 2, refused: 0, skippedNotKept: 1))
        XCTAssertEqual(cardFiles(card), ["P1000003.RW2"])
        let summaryCards = await engine.cards()
        let summary = try XCTUnwrap(summaryCards.first)
        XCTAssertEqual(summary.newCount, 1)
        XCTAssertEqual(summary.alreadyBackedUpCount, 0)
    }

    func testCleanCardRefusesWhenOneDestinationUnverified() async throws {
        let h = try EngineHarness(self)
        // cold is unreachable: its folder does not exist.
        try FileManager.default.removeItem(at: h.cold)
        let engine = try h.makeEngine()
        let card = try h.makeCard(names: ["P1000001.RW2"])
        let cardID = try await h.importCard(card, into: engine)
        let catalog = engine.catalog
        try await h.wait(timeout: 60, "hot to verify and cold to fail") {
            let jobs = try catalog.allJobs().filter { $0.assetID != nil }
            return jobs.filter { $0.destinationID == "hot" }.allSatisfy { $0.status == .verified }
                && jobs.contains { $0.destinationID == "cold" && $0.status == .failed }
        }

        let result = try await engine.cleanCard(cardID: cardID, includeOlderBackedUp: true)

        XCTAssertEqual(result, CleanResult(deleted: 0, refused: 1, skippedNotKept: 0))
        XCTAssertEqual(cardFiles(card), ["P1000001.RW2"])
        let progress = await engine.backupProgress()
        guard case .destinationError(id: "cold", message: _)? = progress.pause else {
            return XCTFail("expected a cold destination error, got \(String(describing: progress.pause))")
        }
        // One cloud copy is not safe: the file counts, but not as backed up.
        XCTAssertEqual(progress.filesTotal, 1)
        XCTAssertEqual(progress.filesSafe, 0)
    }

    func testCleanCardRefusesWhenCardFileChanged() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let card = try h.makeCard(names: ["P1000001.RW2"])
        let cardID = try await h.importCard(card, into: engine)
        try await h.drain(engine)

        // Change one byte in place: same size and name, so the quick key still matches.
        let file = card.url.appendingPathComponent("DCIM/100_PANA/P1000001.RW2")
        let handle = try FileHandle(forUpdating: file)
        try handle.seek(toOffset: 20_000_000)
        let old = try XCTUnwrap(handle.readData(ofLength: 1).first)
        try handle.seek(toOffset: 20_000_000)
        handle.write(Data([old ^ 0xFF]))
        try handle.close()

        let result = try await engine.cleanCard(cardID: cardID, includeOlderBackedUp: true)

        XCTAssertEqual(result, CleanResult(deleted: 0, refused: 1, skippedNotKept: 0))
        XCTAssertEqual(cardFiles(card), ["P1000001.RW2"])
    }

    func testCleanCardRefusesWhenTheLocalCopyIsMissing() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let card = try h.makeCard(names: ["P1000001.RW2"])
        let cardID = try await h.importCard(card, into: engine)
        try await h.drain(engine)
        let asset = try XCTUnwrap(engine.catalog.search(SearchQuery()).first)
        try FileManager.default.removeItem(atPath: try XCTUnwrap(asset.localPath))

        let result = try await engine.cleanCard(cardID: cardID, includeOlderBackedUp: true)

        XCTAssertEqual(result, CleanResult(deleted: 0, refused: 1, skippedNotKept: 0))
        XCTAssertEqual(cardFiles(card), ["P1000001.RW2"])
    }

    func testCleanCardRefusesWhenOneSidecarIsNotVerified() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let card = try h.makeCard(names: ["P1000001.RW2"])
        let cardID = try await h.importCard(card, into: engine)
        try await h.drain(engine)
        await engine.stop()
        var sidecar = try XCTUnwrap(engine.catalog.allJobs().first { $0.destinationID == "cold" && $0.role == .sidecar })
        sidecar.status = .failed
        sidecar.nextAttemptAt = .distantFuture
        try engine.catalog.update(sidecar)

        let result = try await engine.cleanCard(cardID: cardID, includeOlderBackedUp: true)

        XCTAssertEqual(result, CleanResult(deleted: 0, refused: 1, skippedNotKept: 0))
        XCTAssertEqual(cardFiles(card), ["P1000001.RW2"])
    }

    func testCleanCardRefusesEverythingWithoutDestinations() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        try await h.drain(engine)
        let camera = try XCTUnwrap(CardIdentifier.identify(card))

        // The gate itself: an empty destination list is never backed up.
        let gate = try CardCleanGate.deletableFiles(
            files: try CardScanner.scan(camera), cameraSerial: camera.cameraSerial ?? "",
            catalog: engine.catalog, destinationIDs: [])
        XCTAssertEqual(gate.deletable, [])
        XCTAssertEqual(gate.refused.count, 1)

        // An engine with no destinations configured refuses everything.
        await engine.stop()
        h.config.destinations = []
        let bare = try h.makeEngine()
        await bare.handleMountedForTesting(card)
        let cardIDCards = await bare.cards()
        let cardID = try XCTUnwrap(cardIDCards.first?.id)
        let result = try await bare.cleanCard(cardID: cardID, includeOlderBackedUp: true)
        XCTAssertEqual(result, CleanResult(deleted: 0, refused: 1, skippedNotKept: 0))
        XCTAssertEqual(cardFiles(card), ["P1000001.RW2"])
    }

    func testOlderBackedUpFilesNeedTheOption() async throws {
        let h = try EngineHarness(self)
        let card = try h.makeCard(names: ["P1000001.RW2"])
        let first = try h.makeEngine()
        try await h.importCard(card, into: first)
        try await h.drain(first)
        await first.stop()

        // A new session (app restarted): the file is known but was not kept in this session.
        let engine = try h.makeEngine()
        await engine.handleMountedForTesting(card)
        let cardIDCards = await engine.cards()
        let cardID = try XCTUnwrap(cardIDCards.first?.id)
        let without = try await engine.cleanCard(cardID: cardID, includeOlderBackedUp: false)
        XCTAssertEqual(without, CleanResult(deleted: 0, refused: 0, skippedNotKept: 0))
        XCTAssertEqual(cardFiles(card), ["P1000001.RW2"])

        let with = try await engine.cleanCard(cardID: cardID, includeOlderBackedUp: true)
        XCTAssertEqual(with, CleanResult(deleted: 1, refused: 0, skippedNotKept: 0))
        XCTAssertEqual(cardFiles(card), [])
    }
}
