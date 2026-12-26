import Foundation

/// An OpenRouter key. Printing it, or an error that holds it, never shows more than its last four characters.
public struct OpenRouterKey: Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    /// The key itself, for the keychain and the one header that needs it.
    let secret: String

    /// Nil when `text` cannot be an OpenRouter key. Spaces and line ends around it (from a paste) do not matter.
    public init?(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Only visible ASCII: a line end inside the key would end the header.
        guard trimmed.hasPrefix("sk-or-"), trimmed.count >= 16, trimmed.utf8.allSatisfy({ (0x21...0x7E).contains($0) })
        else { return nil }
        secret = trimmed
    }

    public var lastFour: String { String(secret.suffix(4)) }
    public var description: String { "OpenRouter key …\(lastFour)" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// What OpenRouter says about a key that works.
public struct OpenRouterKeyInfo: Sendable, Hashable {
    /// US dollars that this key may still spend; nil when the key has no limit of its own.
    public var limitRemaining: Double?
    /// US dollars that this key spent.
    public var usage: Double?

    public init(limitRemaining: Double? = nil, usage: Double? = nil) {
        self.limitRemaining = limitRemaining
        self.usage = usage
    }
}

extension OpenRouterKey {
    /// Asks OpenRouter about the key; no picture is made and nothing is charged. Throws `keyNotAccepted` for text
    /// that is no key and for a key that OpenRouter does not know.
    @concurrent
    public static func check(
        _ text: String, configuration: URLSessionConfiguration = .ephemeral, timeout: TimeInterval = 30
    ) async throws -> OpenRouterKeyInfo {
        guard let key = OpenRouterKey(text) else { throw AIEditError.keyNotAccepted }
        let service = OpenRouterService(key: key, configuration: configuration, timeout: timeout)
        defer { service.close() }
        let (data, response) = try await service.send(service.request(path: "key", body: nil))
        if let error = OpenRouterService.error(status: response.statusCode, body: data) { throw error }
        guard let answer = try? JSONDecoder().decode(KeyAnswer.self, from: data) else { throw AIEditError.serviceDown }
        // The label holds a part of the key, so it stays here.
        return OpenRouterKeyInfo(limitRemaining: answer.data.limit_remaining, usage: answer.data.usage)
    }

    private struct KeyAnswer: Decodable {
        struct Details: Decodable {
            var limit_remaining: Double?
            var usage: Double?
        }
        var data: Details
    }
}
