import Foundation
import RollCore

/// Remote object names. A `remoteID` is the lowercase Crockford base32 of 16 random bytes (26 characters).
public enum RemoteID {
    static let alphabet = Array("0123456789abcdefghjkmnpqrstvwxyz")
    static let length = 26

    /// True for the form of every id that a version of Album has made. A name in a cloud can be anything: only with this form it is
    /// the name of a photo.
    static func isValid(_ id: String) -> Bool {
        id.utf8.count == length && id.utf8.allSatisfy(allowed.contains)
    }

    private static let allowed = Set(String(alphabet).utf8)

    public static func make() -> String {
        var generator = SystemRandomNumberGenerator()
        return encode((0..<16).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    /// Crockford base32, lowercase, no padding: 5 bits per character, the last group padded with zero bits.
    static func encode(_ bytes: [UInt8]) -> String {
        var result = ""
        var buffer: UInt32 = 0
        var bits = 0
        for byte in bytes {
            buffer = (buffer << 8) | UInt32(byte)
            bits += 8
            while bits >= 5 {
                bits -= 5
                result.append(alphabet[Int((buffer >> UInt32(bits)) & 31)])
            }
        }
        if bits > 0 {
            result.append(alphabet[Int((buffer << UInt32(5 - bits)) & 31)])
        }
        return result
    }

    /// `count` random Crockford base32 characters.
    static func randomSuffix(_ count: Int) -> String {
        var generator = SystemRandomNumberGenerator()
        return String((0..<count).map { _ in alphabet[Int.random(in: 0..<32, using: &generator)] })
    }
}

/// The remote folder rule, public so that the app shows the same `YYYY/MM` as the object keys.
public enum RemoteLayout {
    /// `YYYY/MM` of the capture date, in the capture's time zone when it is known (the asset's
    /// `timeZoneOffsetSeconds`), else in this Mac's time zone.
    public static func folder(captureDate: Date, timeZoneOffsetSeconds: Int?) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZoneOffsetSeconds.flatMap(TimeZone.init(secondsFromGMT:)) ?? .current
        let parts = calendar.dateComponents([.year, .month], from: captureDate)
        return String(format: "%04d/%02d", parts.year ?? 1970, parts.month ?? 1)
    }

    /// `YYYY/MM` of an original or sidecar key (`2026/01/<id>.age`); nil for other keys.
    public static func folder(ofRemoteKey key: String) -> String? {
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2,
              parts[0].allSatisfy(\.isASCIIDigit), parts[1].allSatisfy(\.isASCIIDigit)
        else { return nil }
        return "\(parts[0])/\(parts[1])"
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

/// Object keys on every destination.
enum RemoteKeys {
    /// `keys/daily-identity-<first 8 hex of SHA-256 of the daily recipient string>.age`: keys made again
    /// later never take the name of earlier keys.
    static func dailyIdentity(recipient: String) -> String {
        var hasher = SHA256Hasher()
        hasher.update(Data(recipient.utf8))
        return "keys/daily-identity-\(hasher.hex().prefix(8)).age"
    }

    /// `YYYY/MM` of the capture date, in the capture's time zone when it is known.
    static func folder(for date: Date, offsetSeconds: Int?) -> String {
        RemoteLayout.folder(captureDate: date, timeZoneOffsetSeconds: offsetSeconds)
    }

    static func original(_ asset: Asset) -> String {
        "\(folder(for: asset.captureDate, offsetSeconds: asset.timeZoneOffsetSeconds))/\(asset.remoteID).age"
    }

    static func sidecar(_ asset: Asset) -> String {
        "\(folder(for: asset.captureDate, offsetSeconds: asset.timeZoneOffsetSeconds))/\(asset.remoteID).json.age"
    }

    /// The editing copy of a photo.
    static func editing(_ asset: Asset) -> String { name(ofKey: original(asset)) + editingEnding }

    static let editingEnding = ".edit.age"

    /// `2026/01/<id>`: the key of an object of a photo without its ending. The original, the details file and the editing
    /// copy share it.
    static func name(ofKey key: String) -> String {
        for ending in [".json.age", editingEnding, ".age"] where key.hasSuffix(ending) { return String(key.dropLast(ending.count)) }
        return key
    }

    /// `catalog/roll-<yyyyMMdd-HHmmss>-<4 base32>.sqlite.age` (UTC). The random part keeps two snapshots in
    /// the same second apart, so a key never names two different contents.
    static func snapshot(at date: Date, suffix: String = RemoteID.randomSuffix(4)) -> String {
        "catalog/roll-\(stamp(date))-\(suffix).sqlite.age"
    }

    /// When the catalog copy with this key was made (to the second); nil for every other key.
    static func snapshotDate(_ key: String) -> Date? {
        guard let match = key.wholeMatch(of: /catalog\/roll-([0-9]{8})-([0-9]{6})-[0-9a-z]+\.sqlite\.age/) else { return nil }
        let digits = (match.1 + match.2).compactMap(\.wholeNumberValue)
        func number(_ range: Range<Int>) -> Int { digits[range].reduce(0) { $0 * 10 + $1 } }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar.date(from: DateComponents(
            year: number(0..<4), month: number(4..<6), day: number(6..<8), hour: number(8..<10), minute: number(10..<12),
            second: number(12..<14)))
    }

    static func stamp(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let p = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d%02d%02d-%02d%02d%02d",
                      p.year ?? 0, p.month ?? 0, p.day ?? 0, p.hour ?? 0, p.minute ?? 0, p.second ?? 0)
    }
}
