import Foundation
import RollCore
import RollCrypto
import RollSync

/// A place that a recovery can read. It says nothing about the kind of storage.
struct BackupPlace: Sendable {
    let id: String
    /// "Cloud copy 1", "Drive copy 2".
    let name: String
    let destination: any Destination
    /// Its photos take hours to read. Listings and checks work.
    let isArchive: Bool
    let tier: Tier

    init(settings: DestinationSettings, destination: any Destination) {
        id = settings.id
        name = settings.placeName
        self.destination = destination
        isArchive = !settings.isReadableAtOnce
        tier = Tier(settings)
    }
}

extension Collection<BackupPlace> {
    /// The name of the place with this id.
    func placeName(_ id: String) -> String {
        first { $0.id == id }?.name ?? DestinationSettings.placeName(id: id, kind: nil)
    }
}

/// The photos in the places that answered.
struct BackupListing: Sendable {
    /// The sizes of the objects of a photo; nil when the object is not there.
    struct Photo: Sendable, Equatable {
        var original: Int64?
        var details: Int64?
        /// Its editing copy. A photo is complete without one.
        var editing: Int64?

        subscript(role: ObjectRole) -> Int64? {
            switch role {
            case .original: original
            case .sidecar: details
            case .editing: editing
            default: nil
            }
        }
    }

    /// Destination id → object name without its ending (`2026/01/<id>`) → what is there. A place that did not answer is
    /// not here: nothing is known about it.
    var places: [String: [String: Photo]] = [:]
    /// Places that did not answer.
    var failed: [String] = []

    /// The size of the object `key` of a photo in the list of `place`; nil when it is not in it.
    func size(of key: String, at place: String) -> Int64? {
        let photo = places[place]?[RemoteKeys.name(ofKey: key)]
        if key.hasSuffix(".json.age") { return photo?.details }
        return key.hasSuffix(RemoteKeys.editingEnding) ? photo?.editing : photo?.original
    }

    static func photos(in objects: [RemoteObject]) -> [String: Photo] {
        var result: [String: Photo] = [:]
        for object in objects where RemoteLayout.folder(ofRemoteKey: object.key) != nil {
            let name = RemoteKeys.name(ofKey: object.key)
            if object.key.hasSuffix(".json.age") {
                result[name, default: Photo()].details = object.size
            } else if object.key.hasSuffix(RemoteKeys.editingEnding) {
                result[name, default: Photo()].editing = object.size
            } else if object.key.hasSuffix(".age") {
                result[name, default: Photo()].original = object.size
            }
        }
        return result
    }

    /// The random part of an object name. It belongs to one photo.
    static func id(ofName name: String) -> String { (name as NSString).lastPathComponent }

    /// False for a name that Album gives to no photo. Its objects stay where they are, and nothing is read from them.
    static func isPhoto(_ name: String) -> Bool { RemoteID.isValid(id(ofName: name)) }
}

/// The objects under one prefix, and the places that did not answer.
struct ObjectList: Sendable {
    /// Object name → place → size.
    var stored: [String: [String: Int64]] = [:]
    var failed: [String] = []
    /// Those of them that refused the user name or the password.
    var refused: Set<String> = []

    func holders(of name: String) -> Set<String> { Set((stored[name] ?? [:]).keys) }
    func size(of name: String) -> Int64 { stored[name]?.values.max() ?? 0 }
    func isEmpty(in place: String) -> Bool { !stored.values.contains { $0[place] != nil } }
}

/// A details file (`<id>.json.age`) that was read, with the checksums of the stored object.
struct DetailsFile: Sendable {
    var details: Sidecar
    var byteCount: Int64
    var sha256Hex: String
    var crc64: UInt64
}

/// Reads a backup. A listing or download that fails throws: "could not look" is never "nothing there".
struct BackupReader: Sendable {
    let places: [BackupPlace]
    let timings: WatchdogTimings
    /// For encrypted files on their way. The caller removes it.
    let scratch: URL

    // MARK: - Listings

    func list(_ place: BackupPlace, prefix: String) async throws -> [RemoteObject] {
        let destination = place.destination
        return try await Watchdog.value(timings, progressBased: false) { _ in try await destination.list(prefix: prefix) }
    }

    /// The objects under `prefix` in every place.
    func listEverywhere(prefix: String) async -> ObjectList {
        var result = ObjectList()
        await withTaskGroup(of: (String, Result<[RemoteObject], any Error>).self) { group in
            for place in places {
                group.addTask {
                    do { return (place.id, .success(try await list(place, prefix: prefix))) } catch { return (place.id, .failure(error)) }
                }
            }
            for await (id, answer) in group {
                guard case .success(let objects) = answer else {
                    result.failed.append(id)
                    if case .failure(let error) = answer, UploadWorker.isAuthenticationFailure(error) { result.refused.insert(id) }
                    continue
                }
                for object in objects where object.key.hasPrefix(prefix) { result.stored[object.key, default: [:]][id] = object.size }
            }
        }
        result.failed.sort()
        return result
    }

    /// Which of `ids` have no folder at all: an SFTP server lists such a folder as an empty one. The others that cannot say
    /// it did not answer.
    func withoutFolder(_ ids: [String]) async -> (missing: [String], failed: [String]) {
        var (missing, failed): ([String], [String]) = ([], [])
        for place in places where ids.contains(place.id) {
            guard let checking = place.destination as? any RootChecking else { continue }
            do {
                let exists = try await Watchdog.value(timings, progressBased: false) { _ in try await checking.rootExists() }
                if !exists { missing.append(place.id) }
            } catch {
                failed.append(place.id)
            }
        }
        return (missing, failed)
    }

    /// Every photo of a place. `hasPhotos`: the library knows photos there, so an empty answer is believed only from a
    /// place that is really there.
    func photos(in place: BackupPlace, hasPhotos: Bool) async throws -> [String: BackupListing.Photo] {
        let destination = place.destination
        // One listing of the whole place can take minutes over SFTP.
        let objects = try await Watchdog.value(timings, progressBased: false, limit: timings.overall() * 6) { _ in
            let objects = try await destination.list(prefix: "")
            if objects.isEmpty, hasPhotos {
                if let checking = destination as? any RootChecking {
                    guard try await checking.rootExists() else {
                        throw DestinationError.unreachable("The folder of the backup is not there.")
                    }
                } else {
                    try await destination.checkConnection()
                }
            }
            return objects
        }
        return BackupListing.photos(in: objects)
    }

    /// The photos of all places, at the same time.
    func listing(placesWithPhotos: Set<String>) async -> BackupListing {
        var listing = BackupListing()
        await withTaskGroup(of: (String, [String: BackupListing.Photo]?).self) { group in
            for place in places {
                group.addTask {
                    (place.id, try? await photos(in: place, hasPhotos: placesWithPhotos.contains(place.id)))
                }
            }
            for await (id, photos) in group {
                if let photos { listing.places[id] = photos } else { listing.failed.append(id) }
            }
        }
        listing.failed.sort()
        return listing
    }

    // MARK: - Files

    func download(_ key: String, from place: BackupPlace, to file: URL) async throws {
        let destination = place.destination
        let timings = self.timings
        try await Watchdog.value(timings, progressBased: true, stall: timings.stall(forStep: 4 << 20)) { mark in
            try await destination.download(key: key, to: file) { _ in mark.touch() }
        }
    }

    /// A small object (a key, library information, a details file).
    func data(_ key: String, from place: BackupPlace) async throws -> Data {
        let file = scratch.appendingPathComponent("object-\(UUID().uuidString).age")
        defer { try? FileManager.default.removeItem(at: file) }
        try await download(key, from: place, to: file)
        return try Data(contentsOf: file)
    }

    /// The details files of `names`, eight at a time. A file that does not open is left out: it is no file of this
    /// library, or it is damaged. One that no place can give throws.
    func details(of names: [String], in listing: BackupListing, daily: AgeIdentity) async throws -> [String: DetailsFile] {
        try await withThrowingTaskGroup(of: (String, DetailsFile?).self) { group in
            var waiting = names.makeIterator()
            func startNext() {
                guard let name = waiting.next() else { return }
                group.addTask { (name, try await details(of: name, in: listing, daily: daily)) }
            }
            for _ in 0..<8 { startNext() }
            var result: [String: DetailsFile] = [:]
            while let (name, file) = try await group.next() {
                if let file { result[name] = file }
                startNext()
            }
            return result
        }
    }

    private func details(of name: String, in listing: BackupListing, daily: AgeIdentity) async throws -> DetailsFile? {
        var failure: (any Error)?
        for place in places where !place.isArchive && listing.places[place.id]?[name]?.details != nil {
            do {
                let data = try await data(name + ".json.age", from: place)
                if let file = Self.detailsFile(data, daily: daily) { return file }
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
        return nil
    }

    /// No photo or video is so large.
    private static let largestPhoto: Int64 = 1 << 50

    static func detailsFile(_ data: Data, daily: AgeIdentity) -> DetailsFile? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let plain = try? Age.decrypt(data, identities: [daily]),
              let details = try? decoder.decode(Sidecar.self, from: plain),
              // The hash becomes the name of a file, and the size is calculated with.
              details.contentHash.wholeMatch(of: /[0-9a-f]{64}/) != nil, (0..<largestPhoto).contains(details.byteSize)
        else { return nil }
        var hasher = SHA256Hasher()
        hasher.update(data)
        return DetailsFile(
            details: details, byteCount: Int64(data.count), sha256Hex: hasher.hex(), crc64: CRC64NVME.checksum(data))
    }

    /// A catalog copy, decrypted to `file`. `holders` are the ids of the places that have it. Throws
    /// `CatalogCopyError.damaged` only when every place gave the file and none of them opens.
    func catalogCopy(_ key: String, holders: Set<String>, to file: URL, daily: AgeIdentity) async throws {
        var failure: (any Error)?
        for place in places where holders.contains(place.id) {
            let encrypted = scratch.appendingPathComponent("copy-\(UUID().uuidString).age")
            defer { try? FileManager.default.removeItem(at: encrypted) }
            do {
                try await download(key, from: place, to: encrypted)
            } catch {
                failure = error
                continue
            }
            try? FileManager.default.removeItem(at: file)
            if (try? Age.decrypt(file: encrypted, to: file, identities: [daily])) != nil { return }
        }
        throw failure ?? CatalogCopyError.damaged
    }
}
