import Foundation
import RollCrypto
import Security

public enum OpenRouterKeyStoreError: Error, Sendable, Equatable {
    /// A key is there, but macOS wants to ask the person first (another build of the app saved it).
    case needsPermission
    case unexpectedStatus(OSStatus)
}

/// Where the OpenRouter key is kept. The app uses `OpenRouterKeyStore`; previews and tests use `InMemoryKeyStore`.
public protocol OpenRouterKeyStoring: Sendable {
    /// The key, nil when there is none. With `mayAsk` false macOS never shows a dialog: a read that needs one throws
    /// `needsPermission` at once.
    func read(mayAsk: Bool) throws -> OpenRouterKey?
    /// Saves the key in place of the one that is there.
    func save(_ key: OpenRouterKey) throws
    /// Removes the key. No key is not an error.
    func remove() throws
    /// The last four characters of the saved key, nil when there is none. Never shows a dialog.
    func lastFour() throws -> String?
}

/// The OpenRouter key in the login keychain of this Mac: one generic password, never synchronized. It is only here:
/// not in a file, a log or a message to the helper.
public struct OpenRouterKeyStore: OpenRouterKeyStoring {
    #if DEBUG
    public static let defaultService = "app.roll.openrouter.dev"
    #else
    public static let defaultService = "app.roll.openrouter"
    #endif

    private static let account = "api-key"
    private let service: String

    public init(service: String = OpenRouterKeyStore.defaultService) {
        self.service = service
    }

    public func read(mayAsk: Bool) throws -> OpenRouterKey? {
        mayAsk ? try read() : try KeyVault.withoutAsking { try read() }
    }

    private func read() throws -> OpenRouterKey? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            return (result as? Data).flatMap { String(data: $0, encoding: .utf8) }.flatMap(OpenRouterKey.init)
        case errSecItemNotFound:
            return nil
        case errSecAuthFailed, errSecInteractionNotAllowed, errSecUserCanceled:
            throw OpenRouterKeyStoreError.needsPermission
        default:
            throw OpenRouterKeyStoreError.unexpectedStatus(status)
        }
    }

    public func save(_ key: OpenRouterKey) throws {
        // A new item, not an update: the build that saves it may read it, and macOS has nothing to ask.
        try remove()
        var item = baseQuery
        item[kSecValueData as String] = Data(key.secret.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecAttrLabel as String] = "Album: OpenRouter key"
        // Readable without the secret, so Settings can show it without a dialog.
        item[kSecAttrComment as String] = key.lastFour
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw OpenRouterKeyStoreError.unexpectedStatus(status) }
    }

    public func remove() throws {
        let status = SecItemDelete(baseQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw OpenRouterKeyStoreError.unexpectedStatus(status)
        }
    }

    public func lastFour() throws -> String? {
        var query = baseQuery
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess: return (result as? [String: Any])?[kSecAttrComment as String] as? String ?? ""
        case errSecItemNotFound: return nil
        default: throw OpenRouterKeyStoreError.unexpectedStatus(status)
        }
    }

    private var baseQuery: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: Self.account,
            kSecAttrSynchronizable as String: false,
            kSecUseDataProtectionKeychain as String: false,
        ]
    }
}

/// A key store that forgets everything at the end: for previews and tests.
public final class InMemoryKeyStore: OpenRouterKeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var key: OpenRouterKey?

    public init(key: OpenRouterKey? = nil) { self.key = key }

    public func read(mayAsk: Bool) throws -> OpenRouterKey? { lock.withLock { key } }
    public func save(_ key: OpenRouterKey) throws { lock.withLock { self.key = key } }
    public func remove() throws { lock.withLock { key = nil } }
    public func lastFour() throws -> String? { lock.withLock { key?.lastFour } }
}
