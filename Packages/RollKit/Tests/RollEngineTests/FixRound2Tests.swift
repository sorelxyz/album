import Foundation
import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import XCTest

final class FixRound2Tests: XCTestCase {
    /// Imports one photo and waits until every job is verified and staging is released.
    private func backedUp(_ h: EngineHarness, _ engine: Engine) async throws -> Asset {
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        try await h.drain(engine)
        XCTAssertEqual(regularFiles(under: h.staging), [], "staging is released")
        return try XCTUnwrap(engine.catalog.search(SearchQuery()).first)
    }

    private func moveHot(_ engine: Engine, to folder: URL) async throws {
        try await engine.saveDestination(DestinationSettings(id: "hot", kind: .local, path: folder.path), secret: nil)
    }

    // MARK: N1

    func testUnreachableNewLocationKeepsEveryRowAndPauses() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let asset = try await backedUp(h, engine)
        let before = try engine.catalog.allJobs()

        // A drive that is not mounted: the folder does not exist.
        let missing = h.root.appendingPathComponent("Volumes/Backup/roll", isDirectory: true)
        try await moveHot(engine, to: missing)

        let expected = PauseReason.destinationError(id: "hot", message: "Drive copy 1 is not reachable at the new location.")
        try await h.wait(timeout: 30, "the hot destination to pause") { await engine.backupProgress().pause == expected }
        try await Task.sleep(for: .milliseconds(500))

        let after = try engine.catalog.allJobs()
        XCTAssertEqual(after.map(\.id), before.map(\.id), "no row is added or removed")
        XCTAssertEqual(after.map(\.remoteKey), before.map(\.remoteKey))
        let hot = after.filter { $0.destinationID == "hot" }
        XCTAssertTrue(hot.allSatisfy { $0.status == .pending }, "\(hot.map(\.status))")
        XCTAssertTrue(hot.allSatisfy { $0.attempts == 0 }, "nothing changes while the place is not there")
        XCTAssertFalse(try engine.catalog.isFullyBackedUp(assetID: asset.id!, destinationIDs: ["hot", "cold"]))

        // The drive comes back with the objects: they verify again under the same keys.
        try FileManager.default.createDirectory(at: missing.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: h.hot, to: missing)
        let test = try await engine.testDestination(id: "hot")
        XCTAssertTrue(test.ok, test.message)
        let catalog = engine.catalog
        try await h.wait(timeout: 30, "the returned drive to verify") {
            try catalog.isFullyBackedUp(assetID: asset.id!, destinationIDs: ["hot", "cold"])
        }
        let final = try engine.catalog.allJobs()
        XCTAssertEqual(final.map(\.id), before.map(\.id))
        XCTAssertFalse(final.contains { $0.status == .retired })
    }

    func testReachableEmptyLocationRetiresRowsAndStagesUnderNewKeys() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let asset = try await backedUp(h, engine)
        let before = try engine.catalog.allJobs()
        let oldKeys = Set(before.map(\.remoteKey))

        // A path typed wrong, but the folder exists and is empty.
        let typo = h.root.appendingPathComponent("hott", isDirectory: true)
        try FileManager.default.createDirectory(at: typo, withIntermediateDirectories: true)
        try await moveHot(engine, to: typo)

        let catalog = engine.catalog
        try await h.wait(timeout: 60, "the new place to verify") {
            try catalog.isFullyBackedUp(assetID: asset.id!, destinationIDs: ["hot", "cold"])
        }
        let after = try engine.catalog.allJobs()
        // Every old row is still there; the old hot asset rows are retired with their keys.
        for old in before {
            let row = try XCTUnwrap(after.first { $0.id == old.id }, "row \(old.id!) was removed")
            XCTAssertEqual(row.remoteKey, old.remoteKey)
            if old.destinationID == "hot", old.assetID != nil { XCTAssertEqual(row.status, .retired) }
            if old.destinationID == "cold" { XCTAssertEqual(row.status, .verified) }
        }
        let fresh = after.filter { $0.destinationID == "hot" && $0.assetID != nil && $0.status != .retired }
        XCTAssertEqual(fresh.count, 2)
        XCTAssertTrue(fresh.allSatisfy { !oldKeys.contains($0.remoteKey) }, "no key is used again")
        XCTAssertTrue(fresh.allSatisfy { !$0.remoteKey.contains(asset.remoteID) })
        XCTAssertEqual(Set(after.map { "\($0.destinationID)|\($0.remoteKey)" }).count, after.count)
        XCTAssertTrue(regularFiles(under: typo).contains(fresh.first { $0.role == .original }!.remoteKey))
    }

    func testEvictedAssetAtNewLocationKeepsItsPendingRow() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let asset = try await backedUp(h, engine)
        try h.takeAwayOriginal(asset, engine)
        XCTAssertNil(try engine.catalog.asset(id: asset.id!)?.localPath)

        let empty = h.root.appendingPathComponent("hot-new", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        try await moveHot(engine, to: empty)

        let text = "P1000001.RW2: the original is not on this Mac, so it cannot be copied to the new location yet."
        try await h.wait(timeout: 30, "the attention text") {
            if case .attention(let message) = await engine.status().health { return message.contains(text) }
            return false
        }
        let hot = try engine.catalog.jobs(assetID: asset.id!).filter { $0.destinationID == "hot" }
        XCTAssertEqual(hot.count, 2)
        XCTAssertTrue(hot.allSatisfy { $0.status == .pending }, "\(hot.map(\.status))")
        XCTAssertTrue(hot.allSatisfy { $0.remoteKey.contains(asset.remoteID) }, "the rows keep their keys")
        XCTAssertFalse(try engine.catalog.isFullyBackedUp(assetID: asset.id!, destinationIDs: ["hot", "cold"]))
    }

    // MARK: N2

    func testSingleDestinationRelocationDoesNotReuseTheRemoteID() async throws {
        let h = try EngineHarness(self)
        h.config.destinations = [DestinationSettings(id: "hot", kind: .local, path: h.hot.path)]
        let engine = try h.makeEngine()
        let asset = try await backedUp(h, engine)

        let empty = h.root.appendingPathComponent("hot-new", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        // The new place already holds another object under the old key: it must never be overwritten or reused.
        let oldKey = RemoteKeys.original(asset)
        let squatter = empty.appendingPathComponent(oldKey)
        try FileManager.default.createDirectory(at: squatter.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("someone else's file".utf8).write(to: squatter)
        try await moveHot(engine, to: empty)

        let catalog = engine.catalog
        try await h.wait(timeout: 60, "the single destination to verify at its new place") {
            try catalog.isFullyBackedUp(assetID: asset.id!, destinationIDs: ["hot"])
        }
        let jobs = try engine.catalog.jobs(assetID: asset.id!)
        let active = jobs.filter { $0.status != .retired }
        XCTAssertEqual(active.count, 2)
        XCTAssertTrue(active.allSatisfy { !$0.remoteKey.contains(asset.remoteID) }, "\(active.map(\.remoteKey))")
        XCTAssertEqual(jobs.filter { $0.status == .retired }.map(\.remoteKey).sorted(),
                       [RemoteKeys.original(asset), RemoteKeys.sidecar(asset)].sorted())
        XCTAssertEqual(try Data(contentsOf: squatter), Data("someone else's file".utf8), "never overwritten")
    }
}
