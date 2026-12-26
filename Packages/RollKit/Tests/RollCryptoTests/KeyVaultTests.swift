import Foundation
import Security
import XCTest

@testable import RollCrypto

final class KeyVaultTests: XCTestCase {
    private let service = "app.roll.keys.tests.\(UUID().uuidString)"
    private var vault: KeyVault!

    override func setUpWithError() throws {
        vault = try Self.makeVault(service: service)
    }

    override func tearDownWithError() throws {
        guard let vault else { return }
        for account in ["test-secret", KeyVault.dailyIdentityAccount] {
            try? vault.delete(account: account)
        }
        XCTAssertNil(try vault.secret(account: "test-secret"), "test items must be removed")
        XCTAssertNil(try vault.secret(account: KeyVault.dailyIdentityAccount), "test items must be removed")
    }

    func testStoreReadDeleteSecret() throws {
        XCTAssertNil(try vault.secret(account: "test-secret"))

        try vault.storeSecret("first value", account: "test-secret")
        XCTAssertEqual(try vault.secret(account: "test-secret"), "first value")

        try vault.storeSecret("second value", account: "test-secret")
        XCTAssertEqual(try vault.secret(account: "test-secret"), "second value")

        try vault.delete(account: "test-secret")
        XCTAssertNil(try vault.secret(account: "test-secret"))

        // Deleting a missing item is not an error.
        XCTAssertNoThrow(try vault.delete(account: "test-secret"))
    }

    /// The start of RollHelper reads without a dialog: an item this process may read comes back, a missing one is
    /// nil, and the process-wide interaction setting is as before afterwards.
    func testReadWithoutAskingReadsAndRestoresTheSetting() throws {
        try vault.storeSecret("value", account: "test-secret")
        XCTAssertEqual(try vault.secretWithoutAsking(account: "test-secret"), "value")
        XCTAssertNil(try vault.secretWithoutAsking(account: "missing-\(UUID().uuidString)"))
        var allowed: DarwinBoolean = false
        XCTAssertEqual(SecKeychainGetUserInteractionAllowed(&allowed), errSecSuccess)
        XCTAssertTrue(allowed.boolValue, "macOS may ask again after the read")
    }

    func testStoreAndReadDailyIdentity() throws {
        XCTAssertNil(try vault.dailyIdentity())

        let identity = AgeIdentity.generate()
        try vault.storeDailyIdentity(identity)
        let stored = try XCTUnwrap(try vault.dailyIdentity())
        XCTAssertEqual(stored.bech32, identity.bech32)
        XCTAssertEqual(stored.recipient, identity.recipient)
    }

    func testItemAttributes() throws {
        try vault.storeSecret("attributes", account: "test-secret")
        var query = vault.baseQuery(account: "test-secret")
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &result), errSecSuccess)
        let attributes = try XCTUnwrap(result as? [String: Any])
        XCTAssertEqual(attributes[kSecAttrService as String] as? String, service)
        XCTAssertEqual(attributes[kSecAttrAccount as String] as? String, "test-secret")
        if vault.usesDataProtectionKeychain {
            XCTAssertEqual(
                attributes[kSecAttrAccessible as String] as? String, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        }
        let synchronizable = attributes[kSecAttrSynchronizable as String]
        XCTAssertTrue(synchronizable == nil || (synchronizable as? Bool) == false || (synchronizable as? Int) == 0)
    }

    /// Uses the data protection keychain like the app. An unsigned `swift test` runner has no
    /// keychain-access-groups entitlement (`errSecMissingEntitlement`), so tests fall back to the login keychain.
    static func makeVault(service: String) throws -> KeyVault {
        let preferred = KeyVault(service: service)
        do {
            _ = try preferred.secret(account: "probe")
            try preferred.storeSecret("probe", account: "probe")
            try preferred.delete(account: "probe")
            return preferred
        } catch KeyVaultError.unexpectedStatus(let status) where status == errSecMissingEntitlement {
            print("KeyVaultTests: data protection keychain unavailable (errSecMissingEntitlement); using the login keychain")
            return KeyVault(service: service, useDataProtectionKeychain: false)
        }
    }
}

final class KeyVaultProcessTests: XCTestCase {
    /// `swift test` code is signed ad hoc, so the data protection keychain refuses it; the probe must
    /// then fall back to the login keychain, and the vault must work.
    func testVaultForThisProcessStoresAndReads() throws {
        let vault = KeyVault.forThisProcess(service: "app.roll.keys.processtests")
        let account = "probe-test-\(UUID().uuidString)"
        defer { try? vault.delete(account: account) }
        try vault.storeSecret("value", account: account)
        XCTAssertEqual(try vault.secret(account: account), "value")
    }
}
