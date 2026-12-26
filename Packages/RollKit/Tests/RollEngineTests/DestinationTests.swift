import Foundation
import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import Synchronization
import XCTest

/// An SFTP stand-in that presents a host key and records the settings it was built with.
final class FakeSFTP: Destination, HostKeyFetching {
    let id: String
    let pinnedKey: String?
    let counter: CallCounter?
    static let presented = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeHostKeyForTests"
    init(id: String, pinnedKey: String?, counter: CallCounter? = nil) {
        self.id = id
        self.pinnedKey = pinnedKey
        self.counter = counter
    }
    func fetchHostKey() async throws -> String { Self.presented }
    func upload(
        _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws { throw DestinationError.unreachable("fake") }
    func verify(_ r: UploadRequest) async throws -> Bool { false }
    func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {}
    func list(prefix: String) async throws -> [RemoteObject] { [] }
    func checkConnection() async throws {
        counter?.add("checkConnection")
        guard pinnedKey == Self.presented else { throw DestinationError.misconfigured("host key not pinned") }
    }
}

/// A destination that stores nothing and always rejects the checksum, like S3 refusing a wrong CRC.
final class RejectingDestination: Destination {
    let id: String
    init(id: String) { self.id = id }
    func upload(
        _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        progress(TransferProgress(bytesDone: 0, bytesTotal: r.byteCount))
        throw DestinationError.verificationMismatch
    }
    func verify(_ r: UploadRequest) async throws -> Bool { false }
    func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {}
    func list(prefix: String) async throws -> [RemoteObject] { [] }
    func checkConnection() async throws {}
}

final class DestinationTests: XCTestCase {
    func testRepeatedChecksumRejectionNeedsAttentionAfterThreeTries() async throws {
        let h = try EngineHarness(self)
        // Each clock reading is an hour later, so every back-off is over at the next look.
        let ticks = Mutex(0)
        let clock: @Sendable () -> Date = {
            Date().addingTimeInterval(Double(ticks.withLock { $0 += 1; return $0 }) * 3600)
        }
        let engine = try h.makeEngine(
            destination: { settings, _ in
                settings.id == "cold"
                    ? RejectingDestination(id: settings.id) as any Destination
                    : LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!))
            },
            clock: clock)
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        let catalog = engine.catalog
        try await h.wait(timeout: 60, "the cold original to need attention") {
            try catalog.allJobs().contains { $0.destinationID == "cold" && $0.role == .original && $0.needsAttention }
        }
        let job = try XCTUnwrap(catalog.allJobs().first { $0.destinationID == "cold" && $0.role == .original })
        XCTAssertEqual(job.attempts, 3)
        XCTAssertEqual(job.lastError, "\(URL(fileURLWithPath: job.localFile).lastPathComponent): drive copy 2 rejected the checksum 3 times")
        let status = await engine.status()
        guard case .attention = status.health else { return XCTFail("expected attention, got \(status.health)") }
    }

    /// The first test shows the server's key and pins nothing; only "Trust this server" (a save with the
    /// key) pins it, and only then does a test log in (final review I5).
    func testFirstConnectionTestShowsTheKeyAndTrustPinsIt() async throws {
        let h = try EngineHarness(self)
        h.config.destinations = []
        let built = Mutex<[DestinationSettings]>([])
        let counter = CallCounter()
        let engine = try h.makeEngine(keyVault: h.ownVault(self), destination: { settings, _ in
            built.withLock { $0.append(settings) }
            return FakeSFTP(id: settings.id, pinnedKey: settings.hostKey, counter: counter)
        })
        let settings = DestinationSettings(id: "hot", kind: .sftp, host: "u1.example.net", port: 23, username: "u1", path: "roll")
        try await engine.saveDestination(settings, secret: "pw")
        let fingerprint = try XCTUnwrap(HostKeyFingerprint.sha256(openSSHPublicKey: FakeSFTP.presented))

        let first = try await engine.testDestination(id: "hot")

        XCTAssertFalse(first.ok)
        XCTAssertTrue(first.needsTrust)
        XCTAssertEqual(first.presentedHostKey, FakeSFTP.presented)
        XCTAssertEqual(first.hostKeyFingerprint, fingerprint)
        XCTAssertEqual(first.message, Engine.trustMessage(fingerprint))
        XCTAssertEqual(counter.count("checkConnection"), 0, "no login before the user trusts the key")
        var saved = try EngineConfig.load(from: h.appSupport.appendingPathComponent("config.json"))
        XCTAssertNil(saved.destinations.first?.hostKey, "nothing is pinned before the user trusts the key")

        // "Trust this server": the app saves the destination with the key it showed.
        var trusted = settings
        trusted.hostKey = first.presentedHostKey
        try await engine.saveDestination(trusted, secret: nil)
        let result = try await engine.testDestination(id: "hot")

        XCTAssertTrue(result.ok, result.message)
        XCTAssertNil(result.presentedHostKey)
        XCTAssertEqual(result.hostKeyFingerprint, fingerprint)
        XCTAssertEqual(counter.count("checkConnection"), 1)
        saved = try EngineConfig.load(from: h.appSupport.appendingPathComponent("config.json"))
        XCTAssertEqual(saved.destinations.first?.hostKey, FakeSFTP.presented)
        // The one instance for "hot" was rebuilt with the pinned key.
        XCTAssertEqual(built.withLock { $0.last?.hostKey }, FakeSFTP.presented)

        // A key that is not an OpenSSH public key is refused.
        var invalid = settings
        invalid.hostKey = "not a key"
        do {
            try await engine.saveDestination(invalid, secret: nil)
            XCTFail("an invalid key must be refused")
        } catch {}

        // Saving the same server again keeps the pinned key; another host drops it.
        try await engine.saveDestination(
            DestinationSettings(id: "hot", kind: .sftp, host: "u1.example.net", port: 23, username: "u2", path: "roll"),
            secret: nil)
        XCTAssertEqual(built.withLock { $0.last?.hostKey }, FakeSFTP.presented)
        try await engine.saveDestination(
            DestinationSettings(id: "hot", kind: .sftp, host: "u9.example.net", port: 23, username: "u2", path: "roll"),
            secret: nil)
        XCTAssertNil(built.withLock { $0.last?.hostKey })
    }

    /// A secret is not kept for settings that could not be saved (final review minor).
    func testASecretIsRolledBackWhenTheConfigCannotBeSaved() async throws {
        let h = try EngineHarness(self)
        let vault = KeyVault(service: "app.roll.keys.enginetests.\(UUID().uuidString)", useDataProtectionKeychain: false)
        addTeardownBlock { try? vault.delete(account: Engine.secretAccount("hot")) }
        let engine = try h.makeEngine(keyVault: vault, destination: { settings, _ in
            FakeSFTP(id: settings.id, pinnedKey: settings.hostKey)
        })
        let sftp = DestinationSettings(id: "hot", kind: .sftp, host: "u1.example.net", port: 23, username: "u1", path: "roll")
        try await engine.saveDestination(sftp, secret: "first-password")
        XCTAssertEqual(try vault.secret(account: Engine.secretAccount("hot")), "first-password")

        // config.json cannot be written: it is a folder now.
        let config = h.appSupport.appendingPathComponent("config.json")
        try FileManager.default.removeItem(at: config)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        do {
            try await engine.saveDestination(sftp, secret: "second-password")
            XCTFail("the save must fail")
        } catch {}
        XCTAssertEqual(try vault.secret(account: Engine.secretAccount("hot")), "first-password")

        // A destination that never had a secret has none after a failed save.
        let cold = DestinationSettings(id: "cold", kind: .s3, endpoint: "e", region: "r", bucket: "b", accessKeyID: "k")
        do {
            try await engine.saveDestination(cold, secret: "s3-secret")
            XCTFail("the save must fail")
        } catch {}
        XCTAssertNil(try vault.secret(account: Engine.secretAccount("cold")))
    }

    func testInvalidDestinationIsRefused() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        do {
            try await engine.saveDestination(DestinationSettings(id: "cold", kind: .s3, bucket: "b"), secret: nil)
            XCTFail("expected an error")
        } catch let error as EngineError {
            guard case .invalidDestination = error else { return XCTFail("\(error)") }
        }
    }
}
