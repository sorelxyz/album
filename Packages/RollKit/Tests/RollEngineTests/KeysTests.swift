import Foundation
import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import XCTest

final class KeysTests: XCTestCase {
    private let service = "app.roll.keys.enginetests.\(UUID().uuidString)"

    override func tearDown() {
        let vault = KeyVault(service: service, useDataProtectionKeychain: false)
        try? vault.delete(account: KeyVault.dailyIdentityAccount)
        try? vault.delete(account: Engine.pendingKeysAccount)
        super.tearDown()
    }

    /// `keys/daily-identity-<first 8 hex of sha256(daily recipient)>.age`.
    private func keyName(_ kit: RecoveryKit) -> String {
        "keys/daily-identity-\(String(sha256Hex(Data(kit.dailyRecipient.utf8)).prefix(8))).age"
    }

    func testSetupKeysUploadsWrappedDailyKeyOnly() async throws {
        let h = try EngineHarness(self, withKeys: false)
        let vault = KeyVault(service: service, useDataProtectionKeychain: false)
        let engine = try h.makeEngine(keyVault: vault)
        // "é" typed as e + combining acute (NFD); the engine wraps with the NFC form.
        let passphrase = "correct horse battery stapl\u{0065}\u{0301}"

        let kit = try await engine.setupKeys(passphrase: passphrase)
        try await engine.confirmRecoveryKey(recoveryRecipient: kit.recoveryRecipient)
        try await h.drain(engine)

        XCTAssertTrue(kit.recoveryIdentityBech32.hasPrefix("AGE-SECRET-KEY-1"))
        let recovery = try AgeIdentity(bech32: kit.recoveryIdentityBech32)
        XCTAssertEqual(recovery.recipient.bech32, kit.recoveryRecipient)
        let daily = try XCTUnwrap(try vault.dailyIdentity())
        XCTAssertEqual(daily.recipient.bech32, kit.dailyRecipient)

        // The config lists both recipients and is saved.
        let saved = try EngineConfig.load(from: h.appSupport.appendingPathComponent("config.json"))
        XCTAssertEqual(saved.recipients, [kit.dailyRecipient, kit.recoveryRecipient])

        // Both destinations hold the same wrapped key (scrypt is slow in debug builds: decrypt it once).
        XCTAssertEqual(regularFiles(under: h.hot.appendingPathComponent("keys")), [String(keyName(kit).dropFirst(5))])
        let wrapped = try Data(contentsOf: h.hot.appendingPathComponent(keyName(kit)))
        XCTAssertEqual(try Data(contentsOf: h.cold.appendingPathComponent(keyName(kit))), wrapped)
        let nfc = passphrase.precomposedStringWithCanonicalMapping
        let plain = try XCTUnwrap(String(data: try Age.decrypt(wrapped, passphrase: nfc), encoding: .utf8))
        let line = try XCTUnwrap(plain.split(separator: "\n").first { $0.hasPrefix("AGE-SECRET-KEY-1") })
        XCTAssertEqual(try AgeIdentity(bech32: String(line)).recipient.bech32, kit.dailyRecipient)
        XCTAssertFalse(plain.contains(kit.recoveryIdentityBech32))

        // The recovery identity is nowhere on disk.
        for file in regularFiles(under: h.root) {
            let data = try Data(contentsOf: h.root.appendingPathComponent(file))
            XCTAssertNil(data.range(of: Data(kit.recoveryIdentityBech32.utf8)), file)
            XCTAssertNil(data.range(of: Data(kit.recoveryIdentityBech32.lowercased().utf8)), file)
        }

        // Keys are set up once.
        do {
            _ = try await engine.setupKeys(passphrase: "another")
            XCTFail("a second setup must be refused")
        } catch {}
    }

    func testImportWithoutKeysIsBackedUpAfterSetup() async throws {
        let h = try EngineHarness(self, withKeys: false)
        let vault = KeyVault(service: service, useDataProtectionKeychain: false)
        let engine = try h.makeEngine(keyVault: vault)
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)

        let asset = try XCTUnwrap(engine.catalog.search(SearchQuery()).first)
        XCTAssertEqual(try engine.catalog.jobs(assetID: asset.id!), [], "nothing is staged without keys")
        let paused = await engine.backupProgress()
        XCTAssertEqual(paused.pause, .missingKeys)

        let kit = try await engine.setupKeys(passphrase: "passphrase")
        // Pending keys encrypt nothing.
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(try engine.catalog.jobs(assetID: asset.id!), [], "nothing is staged with pending keys")
        XCTAssertEqual(try engine.catalog.allJobs(), [])
        let pending = await engine.backupProgress()
        XCTAssertEqual(pending.pause, .missingKeys)

        try await engine.confirmRecoveryKey(recoveryRecipient: kit.recoveryRecipient)
        try await h.drain(engine)
        XCTAssertTrue(try engine.catalog.isFullyBackedUp(assetID: asset.id!, destinationIDs: ["hot", "cold"]))
    }

    func testPendingKeysUploadNothingUntilConfirmed() async throws {
        let h = try EngineHarness(self, withKeys: false)
        let vault = KeyVault(service: service, useDataProtectionKeychain: false)
        let engine = try h.makeEngine(keyVault: vault, keyWorkFactor: 10)

        let kit = try await engine.setupKeys(passphrase: "correct horse battery staple")
        try await Task.sleep(for: .milliseconds(500))

        let state = await engine.setupState()
        XCTAssertFalse(state.hasKeys)
        XCTAssertTrue(state.keysPending)
        let configFile = h.appSupport.appendingPathComponent("config.json")
        if FileManager.default.fileExists(atPath: configFile.path) {
            XCTAssertEqual(try EngineConfig.load(from: configFile).recipients, [])
        }
        XCTAssertEqual(try engine.catalog.allJobs(), [])
        XCTAssertEqual(regularFiles(under: h.hot), [])
        XCTAssertEqual(regularFiles(under: h.cold), [])
        XCTAssertNil(try vault.dailyIdentity(), "the daily key is pending, not in use")
        let health = await engine.status().health
        XCTAssertEqual(health, .attention("Set up the encryption keys to start backups."))

        // A confirmation for other keys commits nothing.
        do {
            try await engine.confirmRecoveryKey(recoveryRecipient: AgeIdentity.generate().recipient.bech32)
            XCTFail("a confirmation for other keys must fail")
        } catch {}
        let still = await engine.setupState()
        XCTAssertFalse(still.hasKeys)

        try await engine.confirmRecoveryKey(recoveryRecipient: kit.recoveryRecipient)
        let after = await engine.setupState()
        XCTAssertTrue(after.hasKeys)
        XCTAssertFalse(after.keysPending)
        XCTAssertEqual(try vault.dailyIdentity()?.recipient.bech32, kit.dailyRecipient)
        XCTAssertNil(try vault.secret(account: Engine.pendingKeysAccount))
        try await h.drain(engine)
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.hot.appendingPathComponent(keyName(kit)).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: h.cold.appendingPathComponent(keyName(kit)).path))
        // A second confirmation changes nothing; new keys are refused.
        try await engine.confirmRecoveryKey(recoveryRecipient: kit.recoveryRecipient)
        do {
            _ = try await engine.setupKeys(passphrase: "another passphrase")
            XCTFail("keys are set up once")
        } catch {}
    }

    func testAnUnconfirmedSetupCanBeDoneAgainAfterACrash() async throws {
        let h = try EngineHarness(self, withKeys: false)
        let vault = KeyVault(service: service, useDataProtectionKeychain: false)
        let first = try h.makeEngine(keyVault: vault, keyWorkFactor: 10)
        let lost = try await first.setupKeys(passphrase: "correct horse battery staple")
        // The app ends here: the recovery key on screen is gone.
        await first.stop()

        let engine = try h.makeEngine(keyVault: vault, keyWorkFactor: 10)
        let state = await engine.setupState()
        XCTAssertFalse(state.hasKeys)
        XCTAssertTrue(state.keysPending)
        XCTAssertEqual(regularFiles(under: h.hot), [])

        let kit = try await engine.setupKeys(passphrase: "a new passphrase")
        XCTAssertNotEqual(kit.recoveryRecipient, lost.recoveryRecipient)
        do {
            try await engine.confirmRecoveryKey(recoveryRecipient: lost.recoveryRecipient)
            XCTFail("the lost keys were replaced")
        } catch {}
        try await engine.confirmRecoveryKey(recoveryRecipient: kit.recoveryRecipient)
        try await h.drain(engine)
        let saved = try EngineConfig.load(from: h.appSupport.appendingPathComponent("config.json"))
        XCTAssertEqual(saved.recipients, [kit.dailyRecipient, kit.recoveryRecipient])
        XCTAssertEqual(regularFiles(under: h.hot).filter { $0.hasPrefix("keys/") }, [keyName(kit)])
        XCTAssertFalse(keyName(kit).contains(String(sha256Hex(Data(lost.dailyRecipient.utf8)).prefix(8))))
    }

    func testTheRemoteKeyNameHoldsTheRecipientHash() throws {
        let recipient = AgeIdentity.generate().recipient.bech32
        let hash = String(sha256Hex(Data(recipient.utf8)).prefix(8))
        XCTAssertEqual(RemoteKeys.dailyIdentity(recipient: recipient), "keys/daily-identity-\(hash).age")
    }

    func testEmptyPassphraseIsRefused() async throws {
        let h = try EngineHarness(self, withKeys: false)
        let engine = try h.makeEngine(keyVault: KeyVault(service: service, useDataProtectionKeychain: false))
        do {
            _ = try await engine.setupKeys(passphrase: "   ")
            XCTFail("expected an error")
        } catch {}
    }
}
