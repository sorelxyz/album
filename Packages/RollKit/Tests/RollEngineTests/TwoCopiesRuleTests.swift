import Foundation
import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import XCTest

/// "Safe" and card deletes need both fixed destinations, `hot` and `cold`, configured and verified (final review C1).
/// The removal of originals has its own tests (`SpaceRemovalTests`).
final class TwoCopiesRuleTests: XCTestCase {
    private func cardFiles(_ card: MountedVolume) -> [String] {
        regularFiles(under: card.url).map { ($0 as NSString).lastPathComponent }
    }

    /// An engine with only `hot` saved, after the import and every upload finished.
    private func hotOnly(_ h: EngineHarness) async throws -> (Engine, MountedVolume, String) {
        h.config.destinations = [DestinationSettings(id: "hot", kind: .local, path: h.hot.path)]
        // The engine forgets the files of a finished backup with its next tick: a clock that stands still keeps them.
        let now = Date()
        let engine = try h.makeEngine(clock: { now })
        let card = try h.makeCard(names: ["P1000001.RW2"])
        let cardID = try await h.importCard(card, into: engine)
        try await h.drain(engine)
        let jobs = try engine.catalog.allJobs().filter { $0.assetID != nil }
        XCTAssertFalse(jobs.isEmpty)
        XCTAssertTrue(jobs.allSatisfy { $0.status == .verified }, "hot itself is verified")
        return (engine, card, cardID)
    }

    func testOneDestinationIsNotSafe() async throws {
        let h = try EngineHarness(self)
        let (engine, _, cardID) = try await hotOnly(h)

        let status = try await XCTUnwrapAsync(await engine.importStatus(cardID: cardID))
        XCTAssertEqual(status.kept, 1)
        XCTAssertEqual(status.localVerified, 1)
        XCTAssertEqual(status.fullyBackedUp, 0)
        XCTAssertEqual(status.deletableNow, 0)
        XCTAssertFalse(status.everyKeptFileIsSafe)

        let progress = await engine.backupProgress()
        XCTAssertFalse(progress.files.isEmpty)
        XCTAssertFalse(progress.files.contains(where: \.fullyBackedUp))

        let health = await engine.status().health
        XCTAssertEqual(health, .onePlace)
    }

    func testOneDestinationCleanCardDeletesNothing() async throws {
        let h = try EngineHarness(self)
        let (engine, card, cardID) = try await hotOnly(h)

        let result = try await engine.cleanCard(cardID: cardID, includeOlderBackedUp: true)

        XCTAssertEqual(result.deleted, 0)
        XCTAssertEqual(result.refused, 1)
        XCTAssertEqual(cardFiles(card), ["P1000001.RW2"])
    }

    func testOtherDestinationIDsDoNotCountAsBothCopies() async throws {
        let h = try EngineHarness(self)
        h.config.destinations = [
            DestinationSettings(id: "hot", kind: .local, path: h.hot.path),
            DestinationSettings(id: "spare", kind: .local, path: h.cold.path),
        ]
        let engine = try h.makeEngine()
        let card = try h.makeCard(names: ["P1000001.RW2"])
        let cardID = try await h.importCard(card, into: engine)
        try await h.drain(engine)

        let status = try await XCTUnwrapAsync(await engine.importStatus(cardID: cardID))
        XCTAssertEqual(status.fullyBackedUp, 0)
        let result = try await engine.cleanCard(cardID: cardID, includeOlderBackedUp: true)
        XCTAssertEqual(result.deleted, 0)
        XCTAssertEqual(cardFiles(card), ["P1000001.RW2"])
        let health = await engine.status().health
        XCTAssertEqual(health, .onePlace)
    }

    func testTheGateNeedsHotAndCold() throws {
        XCTAssertFalse(BackupRule.bothCopiesConfigured([]))
        XCTAssertFalse(BackupRule.bothCopiesConfigured(["hot"]))
        XCTAssertFalse(BackupRule.bothCopiesConfigured(["cold", "spare"]))
        XCTAssertTrue(BackupRule.bothCopiesConfigured(["cold", "hot"]))
        XCTAssertEqual(BackupRule.safetyIDs(["hot"]), [])
        XCTAssertEqual(BackupRule.safetyIDs(["hot", "cold", "spare"]), ["hot", "cold", "spare"])
    }

    // MARK: - "Keep all originals" is the default

    func testKeepAllOriginalsIsTheDefault() throws {
        let decoded = try JSONDecoder().decode(
            EngineConfig.self, from: Data(#"{"appSupport":"file:///tmp/a","libraryRoot":"file:///tmp/b"}"#.utf8))
        XCTAssertFalse(decoded.evictionEnabled)
        XCTAssertNil(decoded.originalsLimit)
        // The hidden numbers of earlier versions limit nothing by themselves.
        let old = try JSONDecoder().decode(EngineConfig.self, from: Data(
            #"{"appSupport":"file:///tmp/a","libraryRoot":"file:///tmp/b","keepLocalDays":0,"localCacheBytes":0}"#.utf8))
        XCTAssertNil(old.originalsLimit)
        // The rule of Album 2 is no limit, also when somebody switched it on.
        let on = try JSONDecoder().decode(EngineConfig.self, from: Data(
            #"{"appSupport":"file:///tmp/a","libraryRoot":"file:///tmp/b","evictionEnabled":true,"localCacheBytes":50}"#.utf8))
        XCTAssertNil(on.originalsLimit)
        XCTAssertFalse(on.evictionEnabled)
        let limited = try JSONDecoder().decode(EngineConfig.self, from: Data(
            #"{"appSupport":"file:///tmp/a","libraryRoot":"file:///tmp/b","originalsLimit":50}"#.utf8))
        XCTAssertEqual(limited.originalsLimit, 50)
        // A number that makes no sense removes nothing.
        let wrong = try JSONDecoder().decode(EngineConfig.self, from: Data(
            #"{"appSupport":"file:///tmp/a","libraryRoot":"file:///tmp/b","originalsLimit":-1}"#.utf8))
        XCTAssertNil(wrong.originalsLimit)
    }
}
