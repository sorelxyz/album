import Foundation
import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollSync
import Security
import Synchronization
import XCTest

/// A keychain that refuses to give a saved password (the user chose Deny, or macOS could not ask) is not a
/// password that the server refused: the engine asks for access, starts no uploads with an empty password,
/// and reads the password again on the next try.
final class KeychainReadTests: XCTestCase {
    /// A keychain fake: throws for the accounts in `refused`, else answers with a fixed password.
    final class FakeKeychain: Sendable {
        let refused = Mutex<Set<String>>([])
        let reads = Mutex<[String]>([])
        /// Whether each read let macOS ask the user, in order.
        let asked = Mutex<[Bool]>([])

        func read(_ account: String, mayAsk: Bool) throws -> String? {
            reads.withLock { $0.append(account) }
            asked.withLock { $0.append(mayAsk) }
            if refused.withLock({ $0.contains(account) }) {
                throw KeyVaultError.unexpectedStatus(errSecAuthFailed)
            }
            return "secret-of-\(account)"
        }
    }

    /// The secret each destination was built with, by id.
    final class BuiltSecrets: Sendable {
        let values = Mutex<[String: String?]>([:])
        subscript(id: String) -> String?? { values.withLock { $0[id] } }
    }

    /// The harness, with `cold` as an S3 destination (it has a saved password) that writes to its local folder.
    private func makeEngine(
        _ h: EngineHarness, keychain: FakeKeychain, secrets: BuiltSecrets, change: (inout EngineTestHooks) -> Void = { _ in }
    ) throws -> Engine {
        h.config.destinations[1] = DestinationSettings(
            id: "cold", kind: .s3, path: h.cold.path, endpoint: "https://s3.example", region: "r", bucket: "b",
            accessKeyID: "AK")
        var hooks = EngineTestHooks(policyFactory: neverPause, idlePoll: .milliseconds(100), keyWorkFactor: 10)
        hooks.readSecret = { try keychain.read($0, mayAsk: $1) }
        change(&hooks)
        return try Engine(
            config: h.config, keyVault: KeyVault(service: "app.roll.keys.enginetests", useDataProtectionKeychain: false),
            destinationFactory: { settings, secret in
                secrets.values.withLock { $0[settings.id] = secret }
                return LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!))
            },
            clock: Date.init, watchCards: false, testHooks: hooks)
    }

    func testARefusedReadAsksForAccessAndStartsNoUploads() async throws {
        let h = try EngineHarness(self)
        let keychain = FakeKeychain()
        keychain.refused.withLock { $0 = ["destination.cold"] }
        let secrets = BuiltSecrets()
        let engine = try makeEngine(h, keychain: keychain, secrets: secrets)
        await engine.start()
        defer { Task { await engine.stop() } }

        let message = Engine.secretReadMessage(destinationID: "cold")
        XCTAssertEqual(
            message,
            "Album cannot read the saved password for Cloud copy 2. Choose Try again, then allow access when macOS asks.")
        XCTAssertTrue(Engine.isSecretReadMessage(message))
        let status = await engine.status()
        XCTAssertEqual(status.health, .attention(message))
        XCTAssertFalse(status.health == .attention(
            Engine.authenticationMessage(destinationID: "cold", kind: .s3, detail: "")), "not a refused key")
        let progress = await engine.backupProgress()
        XCTAssertEqual(progress.pause, .destinationError(id: "cold", message: message))
        // No upload runs with an empty password.
        let workers = await engine.workerIDsForTesting()
        XCTAssertEqual(workers, ["hot"])
        let built = await engine.destination(id: "cold")
        XCTAssertNil(built, "the purge must not delete with an empty password")

        // "Try again" while access is still refused: the same message, no connection with an empty password.
        let refusedTest = try await engine.testDestination(id: "cold")
        XCTAssertFalse(refusedTest.ok)
        XCTAssertEqual(refusedTest.message, message)
        XCTAssertEqual(keychain.reads.withLock { $0.filter { $0 == "destination.cold" }.count }, 2, "read again")
        // The start never asks (a dialog nobody answers must not stop the helper); Try again asks.
        XCTAssertEqual(keychain.asked.withLock { $0 }, [false, true])
    }

    func testTryAgainReadsThePasswordAgainAfterAlwaysAllow() async throws {
        let h = try EngineHarness(self)
        let keychain = FakeKeychain()
        keychain.refused.withLock { $0 = ["destination.cold"] }
        let secrets = BuiltSecrets()
        let engine = try makeEngine(h, keychain: keychain, secrets: secrets)
        await engine.start()
        defer { Task { await engine.stop() } }

        // The user chooses Always Allow, then Try again (a test of the destination).
        keychain.refused.withLock { $0 = [] }
        let result = try await engine.testDestination(id: "cold")
        XCTAssertTrue(result.ok, result.message)
        XCTAssertEqual(secrets["cold"], .some("secret-of-destination.cold"))
        let workers = await engine.workerIDsForTesting()
        XCTAssertEqual(workers, ["cold", "hot"])
        // The clean-up of the start counts as work until it ends.
        try await h.drain(engine, timeout: 10)
        let status = await engine.status()
        XCTAssertEqual(status.health, .safe)
    }

    func testResumeUploadsReadsThePasswordAgain() async throws {
        let h = try EngineHarness(self)
        h.config.uploadsPaused = true
        let keychain = FakeKeychain()
        keychain.refused.withLock { $0 = ["destination.cold"] }
        let secrets = BuiltSecrets()
        let engine = try makeEngine(h, keychain: keychain, secrets: secrets)
        await engine.start()
        defer { Task { await engine.stop() } }

        keychain.refused.withLock { $0 = [] }
        try await engine.setUploadsPaused(false)
        XCTAssertEqual(secrets["cold"], .some("secret-of-destination.cold"))
        let workers = await engine.workerIDsForTesting()
        XCTAssertEqual(workers, ["cold", "hot"])
    }

    /// An older build of Album saved the daily key: the background never asks for it, and "Try again" does, once.
    func testTryAgainAlsoAsksForTheDailyKey() async throws {
        let h = try EngineHarness(self)
        let daily = AgeIdentity.generate()
        h.config.recipients[0] = daily.recipient.bech32
        let isAllowed = Mutex(false), asked = Mutex(0)
        let engine = try makeEngine(h, keychain: FakeKeychain(), secrets: BuiltSecrets()) { hooks in
            hooks.readDailyKey = { mayAsk in
                if mayAsk {
                    asked.withLock { $0 += 1 }
                    isAllowed.withLock { $0 = true }
                }
                guard isAllowed.withLock({ $0 }) else { throw KeyVaultError.unexpectedStatus(errSecAuthFailed) }
                return daily
            }
        }
        await engine.start()
        defer { Task { await engine.stop() } }
        await engine.tendLibrary()
        let before = await engine.ownDailyIdentity()
        XCTAssertNil(before)
        XCTAssertEqual(asked.withLock { $0 }, 0, "the background never asks")

        let result = try await engine.testDestination(id: "cold")
        XCTAssertTrue(result.ok, result.message)
        XCTAssertEqual(asked.withLock { $0 }, 1)
        let after = await engine.ownDailyIdentity()
        XCTAssertEqual(after?.bech32, daily.bech32)
        _ = try await engine.testDestination(id: "cold")
        XCTAssertEqual(asked.withLock { $0 }, 1, "macOS asks only while it refuses")
    }

    func testNoSavedPasswordIsNotARefusedRead() async throws {
        let h = try EngineHarness(self)
        h.config.destinations[1] = DestinationSettings(
            id: "cold", kind: .s3, path: h.cold.path, endpoint: "https://s3.example", region: "r", bucket: "b",
            accessKeyID: "AK")
        var hooks = EngineTestHooks(policyFactory: neverPause, idlePoll: .milliseconds(100), keyWorkFactor: 10)
        hooks.readSecret = { (_: String, _: Bool) -> String? in nil }
        let engine = try Engine(
            config: h.config, keyVault: KeyVault(service: "app.roll.keys.enginetests", useDataProtectionKeychain: false),
            destinationFactory: { settings, _ in LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!)) },
            clock: Date.init, watchCards: false, testHooks: hooks)
        await engine.start()
        defer { Task { await engine.stop() } }
        let workers = await engine.workerIDsForTesting()
        XCTAssertEqual(workers, ["cold", "hot"])
        // The clean-up of the start counts as work until it ends.
        try await h.drain(engine, timeout: 10)
        let status = await engine.status()
        XCTAssertEqual(status.health, .safe)
    }
}
