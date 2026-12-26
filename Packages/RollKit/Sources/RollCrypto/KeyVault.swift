import Foundation
import Security

public enum KeyVaultError: Error, Equatable {
    case unexpectedStatus(OSStatus)
    /// An item exists but its data is not UTF-8 text.
    case invalidData
}

/// Secrets in the keychain as generic password items: this device only, available when unlocked,
/// never synchronized, in the data protection keychain.
public struct KeyVault: Sendable {
    static let dailyIdentityAccount = "daily-identity"

    public let service: String
    /// Always true in the app. Tests run unsigned and set it to false to use the login keychain.
    let usesDataProtectionKeychain: Bool

    public init(service: String = "app.roll.keys") {
        self.init(service: service, useDataProtectionKeychain: true)
    }

    init(service: String, useDataProtectionKeychain: Bool) {
        self.service = service
        self.usesDataProtectionKeychain = useDataProtectionKeychain
    }

    /// True when this vault uses the data protection keychain.
    public var isDataProtection: Bool { usesDataProtectionKeychain }

    /// The vault this process can use: the data protection keychain when its code signature allows
    /// it (a team-signed build), else the login keychain. An ad-hoc signed build gets
    /// `errSecMissingEntitlement` from the data protection keychain and could store no key at all.
    /// The probe adds and deletes one empty item; a read cannot tell, it answers "not found".
    public static func forThisProcess(service: String = "app.roll.keys") -> KeyVault {
        let probe = KeyVault(service: service, useDataProtectionKeychain: true)
        let account = "probe-\(UUID().uuidString)"
        var item = probe.baseQuery(account: account)
        item[kSecValueData as String] = Data()
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecSuccess { try? probe.delete(account: account) }
        guard status != errSecMissingEntitlement else {
            return KeyVault(service: service, useDataProtectionKeychain: false)
        }
        return probe
    }

    public func storeDailyIdentity(_ id: AgeIdentity) throws {
        try storeSecret(id.bech32, account: Self.dailyIdentityAccount)
    }

    public func dailyIdentity() throws -> AgeIdentity? {
        guard let value = try secret(account: Self.dailyIdentityAccount) else { return nil }
        return try AgeIdentity(bech32: value)
    }

    /// `dailyIdentity()` for work in the background: macOS never shows a dialog (`secretWithoutAsking`).
    public func dailyIdentityWithoutAsking() throws -> AgeIdentity? {
        guard let value = try secretWithoutAsking(account: Self.dailyIdentityAccount) else { return nil }
        return try AgeIdentity(bech32: value)
    }

    /// Adds the item, or replaces the value of an existing item.
    public func storeSecret(_ value: String, account: String) throws {
        let data = Data(value.utf8)
        var item = baseQuery(account: account)
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly

        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let update: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            ]
            status = SecItemUpdate(baseQuery(account: account) as CFDictionary, update as CFDictionary)
        }
        guard status == errSecSuccess else { throw KeyVaultError.unexpectedStatus(status) }
    }

    public func secret(account: String) throws -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
                throw KeyVaultError.invalidData
            }
            return value
        case errSecItemNotFound:
            return nil
        default:
            throw KeyVaultError.unexpectedStatus(status)
        }
    }

    /// Like `secret(account:)`, but macOS never shows a dialog: an item that needs the user's permission (a
    /// login keychain item that another build of Roll saved) throws `errSecAuthFailed` or
    /// `errSecInteractionNotAllowed` at once. RollHelper starts with this, so a dialog that nobody answers
    /// cannot keep it from listening; the app's "Try again" then reads with `secret(account:)`, and macOS asks.
    public func secretWithoutAsking(account: String) throws -> String? {
        try Self.withoutAsking { try secret(account: account) }
    }

    /// Runs `body` while macOS shows no keychain dialog. Every silent read of this process goes through here: the
    /// setting is process-wide, and two owners of it could leave the dialogs off for good.
    package static func withoutAsking<Value>(_ body: () throws -> Value) rethrows -> Value {
        try interactionLock.withLock {
            var allowed: DarwinBoolean = true
            _ = getInteractionAllowed(&allowed)
            _ = setInteractionAllowed(false)
            defer { _ = setInteractionAllowed(allowed.boolValue) }
            return try body()
        }
    }

    /// `SecKeychainSetUserInteractionAllowed` is process-wide: one non-interactive read at a time.
    private static let interactionLock = NSLock()

    // `SecKeychainSetUserInteractionAllowed` is deprecated, but it is the only way to stop the login keychain's
    // access dialog (`kSecUseAuthenticationUIFail` does not stop it; checked on macOS 26).
    private static func setInteractionAllowed(_ value: Bool) -> OSStatus {
        SecKeychainSetUserInteractionAllowed(value)
    }

    private static func getInteractionAllowed(_ value: UnsafeMutablePointer<DarwinBoolean>) -> OSStatus {
        SecKeychainGetUserInteractionAllowed(value)
    }

    /// Deletes the item. Deleting an item that does not exist is not an error.
    public func delete(account: String) throws {
        let status = SecItemDelete(baseQuery(account: account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeyVaultError.unexpectedStatus(status)
        }
    }

    func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: usesDataProtectionKeychain,
        ]
    }
}
