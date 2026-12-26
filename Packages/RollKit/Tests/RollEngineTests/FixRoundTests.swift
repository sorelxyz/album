import Foundation
import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import Synchronization
import XCTest

/// Counts calls on a fake SFTP destination.
final class CallCounter: Sendable {
    private let counts = Mutex<[String: Int]>([:])
    func add(_ name: String) { counts.withLock { $0[name, default: 0] += 1 } }
    func count(_ name: String) -> Int { counts.withLock { $0[name] ?? 0 } }
}

/// An SFTP stand-in: presents a host key (after `fetchDelay`), counts calls, stores nothing.
final class CountingSFTP: Destination, HostKeyFetching {
    let id: String
    let counter: CallCounter
    let fetchDelay: Duration
    init(id: String, counter: CallCounter, fetchDelay: Duration = .zero) {
        self.id = id
        self.counter = counter
        self.fetchDelay = fetchDelay
    }
    func fetchHostKey() async throws -> String {
        counter.add("fetchHostKey")
        try await Task.sleep(for: fetchDelay)
        return FakeSFTP.presented
    }
    func upload(
        _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        counter.add("upload")
        throw DestinationError.unreachable("fake")
    }
    func verify(_ r: UploadRequest) async throws -> Bool { counter.add("verify"); return false }
    func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
        counter.add("download")
    }
    func list(prefix: String) async throws -> [RemoteObject] { counter.add("list"); return [] }
    func checkConnection() async throws { counter.add("checkConnection") }
}

/// Uploads nothing; its verify ignores cancellation and returns after 30 s.
final class HungVerifyDestination: Destination {
    let id: String
    init(id: String) { self.id = id }
    func upload(
        _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        progress(TransferProgress(bytesDone: r.byteCount, bytesTotal: r.byteCount))
    }
    func verify(_ r: UploadRequest) async throws -> Bool {
        // Ignores cancellation, like a call stuck in a library that never checks it.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().asyncAfter(deadline: .now() + 30) { continuation.resume() }
        }
        return false
    }
    func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {}
    func list(prefix: String) async throws -> [RemoteObject] { [] }
    func checkConnection() async throws {}
}

final class FixRoundTests: XCTestCase {
    private func cardFiles(_ card: MountedVolume) -> [String] {
        regularFiles(under: card.url).map { ($0 as NSString).lastPathComponent }
    }

    // MARK: C1

    func testChangingDestinationLocationResetsVerification() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let card = try h.makeCard(names: ["P1000001.RW2"])
        let cardID = try await h.importCard(card, into: engine)
        try await h.drain(engine)
        let asset = try XCTUnwrap(engine.catalog.search(SearchQuery()).first)
        XCTAssertTrue(try engine.catalog.isFullyBackedUp(assetID: asset.id!, destinationIDs: ["hot", "cold"]))

        // hot now points at an empty folder under the same id.
        let moved = h.root.appendingPathComponent("hot-moved", isDirectory: true)
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        try await engine.saveDestination(DestinationSettings(id: "hot", kind: .local, path: moved.path), secret: nil)

        XCTAssertFalse(try engine.catalog.isFullyBackedUp(assetID: asset.id!, destinationIDs: ["hot", "cold"]))
        let refused = try await engine.cleanCard(cardID: cardID, includeOlderBackedUp: true)
        if refused.deleted == 0 {
            XCTAssertEqual(refused, CleanResult(deleted: 0, refused: 1, skippedNotKept: 0))
            XCTAssertEqual(cardFiles(card), ["P1000001.RW2"])
        } else {
            // Only allowed if the new place already verified (it cannot this fast: it is empty).
            XCTFail("the card file was deleted before the new location verified")
        }

        // The new place gets its own copy (a new key: the old staging file was released) and verifies.
        let catalog = engine.catalog
        try await h.wait(timeout: 60, "the moved hot destination to verify") {
            try catalog.isFullyBackedUp(assetID: asset.id!, destinationIDs: ["hot", "cold"])
        }
        let files = regularFiles(under: moved)
        let original = try XCTUnwrap(files.first { $0.hasSuffix(".age") && !$0.hasSuffix(".json.age") && !$0.hasPrefix("catalog/") && !$0.hasPrefix("keys/") }, "\(files)")
        XCTAssertFalse(original.contains(asset.remoteID), "a re-made ciphertext never reuses the old key")
        XCTAssertTrue(files.contains(String(original.dropLast(4)) + ".json.age"), "\(files)")
        let plain = h.root.appendingPathComponent("moved-plain")
        try Age.decrypt(file: moved.appendingPathComponent(original), to: plain, identities: [h.daily])
        XCTAssertEqual(try sha256Hex(of: plain), asset.contentHash)

        let cleaned = try await engine.cleanCard(cardID: cardID, includeOlderBackedUp: true)
        XCTAssertEqual(cleaned, CleanResult(deleted: 1, refused: 0, skippedNotKept: 0))
    }

    func testMovedDestinationWithTheSameObjectsIsVerifiedAgainWithoutUpload() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        try await h.drain(engine)
        let asset = try XCTUnwrap(engine.catalog.search(SearchQuery()).first)
        let before = try engine.catalog.jobs(assetID: asset.id!).filter { $0.destinationID == "hot" }

        // The user moved the folder: same objects, new path.
        let moved = h.root.appendingPathComponent("hot-moved", isDirectory: true)
        try FileManager.default.moveItem(at: h.hot, to: moved)
        try await engine.saveDestination(DestinationSettings(id: "hot", kind: .local, path: moved.path), secret: nil)
        XCTAssertFalse(try engine.catalog.isFullyBackedUp(assetID: asset.id!, destinationIDs: ["hot", "cold"]))

        let catalog = engine.catalog
        try await h.wait(timeout: 60, "the moved objects to verify again") {
            try catalog.isFullyBackedUp(assetID: asset.id!, destinationIDs: ["hot", "cold"])
        }
        let after = try engine.catalog.jobs(assetID: asset.id!).filter { $0.destinationID == "hot" }
        XCTAssertEqual(after.map(\.remoteKey), before.map(\.remoteKey), "same keys: verified, not uploaded again")
        XCTAssertTrue(after.allSatisfy { $0.status == .verified })
    }

    // MARK: I1

    func testDestinationAddedAfterFirstBackupVerifies() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        try await h.drain(engine)
        XCTAssertEqual(regularFiles(under: h.staging), [], "staging is released")
        let asset = try XCTUnwrap(engine.catalog.search(SearchQuery()).first)

        let extra = h.root.appendingPathComponent("extra", isDirectory: true)
        try FileManager.default.createDirectory(at: extra, withIntermediateDirectories: true)
        try await engine.saveDestination(DestinationSettings(id: "extra", kind: .local, path: extra.path), secret: nil)
        let catalog = engine.catalog
        try await h.wait(timeout: 60, "the added destination to verify") {
            try catalog.isFullyBackedUp(assetID: asset.id!, destinationIDs: ["hot", "cold", "extra"])
        }
        let jobs = try engine.catalog.jobs(assetID: asset.id!)
        let extraJobs = jobs.filter { $0.destinationID == "extra" }
        XCTAssertEqual(extraJobs.count, 2)
        XCTAssertTrue(extraJobs.allSatisfy { !$0.remoteKey.contains(asset.remoteID) }, "new ciphertext, new key")
        let stems = Set(extraJobs.map { ($0.remoteKey as NSString).lastPathComponent.components(separatedBy: ".")[0] })
        XCTAssertEqual(stems.count, 1, "original and sidecar share one id")
        XCTAssertTrue(jobs.filter { $0.destinationID != "extra" }.allSatisfy { $0.remoteKey.contains(asset.remoteID) })
        try await h.drain(engine)
        XCTAssertEqual(regularFiles(under: h.staging), [])
    }

    // MARK: I2

    func testChangedLocalCopyIsNotEncrypted() async throws {
        let h = try EngineHarness(self)
        h.config.destinations = []
        let engine = try h.makeEngine()
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        let asset = try XCTUnwrap(engine.catalog.search(SearchQuery()).first)

        // Same size, one byte different.
        let handle = try FileHandle(forUpdating: URL(fileURLWithPath: asset.localPath!))
        try handle.seek(toOffset: 1_000_000)
        let old = try XCTUnwrap(handle.readData(ofLength: 1).first)
        try handle.seek(toOffset: 1_000_000)
        handle.write(Data([old ^ 0x01]))
        try handle.close()

        try await engine.saveDestination(DestinationSettings(id: "hot", kind: .local, path: h.hot.path), secret: nil)
        try await engine.saveDestination(DestinationSettings(id: "cold", kind: .local, path: h.cold.path), secret: nil)
        try await h.wait(timeout: 30, "the attention message") {
            if case .attention(let message) = await engine.status().health {
                return message == "P1000001.RW2: the local copy changed since import"
            }
            return false
        }
        XCTAssertEqual(try engine.catalog.jobs(assetID: asset.id!), [])
        // Each save starts a reconcile; one may still be reading the original (its `.partial`) when the
        // other reported the change. None keeps a staged file.
        try await h.wait(timeout: 30, "no staged original") {
            regularFiles(under: h.staging).filter { !$0.hasPrefix("catalog-") }.isEmpty
        }
        XCTAssertEqual(try engine.catalog.jobs(assetID: asset.id!), [])
    }

    // MARK: I3

    func testSFTPWaitsForATrustedHostKey() async throws {
        let h = try EngineHarness(self)
        h.config.destinations = [DestinationSettings(id: "hot", kind: .sftp, host: "u1.example.net", port: 23, username: "u1", path: "roll")]
        let counter = CallCounter()
        let engine = try h.makeEngine(destination: { settings, _ in CountingSFTP(id: settings.id, counter: counter) })
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        try await Task.sleep(for: .milliseconds(800))

        XCTAssertEqual(counter.count("upload"), 0)
        XCTAssertEqual(counter.count("verify"), 0)
        XCTAssertEqual(counter.count("list"), 0)
        let progress = await engine.backupProgress()
        XCTAssertEqual(progress.pause, .destinationError(id: "hot", message: UploadWorker.untrustedHostMessage))

        // The test shows the key; the uploads still wait for the user's trust.
        let shown = try await engine.testDestination(id: "hot")
        XCTAssertFalse(shown.ok)
        let key = try XCTUnwrap(shown.presentedHostKey)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(counter.count("upload"), 0)
        XCTAssertEqual(counter.count("checkConnection"), 0)

        var trusted = h.config.destinations[0]
        trusted.hostKey = key
        try await engine.saveDestination(trusted, secret: nil)
        let result = try await engine.testDestination(id: "hot")
        XCTAssertTrue(result.ok, result.message)
        try await h.wait(timeout: 30, "uploads after the host key is trusted") { counter.count("upload") > 0 }
    }

    // MARK: I4

    func testConcurrentKeySetupIsRefused() async throws {
        let h = try EngineHarness(self, withKeys: false)
        let service = "app.roll.keys.enginetests.\(UUID().uuidString)"
        let vault = KeyVault(service: service, useDataProtectionKeychain: false)
        addTeardownBlock {
            try? vault.delete(account: KeyVault.dailyIdentityAccount)
            try? vault.delete(account: Engine.pendingKeysAccount)
        }
        let engine = try h.makeEngine(keyVault: vault, keyWorkFactor: 16)

        func attempt(_ passphrase: String) async -> Result<RecoveryKit, any Error> {
            do { return .success(try await engine.setupKeys(passphrase: passphrase)) } catch { return .failure(error) }
        }
        async let first = attempt("one")
        async let second = attempt("two")
        let results = await [first, second]

        let successes = results.compactMap { try? $0.get() }
        XCTAssertEqual(successes.count, 1)
        let failures = results.compactMap { result -> EngineError? in
            if case .failure(let error) = result { return error as? EngineError }
            return nil
        }
        XCTAssertEqual(failures, [.keySetupInProgress])
        try await engine.confirmRecoveryKey(recoveryRecipient: successes[0].recoveryRecipient)
        let saved = try EngineConfig.load(from: h.appSupport.appendingPathComponent("config.json"))
        XCTAssertEqual(saved.recipients, [successes[0].dailyRecipient, successes[0].recoveryRecipient])
        for id in ["hot", "cold"] {
            XCTAssertEqual(try engine.catalog.jobs(destinationID: id, role: .key).count, 1)
        }
    }

    // MARK: I5

    func testConcurrentSavesKeepOneWorkerPerDestination() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        try await Task.sleep(for: .milliseconds(100))
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<6 {
                let folder = h.root.appendingPathComponent("hot-\(index)", isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                group.addTask {
                    try await engine.saveDestination(DestinationSettings(id: "hot", kind: .local, path: folder.path), secret: nil)
                }
            }
            try await group.waitForAll()
        }
        let ids = await engine.workerIDsForTesting()
        XCTAssertEqual(ids, ["cold", "hot"])
    }

    func testHostKeyIsNotPinnedToALocationChangedDuringTheTest() async throws {
        let h = try EngineHarness(self)
        h.config.destinations = [DestinationSettings(id: "hot", kind: .sftp, host: "u1.example.net", port: 23, username: "u1", path: "roll")]
        let counter = CallCounter()
        let engine = try h.makeEngine(destination: { settings, _ in
            CountingSFTP(id: settings.id, counter: counter, fetchDelay: .milliseconds(300))
        })
        async let test = engine.testDestination(id: "hot")
        try await Task.sleep(for: .milliseconds(50))
        try await engine.saveDestination(
            DestinationSettings(id: "hot", kind: .sftp, host: "u9.example.net", port: 23, username: "u9", path: "roll"),
            secret: nil)
        _ = try await test

        let saved = try EngineConfig.load(from: h.appSupport.appendingPathComponent("config.json"))
        let hot = try XCTUnwrap(saved.destinations.first { $0.id == "hot" })
        XCTAssertEqual(hot.host, "u9.example.net")
        XCTAssertNil(hot.hostKey, "the key of u1 must not be pinned to u9")
        let ids = await engine.workerIDsForTesting()
        XCTAssertEqual(ids, ["hot"])
    }

    // MARK: I6

    func testHungVerifyDoesNotStopTheWorker() async throws {
        let h = try EngineHarness(self)
        let card = try h.makeCard(names: ["P1000001.RW2"])
        let engine = try h.makeEngine(
            destination: { settings, _ in
                settings.id == "cold"
                    ? HungVerifyDestination(id: settings.id) as any Destination
                    : LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!))
            },
            watchdog: WatchdogTimings(firstByte: .milliseconds(200), stall: .milliseconds(200), tick: .milliseconds(20)))
        try await h.importCard(card, into: engine)
        let catalog = engine.catalog
        try await h.wait(timeout: 20, "every cold job to be tried") {
            let cold = try catalog.allJobs().filter { $0.destinationID == "cold" }
            return cold.count >= 3 && cold.allSatisfy { $0.attempts >= 1 }
        }
    }
}
