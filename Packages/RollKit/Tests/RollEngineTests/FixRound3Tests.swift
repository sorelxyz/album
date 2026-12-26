import Foundation
import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import Synchronization
import XCTest

/// A local folder that disappears (an unmounted drive) right after its first successful `checkConnection`.
final class VanishingFolder: Destination {
    let id: String
    let inner: LocalFolderDestination
    let root: URL
    private let checks = Mutex(0)
    init(id: String, root: URL) {
        self.id = id
        self.root = root
        inner = LocalFolderDestination(id: id, root: root)
    }
    func upload(
        _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws { try await inner.upload(r, resume: resume, saveResume: saveResume, progress: progress) }
    func verify(_ r: UploadRequest) async throws -> Bool { try await inner.verify(r) }
    func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {}
    func list(prefix: String) async throws -> [RemoteObject] { [] }
    func checkConnection() async throws {
        try await inner.checkConnection()
        if checks.withLock({ $0 += 1; return $0 }) == 1 {
            try FileManager.default.moveItem(at: root, to: root.deletingLastPathComponent().appendingPathComponent("unmounted"))
        }
    }
}

/// An SFTP stand-in whose root is missing, but whose `checkConnection` would succeed (it would create the root).
final class MissingRootSFTP: Destination, HostKeyFetching, RootChecking {
    let id: String
    init(id: String) { self.id = id }
    func fetchHostKey() async throws -> String { FakeSFTP.presented }
    func rootExists() async throws -> Bool { false }
    func upload(
        _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws { throw DestinationError.unreachable("fake") }
    func verify(_ r: UploadRequest) async throws -> Bool { false }
    func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {}
    func list(prefix: String) async throws -> [RemoteObject] { [] }
    func checkConnection() async throws {}
}

final class FixRound3Tests: XCTestCase {
    // MARK: A pair with one retired half

    /// Backs up, moves hot's folder to a new path without one of the two objects, and waits for a complete
    /// new pair there.
    private func halfAbsent(removing role: ObjectRole, destinations: Int) async throws {
        let h = try EngineHarness(self)
        if destinations == 1 {
            h.config.destinations = [DestinationSettings(id: "hot", kind: .local, path: h.hot.path)]
        }
        let ids = destinations == 1 ? ["hot"] : ["hot", "cold"]
        let engine = try h.makeEngine()
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        try await h.drain(engine)
        XCTAssertEqual(regularFiles(under: h.staging), [])
        let asset = try XCTUnwrap(engine.catalog.search(SearchQuery()).first)
        let before = try engine.catalog.allJobs()
        let oldKeys = Set(before.map(\.remoteKey))
        let removedKey = role == .original ? RemoteKeys.original(asset) : RemoteKeys.sidecar(asset)
        let keptKey = role == .original ? RemoteKeys.sidecar(asset) : RemoteKeys.original(asset)

        let moved = h.root.appendingPathComponent("hot-moved", isDirectory: true)
        try FileManager.default.moveItem(at: h.hot, to: moved)
        try FileManager.default.removeItem(at: moved.appendingPathComponent(removedKey))
        try await engine.saveDestination(DestinationSettings(id: "hot", kind: .local, path: moved.path), secret: nil)

        let catalog = engine.catalog
        try await h.wait(timeout: 60, "a complete new pair on hot") {
            let jobs = try catalog.jobs(assetID: asset.id!).filter { $0.destinationID == "hot" }
            let fresh = jobs.filter { !oldKeys.contains($0.remoteKey) }
            return fresh.count == 2 && fresh.allSatisfy { $0.status == .verified }
        }
        XCTAssertTrue(try engine.catalog.isFullyBackedUp(assetID: asset.id!, destinationIDs: ids))

        let hot = try engine.catalog.jobs(assetID: asset.id!).filter { $0.destinationID == "hot" }
        // The half that is still there was verified again and stays verified, under its old key.
        XCTAssertEqual(hot.first { $0.remoteKey == keptKey }?.status, .verified)
        // The absent half is retired and keeps its key.
        XCTAssertEqual(hot.first { $0.remoteKey == removedKey }?.status, .retired)
        // The new pair shares one new id; no key is used for other content.
        let fresh = hot.filter { !oldKeys.contains($0.remoteKey) }
        XCTAssertEqual(Set(fresh.map(\.role)), [.original, .sidecar])
        XCTAssertEqual(Set(fresh.map { StagingStore.StemPair(remoteKey: $0.remoteKey, directory: h.staging).id }).count, 1)
        XCTAssertFalse(fresh.contains { $0.remoteKey.contains(asset.remoteID) })
        let all = try engine.catalog.allJobs()
        XCTAssertEqual(Set(all.map { "\($0.destinationID)|\($0.remoteKey)" }).count, all.count)
        if destinations == 2 {
            XCTAssertTrue(all.filter { $0.destinationID == "cold" && $0.assetID != nil }.allSatisfy { $0.status == .verified })
        }
        let status = await engine.status()
        // One copy is never "safe" (final review C1), and no error.
        XCTAssertEqual(status.health, destinations == 1 ? .onePlace : .safe)
        // The original under the new key decrypts to the photo.
        let originalKey = try XCTUnwrap(fresh.first { $0.role == .original }?.remoteKey)
        let plain = h.root.appendingPathComponent("plain")
        try Age.decrypt(file: moved.appendingPathComponent(originalKey), to: plain, identities: [h.daily])
        XCTAssertEqual(try sha256Hex(of: plain), asset.contentHash)
    }

    func testSidecarAbsentOneDestination() async throws { try await halfAbsent(removing: .sidecar, destinations: 1) }
    func testSidecarAbsentTwoDestinations() async throws { try await halfAbsent(removing: .sidecar, destinations: 2) }
    func testOriginalAbsentOneDestination() async throws { try await halfAbsent(removing: .original, destinations: 1) }
    func testOriginalAbsentTwoDestinations() async throws { try await halfAbsent(removing: .original, destinations: 2) }

    // MARK: Reachability is checked every time

    func testDriveUnmountedAfterACheckRetiresNothingMore() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine(destination: { settings, _ in
            settings.id == "hot" && settings.path!.hasSuffix("hot-moved")
                ? VanishingFolder(id: settings.id, root: URL(fileURLWithPath: settings.path!)) as any Destination
                : LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!))
        })
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        try await h.drain(engine)
        let asset = try XCTUnwrap(engine.catalog.search(SearchQuery()).first)

        // The moved folder lacks the snapshot, which comes first, and the sidecar: the first "absent" is checked (the
        // folder is there) and retired; the folder then vanishes, so the next "absent" must not be trusted.
        let snapshotKey = try XCTUnwrap(engine.catalog.allJobs().first { $0.role == .snapshot }).remoteKey
        let moved = h.root.appendingPathComponent("hot-moved", isDirectory: true)
        try FileManager.default.moveItem(at: h.hot, to: moved)
        for key in [snapshotKey, RemoteKeys.sidecar(asset)] {
            try FileManager.default.removeItem(at: moved.appendingPathComponent(key))
        }
        try await engine.saveDestination(DestinationSettings(id: "hot", kind: .local, path: moved.path), secret: nil)

        let expected = PauseReason.destinationError(id: "hot", message: "Drive copy 1 is not reachable at the new location.")
        try await h.wait(timeout: 30, "the pause after the drive vanished") { await engine.backupProgress().pause == expected }
        let hot = try engine.catalog.allJobs().filter { $0.destinationID == "hot" }
        XCTAssertEqual(hot.first { $0.remoteKey == snapshotKey }?.status, .retired)
        let sidecar = try XCTUnwrap(hot.first { $0.remoteKey == RemoteKeys.sidecar(asset) })
        XCTAssertNotEqual(sidecar.status, .retired, "an absent object on a vanished drive is never retired")
    }

    func testSFTPMovedToAMissingRootIsNotTrusted() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine(destination: { settings, _ in
            settings.kind == .sftp
                ? MissingRootSFTP(id: settings.id) as any Destination
                : LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!))
        })
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        try await h.drain(engine)
        let before = try engine.catalog.allJobs()

        try await engine.saveDestination(
            DestinationSettings(
                id: "hot", kind: .sftp, host: "u1.example.net", port: 23, username: "u1", path: "rol",
                hostKey: FakeSFTP.presented),
            secret: nil)

        let expected = PauseReason.destinationError(id: "hot", message: "Cloud copy 1 is not reachable at the new location.")
        try await h.wait(timeout: 30, "the pause for a missing SFTP root") { await engine.backupProgress().pause == expected }
        let after = try engine.catalog.allJobs()
        XCTAssertEqual(after.map(\.id), before.map(\.id))
        XCTAssertFalse(after.contains { $0.status == .retired }, "checkConnection would create the root; rootExists does not")
    }
}
