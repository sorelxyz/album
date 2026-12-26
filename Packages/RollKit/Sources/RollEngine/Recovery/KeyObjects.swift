import Foundation
import RollCrypto

/// The copies of the daily key in a backup:
/// - `keys/daily-identity-<hash>.age`: opened by the first passphrase.
/// - `keys/daily-identity-<hash>-<n>.age` (n ≥ 2): opened by a changed passphrase. The highest number is the newest.
/// - `keys/recovery-daily-<hash>.age`: opened by the paper key. A Mac that finds a file under this name that it cannot
///   prove to be its own puts its copy next to it: `keys/recovery-daily-<hash>-<n>.age` (n ≥ 2).
///
/// `<hash>` comes from the public daily key, so a name says which keys it belongs to. It proves nothing: everybody who can
/// write to the place can use the name.
enum KeyObjects {
    static let passphrasePrefix = "keys/daily-identity-"
    static let paperPrefix = "keys/recovery-daily-"

    /// The remote key of passphrase copy `number` of the daily key.
    static func passphraseCopy(recipient: String, number: Int) -> String {
        numbered(RemoteKeys.dailyIdentity(recipient: recipient), number)
    }

    static func paperCopy(recipient: String, number: Int = 1) -> String {
        numbered(paperPrefix + RemoteKeys.dailyIdentity(recipient: recipient).dropFirst(passphrasePrefix.count), number)
    }

    private static func numbered(_ first: String, _ number: Int) -> String {
        number <= 1 ? first : "\(first.dropLast(4))-\(number).age"
    }

    /// The number of a passphrase copy of this daily key; nil for every other name.
    static func number(of remoteKey: String, recipient: String) -> Int? {
        number(of: remoteKey, first: passphraseCopy(recipient: recipient, number: 1))
    }

    /// The number of a copy of this daily key for the paper key; nil for every other name.
    static func paperNumber(of remoteKey: String, recipient: String) -> Int? {
        number(of: remoteKey, first: paperCopy(recipient: recipient))
    }

    /// Nobody changes a passphrase so often, and the next number must stay a number.
    static let largestNumber = 1 << 40

    /// False for a number near the largest one. Album gives none of those: somebody made that name.
    static func isUsual(_ number: Int) -> Bool { number <= largestNumber / 2 }

    /// The number of the next copy. It is larger than `own`, the newest one of this Mac, and none of `others` has it. A number near
    /// the largest one is no reason to go on from there: the next copy would have no valid name.
    static func nextNumber(after others: some Collection<Int>, own: Int = 0) -> Int {
        let taken = Set(others)
        var number = max(own, taken.filter(isUsual).max() ?? 0) + 1
        while taken.contains(number) { number += 1 }
        return number
    }

    /// The number that this Mac gives to a passphrase copy that it opened under `number`. The backup has the copies `others`. The file
    /// is right also under a name that somebody made, but this Mac counts on from its own number.
    static func ownNumber(ofCopy number: Int, among others: some Collection<String>, recipient: String) -> Int {
        isUsual(number) ? number : nextNumber(after: others.compactMap { self.number(of: $0, recipient: recipient) })
    }

    private static func number(of remoteKey: String, first: String) -> Int? {
        if remoteKey == first { return 1 }
        let start = first.dropLast(4) + "-"
        guard remoteKey.hasPrefix(start), remoteKey.hasSuffix(".age"),
              let number = Int(remoteKey.dropFirst(start.count).dropLast(4)), (2...largestNumber).contains(number),
              numbered(first, number) == remoteKey
        else { return nil }
        return number
    }

    /// True for a copy of any daily key.
    static func isKeyFile(_ remoteKey: String) -> Bool {
        (remoteKey.hasPrefix(passphrasePrefix) || remoteKey.hasPrefix(paperPrefix)) && remoteKey.hasSuffix(".age")
    }

    /// True for a copy of another daily key.
    static func isForeign(_ remoteKey: String, recipient: String) -> Bool {
        isKeyFile(remoteKey) && number(of: remoteKey, recipient: recipient) == nil && paperNumber(of: remoteKey, recipient: recipient) == nil
    }

    /// The number in the name of a copy, whichever keys it belongs to.
    private static func anyNumber(of key: String) -> Int {
        key.wholeMatch(of: /keys\/[a-z]+-[a-z]+-[^-]+-([0-9]+)\.age/).map { Int($0.1) ?? .max } ?? 1
    }

    static func hasUsualNumber(_ key: String) -> Bool { isUsual(anyNumber(of: key)) }

    /// Newest first: the highest number, whichever keys it belongs to. A number that Album does not give says nothing about the age, so
    /// those come last.
    static func newestFirst(_ keys: [String]) -> [String] {
        func number(_ key: String) -> Int { hasUsualNumber(key) ? anyNumber(of: key) : 0 }
        return keys.sorted { (number($0), $0) > (number($1), $1) }
    }

    // MARK: - The file with the daily key

    static func identityFile(_ daily: AgeIdentity, openedWith key: String) -> Data {
        Data("""
            # Roll daily identity. Decrypt this file with your \(key), then use it with `age -d -i`.
            # public key: \(daily.recipient.bech32)
            \(daily.bech32)

            """.utf8)
    }

    static func identity(in file: Data) -> AgeIdentity? {
        String(data: file, encoding: .utf8)?
            .split(whereSeparator: \.isNewline).first { $0.hasPrefix(RecoveryKey.paperKeyPrefix) }
            .flatMap { try? AgeIdentity(bech32: String($0)) }
    }
}

// MARK: - The copies on this Mac

extension EngineConfig {
    /// The passphrase copy `number` on this Mac. It stays (not in staging), so that a place added later gets it too.
    func wrappedKeyURL(number: Int) -> URL {
        number <= 1 ? wrappedKeyURL : appSupport.appendingPathComponent("daily-identity-\(number).age", isDirectory: false)
    }

    /// The paper key's copy of the daily key on this Mac.
    var paperCopyURL: URL { appSupport.appendingPathComponent("recovery-daily.age", isDirectory: false) }

    /// Every passphrase copy on this Mac, the newest first. A new passphrase counts from the moment its file is there.
    func wrappedKeys() -> [(number: Int, file: URL)] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: appSupport.path)) ?? []
        return names.compactMap { name -> (number: Int, file: URL)? in
            if name == wrappedKeyURL.lastPathComponent { return (1, wrappedKeyURL) }
            guard let match = name.wholeMatch(of: /daily-identity-([0-9]+)\.age/), let number = Int(match.1), number >= 2
            else { return nil }
            return (number, wrappedKeyURL(number: number))
        }.sorted { $0.number > $1.number }
    }
}
