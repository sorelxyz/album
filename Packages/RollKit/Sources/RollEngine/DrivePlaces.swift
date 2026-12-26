import Foundation
import RollIngest
import RollSync

/// Which folders can be a backup place on an external drive.
public enum DrivePlaces {
    /// The folder that is made when the user chooses a drive and no folder on it.
    public static let folderName = "Album Backup"

    /// The settings of a place in the folder that the user chose. Throws `EngineError.invalidDestination` for a folder
    /// that is on no external drive.
    public static func settings(id: String, folder: URL) throws -> DestinationSettings {
        try settings(id: id, folder: folder, volumes: MountedVolumes())
    }

    static func settings(id: String, folder: URL, volumes: any VolumeFinding) throws -> DestinationSettings {
        guard let volume = volumes.volume(containing: folder) else {
            throw EngineError.invalidDestination("Choose a folder on an external drive. A network folder cannot be used here.")
        }
        // The mount point and the chosen folder can be written in two ways (`/tmp` is `/private/tmp`).
        let root = volume.url.resolvingSymlinksInPath().pathComponents
        let parts = folder.resolvingSymlinksInPath().pathComponents
        guard parts.starts(with: root) else {
            throw EngineError.invalidDestination("Choose a folder on an external drive.")
        }
        let path = parts.dropFirst(root.count).joined(separator: "/")
        return DestinationSettings(
            id: id, kind: .local, path: path.isEmpty ? folderName : path, volumeID: volume.id, volumeName: volume.name)
    }

    /// Checks a drive before it is saved, and returns its volume. `isSaved`: the same folder is this place already.
    static func check(
        _ settings: DestinationSettings, libraryRoot: URL, others: [DestinationSettings], isSaved: Bool = false,
        volumes: any VolumeFinding
    ) throws -> DriveVolume {
        let name = settings.volumeName ?? "the drive"
        do {
            try DriveDestination.validate(folder: settings.path ?? "")
        } catch {
            throw EngineError.invalidDestination("Choose a folder on \(name).")
        }
        guard let volume = settings.volumeID.flatMap(volumes.volume(id:)) else {
            throw EngineError.invalidDestination("Connect \(name), then save again.")
        }
        guard !others.contains(where: { $0.volumeID == volume.id }) else {
            throw EngineError.invalidDestination(
                "\(volume.name) is your other backup place already. Choose another drive, so that one can fail.")
        }
        // A place from before stays on a disk like the next ones, with a warning (`riskyDisk`, `sharesDisk`).
        if !isSaved, let risk = riskyDisk(volume, libraryRoot: libraryRoot, volumes: volumes) {
            let disk = switch risk {
            case .library: "This is the disk with your library. If it breaks,"
            case .mac: "This is the disk of your Mac. If it breaks,"
            case .diskImage: "This is a disk image. If the disk that holds it breaks,"
            }
            throw EngineError.invalidDestination("\(disk) the backup breaks too. Choose another disk.")
        }
        guard isSaved || !others.compactMap({ $0.volumeID.flatMap(volumes.volume(id:)) })
            .contains(where: { volumes.areOnOneDisk($0, volume) })
        else {
            throw EngineError.invalidDestination(
                "Choose another drive: \(volume.name) is on the same disk as your other backup, "
                    + "and one broken disk would take both copies.")
        }
        return volume
    }

    /// Why this is no disk for a backup. Not only the same volume: another partition breaks with its disk.
    static func riskyDisk(_ volume: DriveVolume, libraryRoot: URL, volumes: any VolumeFinding) -> RiskyDisk? {
        func isWith(_ folder: URL) -> Bool {
            volumes.volume(containing: folder).map { $0.id == volume.id || volumes.areOnOneDisk($0, volume) } ?? false
        }
        if isWith(libraryRoot) { return .library }
        if volume.isStartupDisk || isWith(URL(fileURLWithPath: "/", isDirectory: true)) { return .mac }
        return volumes.isDiskImage(volume) ? .diskImage : nil
    }

    /// True when both settings store files under the same names in the same place: that is one copy, not two.
    static func isSamePlace(_ a: DestinationSettings, _ b: DestinationSettings) -> Bool {
        guard a.kind == b.kind else { return false }
        func same(_ x: String?, _ y: String?, _ missing: String = "") -> Bool {
            func plain(_ text: String?) -> String {
                (text ?? missing).trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).lowercased()
            }
            return plain(x) == plain(y)
        }
        return switch a.kind {
        case .local: a.volumeID == b.volumeID && same(a.path, b.path)
        case .sftp: same(a.host, b.host) && same(a.username, b.username) && same(a.path, b.path, "roll")
        case .s3: same(a.endpoint, b.endpoint) && same(a.bucket, b.bucket)
        }
    }

    static func isSameLogin(_ a: DestinationSettings, _ b: DestinationSettings) -> Bool {
        var (a, b) = (a, b)
        (a.path, b.path) = (nil, nil)
        return a.kind == .sftp && isSamePlace(a, b)
    }

    /// True when one path is full, and the other one can be its end: `/home/u/roll` and `roll`.
    static func canBeOneFolder(_ a: String, _ b: String) -> Bool {
        func plain(_ path: String) -> String {
            var path = path.trimmingCharacters(in: .whitespaces)
            while path.count > 1, path.hasSuffix("/") { path.removeLast() }
            return path
        }
        let (a, b) = (plain(a), plain(b))
        guard a.hasPrefix("/") != b.hasPrefix("/") else { return a == b }
        let (full, short) = a.hasPrefix("/") ? (a, b) : (b, a)
        return short.isEmpty || short == "." || full.hasSuffix("/" + short)
    }
}

/// What the status says about the disks of the places. A look takes about a millisecond, and the app asks twice a second.
struct DiskFacts {
    struct Key: Equatable {
        var mountChanges: UInt64
        var volumeIDs: [String?]
        var libraryRoot: URL
        var missing: [String?]
    }
    var key: Key?
    /// Both places can be seen, on one physical disk.
    var areOne = false
    /// By the id of the place. Nothing for a place that is no drive, and while its drive is away.
    var risky: [String: RiskyDisk] = [:]
}

extension Engine {
    /// The backup place on this disk. Such a disk is never a camera card, also when it has a `DCIM` folder.
    func backupPlace(on volume: MountedVolume) -> DestinationSettings? {
        let drives = currentConfig.destinations.filter { $0.volumeID != nil }
        guard !drives.isEmpty else { return nil }
        let id = engineHooks.volumes.volume(containing: volume.url)?.id ?? volume.volumeUUID
        return drives.first { $0.volumeID == id || $0.volumeID == volume.volumeUUID }
    }

    /// What is known of the disks of the places, found out again only after a change. `missing`: the drives that the workers
    /// miss. They can notice a disk before macOS says so.
    func diskFacts(missing: [String?]) -> DiskFacts {
        let volumes = engineHooks.volumes
        let config = currentConfig
        let ids = config.destinations.map(\.volumeID)
        guard ids.contains(where: { $0 != nil }) else { return DiskFacts() }
        let key = DiskFacts.Key(
            mountChanges: volumes.mountChanges(), volumeIDs: ids, libraryRoot: config.libraryRoot, missing: missing)
        if let known = knownDisks, known.key == key { return known }
        var facts = DiskFacts(key: key)
        let drives = config.destinations.compactMap { place in
            place.volumeID.flatMap(volumes.volume(id:)).map { (id: place.id, volume: $0) }
        }
        facts.areOne = drives.count == 2 && volumes.areOnOneDisk(drives[0].volume, drives[1].volume)
        for (id, volume) in drives {
            facts.risky[id] = DrivePlaces.riskyDisk(volume, libraryRoot: config.libraryRoot, volumes: volumes)
        }
        knownDisks = facts
        return facts
    }

    /// Checks a new or changed place, and makes the folder on a drive. Returns true when the folder was not there: then
    /// nothing that was copied to this place earlier is still in it. With `makesFolder` false the place is only read, for a
    /// recovery: then a backup that is there already is also good on the disk of the library.
    func preparePlace(_ settings: DestinationSettings, makesFolder: Bool = true) async throws -> Bool {
        let others = currentConfig.destinations.filter { $0.id != settings.id }
        let old = currentConfig.destinations.first { $0.id == settings.id }
        let isSaved = old?.sameLocation(as: settings) == true
        if let volumeID = settings.volumeID {
            let volumes = engineHooks.volumes
            let volume = try DrivePlaces.check(
                settings, libraryRoot: currentConfig.libraryRoot, others: others,
                isSaved: isSaved || !makesFolder, volumes: volumes)
            guard makesFolder else { return false }
            let drive = DriveDestination(
                id: settings.id, volumeID: volumeID, volumeName: volume.name, folder: settings.path ?? "", volumes: volumes)
            do {
                return try await drive.makeFolder()
            } catch {
                throw EngineError.invalidDestination(UploadWorker.describe(error))
            }
        }
        guard settings.kind != .local || isSaved || engineHooks.takesFolders else {
            throw EngineError.invalidDestination("A folder on this Mac is no backup place. Choose an external drive.")
        }
        if others.contains(where: { DrivePlaces.isSamePlace($0, settings) }) {
            throw EngineError.invalidDestination(Self.samePlaceMessage)
        }
        if let other = others.first(where: { DrivePlaces.isSameLogin($0, settings) }),
           old.map({ !$0.sameLocation(as: settings) || $0.hostKey == nil }) ?? true {
            try await refuseOneFolder(settings, other)
        }
        return false
    }

    static let samePlaceMessage =
        "This is the same place as your other backup. Choose another folder or bucket, so that one can fail."

    /// Two paths on one server can lead to one folder: `roll` and `/home/u/roll`, or a link. The place that is saved
    /// already asks its server. Without an answer, only paths that look like one folder are refused.
    private func refuseOneFolder(_ settings: DestinationSettings, _ other: DestinationSettings) async throws {
        let paths = (settings.path ?? "roll", other.path ?? "roll")
        // The password goes only to a server whose key the user trusted.
        if other.hostKey != nil, let server = destination(id: other.id) as? any PathResolving {
            let real = try? await Watchdog.value(
                engineHooks.watchdog, progressBased: false, limit: .seconds(30)
            ) { _ -> (String, String)? in
                guard let mine = try await server.realPath(of: paths.0), let theirs = try await server.realPath(of: paths.1)
                else { return nil }
                return (mine, theirs)
            }
            if let real {
                guard real.0 != real.1 else { throw EngineError.invalidDestination(Self.samePlaceMessage) }
                return
            }
        }
        guard !DrivePlaces.canBeOneFolder(paths.0, paths.1) else {
            throw EngineError.invalidDestination(
                "This can be the same folder as your other backup, and the server does not say. "
                    + "Choose a folder with another name.")
        }
    }

    /// Saves what the uploads found out about their servers without a connection test.
    func rememberWhatUploadsShowed() async {
        for settings in currentConfig.destinations {
            if let facts = (destination(id: settings.id) as? any FactFinding)?.learned() { await remember(facts, of: settings) }
        }
    }
}

extension PauseReason {
    /// The one reason that does not stop the other place.
    var isMissingDrive: Bool {
        if case .placeNotConnected = self { return true }
        return false
    }
}
