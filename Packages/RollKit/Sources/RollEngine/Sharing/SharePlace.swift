import Foundation
import RollCore

/// The bucket for shared albums: what makes it valid, its public address, and whether it is a backup place.
enum SharePlace {
    /// The settings as they are saved: no spaces, no slash at the end, the address with its scheme.
    static func checked(_ settings: ShareStorageSettings, allowsHTTP: Bool = false) throws -> ShareStorageSettings {
        func clean(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        var result = settings
        result.region = clean(settings.region)
        result.bucket = clean(settings.bucket)
        result.accessKeyID = clean(settings.accessKeyID)
        guard !result.region.isEmpty else { throw EngineError.invalidShareStorage("Enter the region of the bucket.") }
        guard result.bucket.wholeMatch(of: /[a-z0-9][a-z0-9.\-]{1,61}[a-z0-9]/) != nil else {
            throw EngineError.invalidShareStorage("Enter the name of the bucket: small letters, numbers and hyphens.")
        }
        guard !result.accessKeyID.isEmpty else { throw EngineError.invalidShareStorage("Enter the access key.") }
        result.endpoint = try address(clean(settings.endpoint), "endpoint", allowsHTTP: allowsHTTP, allowsPath: false)
        guard !result.isInLocalZone else { throw EngineError.invalidShareStorage(ShareStorageSettings.localZoneProblem) }
        let own = clean(settings.publicAddress ?? "")
        result.publicAddress = own.isEmpty
            ? nil : try address(own, "public address", allowsHTTP: allowsHTTP, allowsPath: true)
        return result
    }

    private static func address(_ text: String, _ what: String, allowsHTTP: Bool, allowsPath: Bool) throws -> String {
        guard !text.isEmpty else { throw EngineError.invalidShareStorage("Enter the \(what).") }
        var parts = URLComponents(string: text.contains("://") ? text : "https://" + text)
        if let scheme = parts?.scheme?.lowercased() { parts?.scheme = scheme }
        if let host = parts?.host?.lowercased() { parts?.host = host }
        guard let host = parts?.host, !host.isEmpty, parts?.query == nil, parts?.fragment == nil, parts?.user == nil,
              let path = parts?.path, allowsPath || path.isEmpty || path == "/"
        else { throw EngineError.invalidShareStorage("The \(what) is not a web address.") }
        guard parts?.scheme == "https" || (allowsHTTP && parts?.scheme == "http") else {
            throw EngineError.invalidShareStorage("The \(what) has to begin with https://.")
        }
        while parts?.path.hasSuffix("/") == true { parts?.path.removeLast() }
        guard let result = parts?.string else { throw EngineError.invalidShareStorage("The \(what) is not a web address.") }
        return result
    }

    /// Where visitors read the files: the user's address, or the address of the bucket itself.
    static func publicAddress(_ settings: ShareStorageSettings) -> String {
        if let own = settings.publicAddress { return own }
        guard var parts = URLComponents(string: settings.endpoint), let host = parts.host else { return settings.endpoint }
        // A certificate for *.example.com covers no name with one more dot, and an IP address has no names below it.
        if settings.bucket.contains(".") || host.wholeMatch(of: /[0-9.]+/) != nil || host == "localhost" {
            parts.path = "/" + settings.bucket
        } else {
            parts.host = settings.bucket + "." + host
        }
        return parts.string ?? settings.endpoint
    }

    /// The same bucket, however its endpoint is written. One provider often has several names for one storage
    /// (`s3.region.io.…` and `s3.region.perf.…` at OVHcloud), so the same bucket name at the same company counts as the
    /// same bucket. A wrong yes costs a new name; a wrong no would make a backup public.
    static func isSameBucket(_ endpoint: String?, _ bucket: String?, as other: ShareStorageSettings) -> Bool {
        guard let endpoint, let bucket else { return false }
        let name = bucket.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty, name == other.bucket.lowercased() else { return false }
        return provider(endpoint) == provider(other.endpoint)
    }

    /// The last two parts of the host: `ovh.us`, `amazonaws.com`.
    private static func provider(_ endpoint: String) -> String {
        let text = endpoint.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let host = URLComponents(string: text.contains("://") ? text : "https://" + text)?.host ?? text
        return host.split(separator: ".").suffix(2).joined(separator: ".")
    }

    /// One key for both would let whoever has the key of the links read or delete the backup.
    static func isSameKey(_ destination: DestinationSettings, as settings: ShareStorageSettings) -> Bool {
        destination.kind == .s3
            && destination.accessKeyID?.trimmingCharacters(in: .whitespacesAndNewlines) == settings.accessKeyID
    }

    /// What a link knows of its storage: all but the key and an address of the user's own.
    static func settings(_ share: ShareRecord) -> ShareStorageSettings {
        ShareStorageSettings(endpoint: share.endpoint, region: share.region, bucket: share.bucket, accessKeyID: "")
    }

    /// Only an address of the user's own: nil when it is the one of the bucket.
    static func ownAddress(_ share: ShareRecord) -> String? {
        share.publicAddress == publicAddress(settings(share)) ? nil : share.publicAddress
    }

    /// Refuses a sharing bucket that holds a backup.
    static func refuseBackup(_ settings: ShareStorageSettings, destinations: [DestinationSettings]) throws {
        if destinations.contains(where: { isSameBucket($0.endpoint, $0.bucket, as: settings) }) {
            throw EngineError.shareStorageIsBackup
        }
    }
}
