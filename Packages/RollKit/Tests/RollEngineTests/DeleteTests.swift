import Foundation
import GRDB
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import Security
import Synchronization
import XCTest

/// Delete, Recently Deleted (30 days), purge, tombstones and the OVH removal with a pasted key.
final class DeleteTests: XCTestCase {
    // MARK: - Hidden while deleted

    func testDeleteHidesAssetFromSearchFacetsPeopleCollections() async throws {
        let h = try EngineHarness(self)
        let engine = try makeEngine(h)
        let card = try makeCard(h, names: ["P1000001.RW2", "P1000002.RW2"])
        try await h.importCard(card, into: engine, collections: ["Trip"])
        let catalog = engine.catalog
        let assets = try catalog.search(SearchQuery())
        XCTAssertEqual(assets.count, 2)
        let deleted = try XCTUnwrap(assets.first { $0.originalName == "P1000001.RW2" }?.id)
        let kept = try XCTUnwrap(assets.first { $0.originalName == "P1000002.RW2" }?.id)
        let person = try catalog.insertPerson(name: "Nora", assetIDs: [deleted, kept])
        let fingerprint = try catalog.snapshotFingerprint()

        try await engine.deleteAssets(ids: [deleted])
        XCTAssertNotEqual(try catalog.snapshotFingerprint(), fingerprint, "the daily snapshot must record the delete")

        XCTAssertEqual(try catalog.search(SearchQuery()).compactMap(\.id), [kept])
        XCTAssertEqual(try catalog.search(SearchQuery(text: "P1000001")).count, 0)
        XCTAssertEqual(try catalog.search(SearchQuery(tokens: [.collection("Trip")])).compactMap(\.id), [kept])
        XCTAssertEqual(try catalog.search(SearchQuery(tokens: [.person(person)])).compactMap(\.id), [kept])
        XCTAssertEqual(try catalog.recentlyDeleted().compactMap(\.id), [deleted])
        XCTAssertEqual(try catalog.recentlyDeletedCount(), 1)
        let trip = try XCTUnwrap(try catalog.collections().first { $0.name == "Trip" })
        XCTAssertEqual(trip.count, 1)
        XCTAssertFalse(trip.coverAssetIDs.contains(deleted))
        let nora = try XCTUnwrap(try catalog.people().first { $0.id == person })
        XCTAssertEqual(nora.count, 1)
        XCTAssertNotEqual(nora.coverAssetID, deleted)
        XCTAssertEqual(try catalog.people(assetID: deleted).count, 1, "the photo view of a deleted item still shows its people")
        for kind in FacetKind.allCases {
            let facets = try await catalog.database.read { db in try Catalog.allFacets(db, kind: kind) }
            for facet in facets {
                XCTAssertEqual(facet.count, 1, "\(kind) \(facet.label) still counts the deleted asset")
            }
        }
        let suggestions = try catalog.suggestions(prefix: "", excluding: [], limitPerKind: 4)
        XCTAssertTrue(suggestions.allSatisfy { $0.count == 1 })

        // Restore brings it back everywhere.
        try await engine.restoreAssets(ids: [deleted])
        XCTAssertEqual(Set(try catalog.search(SearchQuery()).compactMap(\.id)), [deleted, kept])
        XCTAssertTrue(try catalog.recentlyDeleted().isEmpty)
        XCTAssertEqual(try catalog.collections().first { $0.name == "Trip" }?.count, 2)
    }

    // MARK: - Uploads stop

    func testDeleteCancelsPendingUploadsAndRestoreRequeues() async throws {
        let h = try EngineHarness(self)
        let engine = try makeEngine(h)
        try await engine.setUploadsPaused(true)
        let card = try makeCard(h, names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        let catalog = engine.catalog
        let id = try XCTUnwrap(try catalog.search(SearchQuery()).first?.id)
        XCTAssertEqual(try catalog.jobs(assetID: id).map(\.status), Array(repeating: .pending, count: 4))

        try await engine.deleteAssets(ids: [id])
        XCTAssertEqual(try catalog.jobs(assetID: id).map(\.status), Array(repeating: .cancelled, count: 4))
        // Cancelled jobs are not waiting uploads.
        let open = try catalog.jobTotals(destinationIDs: ["hot", "cold"]).pendingByDestination
        let snapshotJobs = try catalog.allJobs().filter { $0.assetID == nil && $0.status != .verified }
        XCTAssertEqual(open.values.reduce(0, +), snapshotJobs.count)

        // Resuming does not upload a deleted asset.
        try await engine.setUploadsPaused(false)
        try await h.drain(engine)
        XCTAssertEqual(try catalog.jobs(assetID: id).map(\.status), Array(repeating: .cancelled, count: 4))
        XCTAssertTrue(regularFiles(under: h.hot).filter { !$0.hasPrefix("catalog/") && !$0.hasPrefix("keys/") }.isEmpty)

        // Restore: the jobs wait again and then verify.
        try await engine.restoreAssets(ids: [id])
        try await h.wait(timeout: 60, "the restored uploads to verify") {
            try catalog.jobs(assetID: id).allSatisfy { $0.status == .verified }
        }
        XCTAssertTrue(try catalog.isFullyBackedUp(assetID: id, destinationIDs: ["hot", "cold"]))
    }

    func testDeleteDuringUploadNeverVerifies() async throws {
        let h = try EngineHarness(self)
        let gate = Flag(false)
        let engine = try makeEngine(h, destination: { settings, _ in
            GatedDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!), open: gate)
        })
        let card = try makeCard(h, names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        let catalog = engine.catalog
        let id = try XCTUnwrap(try catalog.search(SearchQuery()).first?.id)
        try await h.wait(timeout: 30, "both workers to start an upload of the asset") {
            let uploading = try catalog.jobs(assetID: id).filter { $0.status == .uploading }
            return Set(uploading.map(\.destinationID)) == ["hot", "cold"]
        }

        try await engine.deleteAssets(ids: [id])
        gate.set(true)
        // The uploads in flight stop at their next durable step and never mark a job verified.
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(try catalog.jobs(assetID: id).map(\.status), Array(repeating: .cancelled, count: 4))
        let progress = await engine.backupProgress()
        XCTAssertNil(progress.pause, "a stopped upload of a deleted file is not a destination error")

        try await engine.restoreAssets(ids: [id])
        try await h.wait(timeout: 60, "the restored uploads to verify") {
            try catalog.jobs(assetID: id).allSatisfy { $0.status == .verified }
        }
    }

    // MARK: - Purge

    func testPurgeAfter30DaysTrashesLocalAndDeletesHot() async throws {
        let h = try EngineHarness(self)
        let clock = TestClock()
        let trash = TrashRecorder(folder: h.root.appendingPathComponent("Trash", isDirectory: true))
        let engine = try makeEngine(h, clock: clock.now, trash: trash)
        let card = try makeCard(h, names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        try await h.drain(engine)
        let catalog = engine.catalog
        let asset = try XCTUnwrap(try catalog.search(SearchQuery()).first)
        let id = try XCTUnwrap(asset.id)
        let local = URL(fileURLWithPath: try XCTUnwrap(asset.localPath))
        let jobs = try catalog.jobs(assetID: id)
        let keys = Set(jobs.map(\.remoteKey))
        XCTAssertEqual(keys.count, 2)
        for key in keys {
            XCTAssertTrue(FileManager.default.fileExists(atPath: h.hot.appendingPathComponent(key).path))
        }

        try await engine.deleteAssets(ids: [id])
        clock.advance(by: 30 * 86_400 + 1)
        let result = try await engine.purgeDeleted(ids: nil)

        XCTAssertEqual(result.purged, 1)
        XCTAssertEqual(result.failed, 0)
        XCTAssertEqual(trash.calls, [local])
        XCTAssertFalse(FileManager.default.fileExists(atPath: local.path))
        // The clouds wait until one of them has a catalog copy that knows the purge.
        try await h.waitForRemoval(engine)
        for key in keys {
            XCTAssertFalse(FileManager.default.fileExists(atPath: h.hot.appendingPathComponent(key).path), "hot \(key)")
            XCTAssertTrue(FileManager.default.fileExists(atPath: h.cold.appendingPathComponent(key).path), "cold \(key) waits")
        }
        let purged = try XCTUnwrap(try catalog.asset(id: id))
        XCTAssertNotNil(purged.purgedAt)
        XCTAssertNotNil(purged.deletedAt)
        XCTAssertNil(purged.localPath)
        XCTAssertTrue(try catalog.recentlyDeleted().isEmpty)

        let rows = try catalog.remoteDeletions()
        XCTAssertEqual(Set(rows.filter { $0.destinationID == "hot" }.map(\.status)), [.done], "\(rows) \(result)")
        let cold = rows.filter { $0.destinationID == "cold" }
        XCTAssertEqual(Set(cold.map(\.remoteKey)), keys)
        for row in cold {
            XCTAssertEqual(row.status, .pending)
            let job = try XCTUnwrap(jobs.first { $0.destinationID == "cold" && $0.remoteKey == row.remoteKey })
            XCTAssertEqual(job.status, .verified)
            XCTAssertEqual(row.eligibleAt.timeIntervalSince1970, job.updatedAt.addingTimeInterval(7 * 86_400).timeIntervalSince1970, accuracy: 0.001)
        }
        let status = await engine.ovhRemovalStatus()
        XCTAssertEqual(status, OVHRemovalStatus(ready: 2, waiting: 0, nextReadyDate: nil))

        // A second purge has nothing left to do.
        let again = try await engine.purgeDeleted(ids: nil)
        XCTAssertEqual(again.purged, 0)
        XCTAssertEqual(trash.calls.count, 1)
    }

    func testPurgeBefore30DaysDoesNothingUnlessIDsGiven() async throws {
        let h = try EngineHarness(self)
        let clock = TestClock()
        let trash = TrashRecorder(folder: h.root.appendingPathComponent("Trash", isDirectory: true))
        let engine = try makeEngine(h, clock: clock.now, trash: trash)
        let card = try makeCard(h, names: ["P1000001.RW2", "P1000002.RW2"])
        try await h.importCard(card, into: engine)
        try await h.drain(engine)
        let catalog = engine.catalog
        let assets = try catalog.search(SearchQuery())
        let deleted = try XCTUnwrap(assets.first { $0.originalName == "P1000001.RW2" })
        let kept = try XCTUnwrap(assets.first { $0.originalName == "P1000002.RW2" })
        let deletedKeys = try catalog.jobs(assetID: deleted.id!).map(\.remoteKey)
        let keptKeys = try catalog.jobs(assetID: kept.id!).map(\.remoteKey)

        try await engine.deleteAssets(ids: [deleted.id!])
        clock.advance(by: 29 * 86_400)
        let early = try await engine.purgeDeleted(ids: nil)
        XCTAssertEqual(early.purged, 0)
        XCTAssertTrue(trash.calls.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: deleted.localPath!))
        for key in deletedKeys { XCTAssertTrue(FileManager.default.fileExists(atPath: h.hot.appendingPathComponent(key).path)) }

        // An asset that is not in Recently Deleted is never purged, even by id.
        let refused = try await engine.purgeDeleted(ids: [kept.id!])
        XCTAssertEqual(refused.purged, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.localPath!))
        for key in keptKeys { XCTAssertTrue(FileManager.default.fileExists(atPath: h.hot.appendingPathComponent(key).path)) }

        // "Delete now".
        let now = try await engine.purgeDeleted(ids: [deleted.id!, kept.id!])
        XCTAssertEqual(now.purged, 1)
        XCTAssertEqual(trash.calls, [URL(fileURLWithPath: deleted.localPath!)])
        try await h.waitForRemoval(engine)
        for key in deletedKeys { XCTAssertFalse(FileManager.default.fileExists(atPath: h.hot.appendingPathComponent(key).path)) }
        for key in keptKeys { XCTAssertTrue(FileManager.default.fileExists(atPath: h.hot.appendingPathComponent(key).path)) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: kept.localPath!))
        XCTAssertNil(try catalog.asset(id: kept.id!)?.deletedAt)
    }

    func testAFileThatNeverReachedACloudIsOnlyRemovedFromTheMac() async throws {
        let h = try EngineHarness(self)
        let trash = TrashRecorder(folder: h.root.appendingPathComponent("Trash", isDirectory: true))
        let engine = try makeEngine(h, trash: trash)
        try await engine.setUploadsPaused(true)
        let card = try makeCard(h, names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        let catalog = engine.catalog
        let id = try XCTUnwrap(try catalog.search(SearchQuery()).first?.id)
        let staged = Set(try catalog.jobs(assetID: id).map(\.localFile))

        try await engine.deleteAssets(ids: [id])
        let result = try await engine.purgeDeleted(ids: [id])
        XCTAssertEqual(result.purged, 1)
        XCTAssertEqual(trash.calls.count, 1)
        XCTAssertTrue(try catalog.remoteDeletions().isEmpty, "nothing to remove from a cloud")
        let status = await engine.ovhRemovalStatus()
        XCTAssertEqual(status.ready + status.waiting, 0)
        XCTAssertEqual(Set(try catalog.jobs(assetID: id).map(\.status)), [.retired])
        for file in staged { XCTAssertFalse(FileManager.default.fileExists(atPath: file), "staging file \(file) is released") }

        // Restoring a purged asset does nothing.
        try await engine.restoreAssets(ids: [id])
        XCTAssertNotNil(try catalog.asset(id: id)?.deletedAt)
    }

    // MARK: - Tombstones

    func testDeletedAssetIsNotReimported() async throws {
        let h = try EngineHarness(self)
        let trash = TrashRecorder(folder: h.root.appendingPathComponent("Trash", isDirectory: true))
        let engine = try makeEngine(h, trash: trash)
        let card = try makeCard(h, names: ["P1000001.RW2"])
        let cardID = try await h.importCard(card, into: engine)
        let catalog = engine.catalog
        let id = try XCTUnwrap(try catalog.search(SearchQuery()).first?.id)
        try await engine.deleteAssets(ids: [id])

        // The same card file again: already handled, nothing new.
        await engine.handleUnmounted(card.url)
        await engine.handleMountedForTesting(card)
        let items = try await engine.reviewItems(cardID: cardID)
        XCTAssertEqual(items.map(\.alreadyBackedUp), [true])
        let summaries = await engine.cards()
        XCTAssertEqual(summaries.first?.newCount, 0)
        try await h.importCard(card, into: engine)
        XCTAssertEqual(try allAssetCount(catalog), 1)
        XCTAssertTrue(try catalog.search(SearchQuery()).isEmpty)
        XCTAssertEqual(try catalog.recentlyDeleted().compactMap(\.id), [id])

        // The same content under another name on another card is not imported again either.
        let copy = try h.makeCard("copy", names: ["P1009999.RW2"])
        try await h.importCard(copy, into: engine)
        XCTAssertEqual(try allAssetCount(catalog), 1)
        XCTAssertTrue(try catalog.search(SearchQuery()).isEmpty)
        XCTAssertFalse(regularFiles(under: h.library).contains { $0.hasSuffix("P1009999.RW2") })

        // After the purge the tombstone stays.
        _ = try await engine.purgeDeleted(ids: [id])
        try await h.importCard(card, into: engine)
        try await h.importCard(copy, into: engine)
        XCTAssertEqual(try allAssetCount(catalog), 1)
        XCTAssertTrue(regularFiles(under: h.library).isEmpty)
        XCTAssertTrue(try catalog.search(SearchQuery()).isEmpty)
    }

    // MARK: - OVH removal

    func testOVHRemovalSkipsLockedAndKeepsRowsOnAccessDenied() async throws {
        let h = try EngineHarness(self)
        let service = "app.roll.keys.deletetests.\(UUID().uuidString)"
        let vault = KeyVault(service: service, useDataProtectionKeychain: false)
        addTeardownBlock { Self.deleteKeychainItems(service: service) }
        let clock = TestClock()
        let trash = TrashRecorder(folder: h.root.appendingPathComponent("Trash", isDirectory: true))
        let removal = ScriptedRemoval()
        let lockedUntil = Date(timeIntervalSince1970: (clock.now().timeIntervalSince1970 + 90 * 86_400).rounded())
        removal.script([.failure(.locked(until: lockedUntil)), .failure(.accessDenied)])
        let engine = try makeEngine(h, clock: clock.now, vault: vault, trash: trash, removal: removal)
        let card = try makeCard(h, names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        try await h.drain(engine)
        let catalog = engine.catalog
        let id = try XCTUnwrap(try catalog.search(SearchQuery()).first?.id)
        try await engine.deleteAssets(ids: [id])
        clock.advance(by: 30 * 86_400 + 1)
        _ = try await engine.purgeDeleted(ids: nil)
        try await h.waitForRemoval(engine)
        let before = await engine.ovhRemovalStatus()
        XCTAssertEqual(before.ready, 2)

        let secret = "SECRET-\(UUID().uuidString)"
        let result = try await engine.removeFromOVH(accessKeyID: "DELETE-KEY", secret: secret)
        XCTAssertEqual(result.removed, 0)
        XCTAssertEqual(result.stillLocked, 1)
        XCTAssertEqual(result.failed, 1)
        XCTAssertNotNil(result.message)
        XCTAssertEqual(removal.credentials, [ScriptedRemoval.Credentials(destinationID: "cold", accessKeyID: "DELETE-KEY", secret: secret)])
        var cold = try catalog.remoteDeletions().filter { $0.destinationID == "cold" }
        XCTAssertEqual(cold.map(\.status), [.pending, .pending])
        XCTAssertEqual(cold.filter { $0.eligibleAt == lockedUntil }.count, 1, "the locked one waits for its lock")
        let after = await engine.ovhRemovalStatus()
        XCTAssertEqual(after, OVHRemovalStatus(ready: 1, waiting: 1, nextReadyDate: lockedUntil))

        // A key that works removes the one that is ready; only real deletes count.
        let second = try await engine.removeFromOVH(accessKeyID: "DELETE-KEY", secret: secret)
        XCTAssertEqual(second.removed, 1)
        XCTAssertEqual(second.stillLocked, 0)
        XCTAssertEqual(second.failed, 0)
        cold = try catalog.remoteDeletions().filter { $0.destinationID == "cold" }
        XCTAssertEqual(cold.filter { $0.status == .done }.count, 1)
        XCTAssertEqual(removal.deletedKeys.count, 1)

        // The pasted secret is nowhere on disk and not in the keychain. A config save after the removal writes
        // everything the engine holds in its config.
        try await engine.setUploadsPaused(true)
        try await engine.setUploadsPaused(false)
        let config = try String(contentsOf: h.appSupport.appendingPathComponent("config.json"), encoding: .utf8)
        XCTAssertFalse(config.contains(secret))
        XCTAssertFalse(config.contains("DELETE-KEY"))
        let needle = Data(secret.utf8)
        for relative in regularFiles(under: h.root) {
            let data = try Data(contentsOf: h.root.appendingPathComponent(relative))
            XCTAssertNil(data.range(of: needle), "\(relative) holds the pasted secret")
        }
        for account in Self.keychainAccounts(service: service) {
            XCTAssertFalse((try vault.secret(account: account) ?? "").contains(secret), "keychain \(account)")
        }
    }

    // MARK: - Helpers

    func makeEngine(
        _ h: EngineHarness, clock: @escaping @Sendable () -> Date = Date.init,
        vault: KeyVault = KeyVault(service: "app.roll.keys.enginetests", useDataProtectionKeychain: false),
        trash: TrashRecorder? = nil, removal: ScriptedRemoval? = nil,
        destination: (@Sendable (DestinationSettings, String?) -> any Destination)? = nil,
        beforePurgeClaim: (@Sendable () async -> Void)? = nil
    ) throws -> Engine {
        var hooks = EngineTestHooks(policyFactory: neverPause, idlePoll: .milliseconds(100))
        hooks.beforePurgeClaim = beforePurgeClaim
        if let trash { hooks.trashItem = { try trash.trash($0) } }
        if let removal {
            hooks.removalDestination = { settings, key, secret in removal.connect(settings, key, secret) }
        }
        let factory = destination ?? { settings, _ in
            LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!))
        }
        let engine = try Engine(
            config: h.config, keyVault: vault, destinationFactory: factory, clock: clock, watchCards: false,
            testHooks: hooks)
        addTeardownBlock { await engine.stop() }
        Task { await engine.start() }
        return engine
    }

    /// A card whose files all have different content (one extra byte per file after the first).
    func makeCard(_ h: EngineHarness, names: [String]) throws -> MountedVolume {
        let card = try h.makeCard(names: names)
        for (index, name) in names.enumerated() where index > 0 {
            let handle = try FileHandle(forWritingTo: card.url.appendingPathComponent("DCIM/100_PANA/\(name)"))
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(repeating: UInt8(index), count: index))
            try handle.close()
        }
        return card
    }

    private func allAssetCount(_ catalog: Catalog) throws -> Int {
        try catalog.database.read { db in try Asset.fetchCount(db) }
    }

    static func keychainAccounts(service: String) -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnAttributes as String: true,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]]
        else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }
    }

    static func deleteKeychainItems(service: String) {
        let vault = KeyVault(service: service, useDataProtectionKeychain: false)
        for account in keychainAccounts(service: service) { try? vault.delete(account: account) }
    }
}

/// A clock that tests move forward.
final class TestClock: Sendable {
    /// Starts two days after the real time, so every upload is after the 7-day lock change (2026-12-22 21:00 UTC).
    private let offset = Mutex<TimeInterval>(2 * 86_400)
    var now: @Sendable () -> Date { { [self] in Date().addingTimeInterval(self.offset.withLock { $0 }) } }
    func advance(by seconds: TimeInterval) { offset.withLock { $0 += seconds } }
}

/// The `trashItem` seam: moves the file into a folder and records the call, with the path that the file had before Album
/// put it into its hidden folder.
final class TrashRecorder: Sendable {
    let folder: URL
    private let recorded = Mutex<[URL]>([])
    init(folder: URL) { self.folder = folder }
    var calls: [URL] { recorded.withLock { $0 } }
    func trash(_ url: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: url, to: folder.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)"))
        var parts = url.pathComponents
        parts.removeAll { $0.hasPrefix(".album-trash-") }
        recorded.withLock { $0.append(URL(fileURLWithPath: NSString.path(withComponents: parts))) }
    }
}

/// The one-off OVH destination: answers each delete with the next scripted result (success when none is left).
final class ScriptedRemoval: Sendable {
    struct Credentials: Hashable, Sendable {
        var destinationID: String
        var accessKeyID: String
        var secret: String
    }

    private let answers = Mutex<[Result<Void, DestinationError>]>([])
    private let connected = Mutex<[Credentials]>([])
    private let deleted = Mutex<[String]>([])

    func script(_ results: [Result<Void, DestinationError>]) { answers.withLock { $0 = results } }
    var credentials: [Credentials] { Array(Set(connected.withLock { $0 })) }
    var deletedKeys: [String] { deleted.withLock { $0 } }

    func connect(_ settings: DestinationSettings, _ key: String, _ secret: String) -> any Destination {
        connected.withLock { $0.append(Credentials(destinationID: settings.id, accessKeyID: key, secret: secret)) }
        return Remote(id: settings.id, owner: self)
    }

    fileprivate func next(_ key: String) throws {
        let answer = answers.withLock { $0.isEmpty ? Result<Void, DestinationError>.success(()) : $0.removeFirst() }
        try answer.get()
        deleted.withLock { $0.append(key) }
    }

    private final class Remote: Destination {
        let id: String
        let owner: ScriptedRemoval
        init(id: String, owner: ScriptedRemoval) {
            self.id = id
            self.owner = owner
        }
        func delete(key: String) async throws { try owner.next(key) }
        func upload(
            _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
            progress: @escaping @Sendable (TransferProgress) -> Void
        ) async throws { throw DestinationError.misconfigured("removal only") }
        func verify(_ r: UploadRequest) async throws -> Bool { throw DestinationError.misconfigured("removal only") }
        func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
            throw DestinationError.misconfigured("removal only")
        }
        func list(prefix: String) async throws -> [RemoteObject] { [] }
        func checkConnection() async throws {}
    }
}

/// Stores in a local folder, but every upload waits until `open` is set.
final class GatedDestination: Destination {
    let id: String
    let inner: LocalFolderDestination
    let open: Flag
    init(id: String, root: URL, open: Flag) {
        self.id = id
        inner = LocalFolderDestination(id: id, root: root)
        self.open = open
    }
    func upload(
        _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        while !open.isSet {
            try await Task.sleep(for: .milliseconds(50))
            progress(TransferProgress(bytesDone: 0, bytesTotal: r.byteCount))
        }
        try await inner.upload(r, resume: resume, saveResume: saveResume, progress: progress)
    }
    func verify(_ r: UploadRequest) async throws -> Bool { try await inner.verify(r) }
    func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
        try await inner.download(key: key, to: url, progress: progress)
    }
    func list(prefix: String) async throws -> [RemoteObject] { try await inner.list(prefix: prefix) }
    func checkConnection() async throws { try await inner.checkConnection() }
    func delete(key: String) async throws { try await inner.delete(key: key) }
}
