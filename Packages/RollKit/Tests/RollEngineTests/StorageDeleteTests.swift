import Foundation
import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import Synchronization
import XCTest

/// Permanent deletes by what the place can do: a place with a delete lock waits for the pasted key, one without is
/// emptied with its own key. The place `cold` as an old config has it (nothing saved about a lock) counts as locked.
final class StorageDeleteTests: XCTestCase {
    /// A folder that plays a place of any kind, and answers a delete like that place.
    private final class Place: Destination {
        let id: String
        let folder: LocalFolderDestination
        let answers: Answers
        init(_ settings: DestinationSettings, _ answers: Answers) {
            id = settings.id
            folder = LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!))
            self.answers = answers
        }
        func upload(
            _ request: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
            progress: @escaping @Sendable (TransferProgress) -> Void
        ) async throws {
            try await folder.upload(request, resume: resume, saveResume: saveResume, progress: progress)
        }
        func verify(_ request: UploadRequest) async throws -> Bool { try await folder.verify(request) }
        func list(prefix: String) async throws -> [RemoteObject] { try await folder.list(prefix: prefix) }
        func download(key: String, to local: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
            try await folder.download(key: key, to: local, progress: progress)
        }
        func checkConnection() async throws { try await folder.checkConnection() }
        func delete(key: String) async throws {
            answers.calls.withLock { $0.append("\(id) \(key)") }
            let scripted = answers.script.withLock { script -> [DestinationError?] in
                guard let next = script[id]?.first else { return [] }
                script[id]?.removeFirst()
                return [next]
            }
            if let error = scripted.isEmpty ? answers.error.withLock({ $0[id] }) : scripted[0] { throw error }
            try await folder.delete(key: key)
        }
    }

    private final class Answers: Sendable {
        let error = Mutex<[String: DestinationError]>([:])
        /// The answers to the first deletes of a place, nil for "done". After them `error` counts.
        let script = Mutex<[String: [DestinationError?]]>([:])
        let calls = Mutex<[String]>([])
    }

    private struct Setup {
        var h: EngineHarness
        var engine: Engine
        var answers: Answers
        var clock: TestClock
        var removal: ScriptedRemoval
        var asset: Int64

        func rows(_ id: String) throws -> [RemoteDeletion] {
            try engine.catalog.remoteDeletions().filter { $0.destinationID == id }
        }
        /// The files of the photo that are still on the place.
        func files(_ id: String) throws -> Int {
            let folder = id == "hot" ? h.hot : h.cold
            return try engine.catalog.jobs(assetID: asset).filter { $0.destinationID == id }
                .filter { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0.remoteKey).path) }.count
        }
    }

    /// One photo on both places, then deleted for good. The places are asked once a catalog copy there knows the deletion.
    private func purged(
        hot: DestinationSettings, cold: DestinationSettings, refusing: [String: DestinationError] = [:],
        script: [String: [DestinationError?]] = [:]
    ) async throws -> (Setup, PurgeResult) {
        let h = try EngineHarness(self)
        var places = [hot, cold]
        places[0].path = h.hot.path
        places[1].path = h.cold.path
        h.config.destinations = places
        let answers = Answers()
        answers.error.withLock { $0 = refusing }
        answers.script.withLock { $0 = script }
        let clock = TestClock()
        let removal = ScriptedRemoval()
        let trash = TrashRecorder(folder: h.root.appendingPathComponent("Trash", isDirectory: true))
        // No tick runs the deletes: the second purge does, so its result is known.
        var hooks = EngineTestHooks(policyFactory: neverPause, idlePoll: .milliseconds(100), tick: .seconds(3600))
        hooks.trashItem = { try trash.trash($0) }
        hooks.removalDestination = { settings, key, secret in removal.connect(settings, key, secret) }
        let engine = try Engine(
            config: h.config, keyVault: KeyVault(service: "app.roll.keys.enginetests", useDataProtectionKeychain: false),
            destinationFactory: { settings, _ in Place(settings, answers) }, clock: clock.now, watchCards: false,
            testHooks: hooks)
        addTeardownBlock { await engine.stop() }
        Task { await engine.start() }
        try await h.importCard(h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.drain(engine)
        let id = try XCTUnwrap(engine.catalog.search(SearchQuery()).first?.id)
        let setup = Setup(h: h, engine: engine, answers: answers, clock: clock, removal: removal, asset: id)
        XCTAssertEqual(try setup.files("hot"), 2)
        XCTAssertEqual(try setup.files("cold"), 2)
        try await engine.deleteAssets(ids: [id])
        let purge = try await engine.purgeDeleted(ids: [id])
        XCTAssertEqual(answers.calls.withLock { $0 }, [], "no catalog copy knows the deletion yet")
        try await h.drain(engine)
        let second = try await engine.purgeDeleted(ids: [])
        return (setup, PurgeResult(
            purged: purge.purged, skipped: purge.skipped, failed: purge.failed + second.failed,
            message: purge.message ?? second.message))
    }

    private let sftp = DestinationSettings(id: "hot", kind: .sftp, host: "h.example.test", username: "u", hostKey: "ssh-ed25519 AAAA")
    private func bucket(_ id: String, lock: Bool?) -> DestinationSettings {
        DestinationSettings(id: id, kind: .s3, endpoint: "https://s3.example.test", bucket: "b-\(id)", deleteLock: lock)
    }

    /// An old config has no word about a lock.
    func testAColdBucketWithNothingSavedAboutALockWaitsForTheKey() async throws {
        let (s, result) = try await purged(hot: sftp, cold: bucket("cold", lock: nil))
        XCTAssertEqual(result, PurgeResult(purged: 1, skipped: 0, failed: 0, message: nil))
        XCTAssertEqual(try s.files("hot"), 0)
        XCTAssertEqual(try s.files("cold"), 2, "never deleted with the stored key")
        XCTAssertEqual(try s.rows("cold").map(\.status), [.pending, .pending])
        XCTAssertFalse(s.answers.calls.withLock { $0 }.contains { $0.hasPrefix("cold") })
        var status = await s.engine.ovhRemovalStatus()
        XCTAssertEqual([status.ready, status.waiting], [0, 2])

        // Also not after the lock ended: that is the pasted key's work.
        s.clock.advance(by: 8 * 86_400)
        _ = try await s.engine.purgeDeleted(ids: [])
        XCTAssertFalse(s.answers.calls.withLock { $0 }.contains { $0.hasPrefix("cold") })
        status = await s.engine.ovhRemovalStatus()
        XCTAssertEqual([status.ready, status.waiting], [2, 0])
        let removed = try await s.engine.removeFromOVH(accessKeyID: "k", secret: "s")
        XCTAssertEqual(removed.removed, 2)
        XCTAssertEqual(try s.rows("cold").map(\.status), [.done, .done])
    }

    func testABucketWithoutALockIsEmptiedWithItsOwnKey() async throws {
        let (s, result) = try await purged(hot: sftp, cold: bucket("cold", lock: false))
        XCTAssertEqual(result, PurgeResult(purged: 1, skipped: 0, failed: 0, message: nil))
        XCTAssertEqual(try s.files("hot"), 0)
        XCTAssertEqual(try s.files("cold"), 0)
        XCTAssertEqual(try s.rows("cold").map(\.status), [.done, .done])
        XCTAssertEqual(s.removal.credentials, [], "no pasted key")
        let status = await s.engine.ovhRemovalStatus()
        XCTAssertEqual(status, .none)
    }

    func testTheFirstPlaceCanHaveTheLock() async throws {
        let (s, _) = try await purged(hot: bucket("hot", lock: true), cold: bucket("cold", lock: false))
        XCTAssertEqual(try s.files("hot"), 2)
        XCTAssertEqual(try s.files("cold"), 0)
        XCTAssertEqual(try s.rows("hot").map(\.status), [.pending, .pending])
        s.clock.advance(by: 8 * 86_400)
        let removed = try await s.engine.removeFromOVH(accessKeyID: "k", secret: "s")
        XCTAssertEqual(removed.removed, 2)
        XCTAssertEqual(s.removal.credentials.map(\.destinationID), ["hot"])
    }

    /// The bucket has a lock that nobody told the app about: the row waits for the bucket's own time.
    func testAnUnexpectedLockWaitsForItsOwnTime() async throws {
        let until = Date().addingTimeInterval(20 * 86_400)
        let (s, result) = try await purged(
            hot: sftp, cold: bucket("cold", lock: false), refusing: ["cold": .locked(until: until)])
        XCTAssertEqual(result.failed, 2)
        XCTAssertEqual(try s.rows("cold").map(\.status), [.pending, .pending])
        for row in try s.rows("cold") { XCTAssertEqual(row.eligibleAt.timeIntervalSince(until), 0, accuracy: 1) }
        // Not asked again before that.
        let asked = s.answers.calls.withLock { $0.count }
        _ = try await s.engine.purgeDeleted(ids: [])
        XCTAssertEqual(s.answers.calls.withLock { $0.count }, asked)
        s.answers.error.withLock { $0 = [:] }
        s.clock.advance(by: 21 * 86_400)
        _ = try await s.engine.purgeDeleted(ids: [])
        XCTAssertEqual(try s.files("cold"), 0)
    }

    /// The bucket has no lock, but its key may not delete: the user can paste another key, as for a locked place.
    func testAKeyThatMayNotDeleteLetsTheUserPasteAnotherOne() async throws {
        let (s, result) = try await purged(
            hot: sftp, cold: bucket("cold", lock: false), refusing: ["cold": .accessDenied])
        XCTAssertEqual(result, PurgeResult(purged: 1, skipped: 0, failed: 0, message: nil), "the sheet tells the rest")
        XCTAssertEqual(try s.rows("cold").map(\.status), [.pending, .pending])
        XCTAssertEqual(s.answers.calls.withLock { $0 }.filter { $0.hasPrefix("cold") }.count, 1, "one refusal says it all")
        var status = await s.engine.ovhRemovalStatus()
        XCTAssertEqual(status, OVHRemovalStatus(ready: 2, waiting: 0, nextReadyDate: nil, refusingPlaces: ["cold"]))

        // The pasted key is refused too: the files stay in the list.
        s.removal.script([.failure(.accessDenied)])
        var removed = try await s.engine.removeFromOVH(accessKeyID: "k", secret: "s")
        XCTAssertEqual([removed.removed, removed.failed], [0, 1])
        XCTAssertTrue(removed.message?.hasSuffix("Nothing else was removed.") == true, removed.message ?? "")
        s.removal.script([.failure(.unreachable("no route")), .failure(.unreachable("no route"))])
        removed = try await s.engine.removeFromOVH(accessKeyID: "k", secret: "s")
        XCTAssertEqual([removed.removed, removed.failed], [0, 2])
        status = await s.engine.ovhRemovalStatus()
        XCTAssertEqual(status.ready, 2)

        removed = try await s.engine.removeFromOVH(accessKeyID: "k", secret: "s")
        XCTAssertEqual([removed.removed, removed.failed], [2, 0])
        XCTAssertEqual(Set(s.removal.credentials.map(\.destinationID)), ["cold"])
        XCTAssertEqual(try s.rows("cold").map(\.status), [.done, .done])
        status = await s.engine.ovhRemovalStatus()
        XCTAssertEqual(status, .none)
    }

    /// The key loses its right in the middle of a purge: what the purge did before stays as it is.
    func testARefusalKeepsWhatTheSamePurgeDidBefore() async throws {
        var (s, _) = try await purged(
            hot: sftp, cold: bucket("cold", lock: false), script: ["cold": [nil, .accessDenied]])
        var rows = try s.rows("cold")
        XCTAssertEqual(rows.map(\.status), [.done, .pending], "a deleted file does not wait again")
        XCTAssertNil(rows[0].lastError)
        XCTAssertEqual(try s.files("cold"), 1)
        let status = await s.engine.ovhRemovalStatus()
        XCTAssertEqual(status, OVHRemovalStatus(ready: 1, waiting: 0, nextReadyDate: nil, refusingPlaces: ["cold"]))

        // A file that the place keeps until a date is not asked for before that date.
        let until = Date().addingTimeInterval(20 * 86_400)
        (s, _) = try await purged(
            hot: sftp, cold: bucket("cold", lock: false), script: ["cold": [.locked(until: until), .accessDenied]])
        rows = try s.rows("cold")
        XCTAssertEqual(rows.map(\.status), [.pending, .pending])
        XCTAssertEqual(rows[0].eligibleAt.timeIntervalSince(until), 0, accuracy: 1)
        XCTAssertLessThan(rows[1].eligibleAt, until)
        XCTAssertTrue(rows[1].lastError?.hasPrefix(Engine.keyRefusedMarker) == true, rows[1].lastError ?? "")
    }

    /// The user gave the stored key the right meanwhile: the next purge uses it.
    func testAKeyThatMayDeleteLaterIsUsedAgain() async throws {
        let (s, _) = try await purged(
            hot: sftp, cold: bucket("cold", lock: false), refusing: ["cold": .accessDenied])
        s.answers.error.withLock { $0 = [:] }
        _ = try await s.engine.purgeDeleted(ids: [])
        XCTAssertEqual(try s.rows("cold").map(\.status), [.done, .done])
        XCTAssertEqual(try s.files("cold"), 0)
        XCTAssertEqual(s.removal.credentials, [])
    }

    func testTheKeyOfOneLockedPlaceIsNotUsedUpAtTheOther() async throws {
        let (s, _) = try await purged(hot: bucket("hot", lock: true), cold: bucket("cold", lock: true))
        // Nothing goes on its own here, so the first try makes the catalog copy that knows the deletion.
        s.clock.advance(by: 8 * 86_400)
        let early = try await s.engine.removeFromOVH(accessKeyID: "k", secret: "s")
        XCTAssertEqual([early.removed, early.failed], [0, 0])
        XCTAssertTrue(early.message?.hasPrefix("4 files wait until a new copy") == true, early.message ?? "")
        try await s.h.drain(s.engine)
        s.removal.script([.failure(.accessDenied)])
        let result = try await s.engine.removeFromOVH(accessKeyID: "k", secret: "s")
        XCTAssertEqual([result.removed, result.failed], [2, 1], "the place that takes the key is emptied")
        XCTAssertTrue(result.message?.contains("refused this key") == true, result.message ?? "")
        let pending = try s.engine.catalog.remoteDeletions().filter { $0.status == .pending }
        XCTAssertEqual(pending.count, 2)
        XCTAssertEqual(Set(pending.map(\.destinationID)).count, 1)
    }
}
