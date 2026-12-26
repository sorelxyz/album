import Darwin
import Foundation
import IOKit
import notify
import Synchronization

/// A disk that is mounted now.
public struct DriveVolume: Sendable, Hashable {
    /// The UUID of the volume: it stays the same on every Mac and under every mount point, and no other disk has it.
    public var id: String
    public var name: String
    /// The mount point, e.g. `/Volumes/Photos`.
    public var url: URL
    /// The disk that macOS runs from (also its other volumes: a second copy there dies with the first).
    public var isStartupDisk: Bool

    public init(id: String, name: String, url: URL, isStartupDisk: Bool = false) {
        self.id = id
        self.name = name
        self.url = url
        self.isStartupDisk = isStartupDisk
    }
}

/// Finds mounted disks. Tests give folders the role of disks.
public protocol VolumeFinding: Sendable {
    /// The mounted disk with this UUID, or nil while it is not connected.
    func volume(id: String) -> DriveVolume?
    /// The disk that holds `folder` (or its nearest folder that exists), or nil for a network folder and for a disk
    /// without a UUID.
    func volume(containing folder: URL) -> DriveVolume?
    /// True when both volumes are on one physical disk (two partitions, or two volumes in one container): both are gone when
    /// it breaks. False when that is not known.
    func areOnOneDisk(_ a: DriveVolume, _ b: DriveVolume) -> Bool
    /// True for a volume whose disk is a file on another disk.
    func isDiskImage(_ volume: DriveVolume) -> Bool
    /// Another number once a disk was mounted or removed.
    func mountChanges() -> UInt64
}

/// The disks that are mounted on this Mac, asked anew each time. Network volumes are never asked: a server that is gone
/// would hold the caller.
public struct MountedVolumes: VolumeFinding {
    public init() {}

    public func volume(id: String) -> DriveVolume? {
        Self.mounts().lazy.compactMap(Self.describe).first { $0.id == id }
    }

    public func volume(containing folder: URL) -> DriveVolume? {
        var path = folder.path
        while true {
            var info = statfs()
            if statfs(path, &info) == 0 { return Self.describe(info) }
            guard errno == ENOENT || errno == ENOTDIR, path != "/", !path.isEmpty else { return nil }
            path = (path as NSString).deletingLastPathComponent
        }
    }

    public func areOnOneDisk(_ a: DriveVolume, _ b: DriveVolume) -> Bool {
        !Self.physicalDisks(under: a.url).isDisjoint(with: Self.physicalDisks(under: b.url))
    }

    public func mountChanges() -> UInt64 { MountNotices.shared.count() }

    public func isDiskImage(_ volume: DriveVolume) -> Bool {
        guard let media = Self.media(under: volume.url) else { return false }
        defer { IOObjectRelease(media) }
        let connection = IORegistryEntrySearchCFProperty(
            media, kIOServicePlane, "Protocol Characteristics" as CFString, kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? [String: Any]
        return connection?["Physical Interconnect Location"] as? String == "File"
    }

    /// The disks that a volume lies on; more than one for a volume over several disks. Empty when that is not known. The
    /// number in `/dev/disk5s1` is not enough: an APFS container has a number of its own.
    private static func physicalDisks(under mountPoint: URL) -> Set<UInt64> {
        guard let media = media(under: mountPoint) else { return [] }
        defer { IOObjectRelease(media) }
        return topMedia(over: media)
    }

    /// The registry entry of the volume that is mounted there. The caller releases it.
    private static func media(under mountPoint: URL) -> io_service_t? {
        var info = statfs()
        guard statfs(mountPoint.path, &info) == 0 else { return nil }
        let device = text(info.f_mntfromname)
        guard device.hasPrefix("/dev/disk") else { return nil }
        let media = IOServiceGetMatchingService(
            kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, String(device.dropFirst(5))))
        return media == 0 ? nil : media
    }

    /// The registry ids of the highest media over `entry` (or of `entry` itself): a partition is under its disk, and a
    /// container is under its partition.
    private static func topMedia(over entry: io_registry_entry_t) -> Set<UInt64> {
        var above = Set<UInt64>()
        var parents: io_iterator_t = 0
        if IORegistryEntryGetParentIterator(entry, kIOServicePlane, &parents) == KERN_SUCCESS {
            while case let parent = IOIteratorNext(parents), parent != 0 {
                above.formUnion(topMedia(over: parent))
                IOObjectRelease(parent)
            }
            IOObjectRelease(parents)
        }
        guard above.isEmpty, IOObjectConformsTo(entry, "IOMedia") != 0 else { return above }
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS ? [id] : []
    }

    private static func mounts() -> [statfs] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        // Room for disks that are mounted in between.
        var list = Array(repeating: statfs(), count: Int(count) + 8)
        let filled = getfsstat(&list, Int32(list.count * MemoryLayout<statfs>.stride), MNT_NOWAIT)
        return filled > 0 ? Array(list.prefix(Int(filled))) : []
    }

    private static func describe(_ info: statfs) -> DriveVolume? {
        guard info.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
        let url = URL(fileURLWithPath: text(info.f_mntonname), isDirectory: true)
        guard let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeNameKey]),
              let id = values.volumeUUIDString
        else { return nil }
        return DriveVolume(
            id: id, name: values.volumeName ?? url.lastPathComponent, url: url, isStartupDisk: isStartupDisk(info))
    }

    /// `/`, the volumes of macOS under `/System/Volumes`, and every volume in the same container.
    private static func isStartupDisk(_ info: statfs) -> Bool {
        let mountPoint = text(info.f_mntonname)
        if mountPoint == "/" || mountPoint.hasPrefix("/System/Volumes/") { return true }
        var root = statfs()
        guard statfs("/", &root) == 0, let own = disk(text(info.f_mntfromname)) else { return false }
        return own == disk(text(root.f_mntfromname))
    }

    /// `disk3` of `/dev/disk3s5`.
    static func disk(_ device: String) -> Substring? {
        device.firstMatch(of: /^\/dev\/(disk[0-9]+)/)?.output.1
    }

    private static func text<T>(_ tuple: T) -> String {
        withUnsafeBytes(of: tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}

/// Counts the notices of macOS about mounted and removed disks. They need no run loop, and a check only reads shared memory.
private final class MountNotices: Sendable {
    static let shared = MountNotices()
    /// Nil when macOS gives no notices: then each question counts as a change.
    private let tokens: [Int32?]
    private let changes = Mutex<UInt64>(0)

    private init() {
        tokens = [kNotifyVFSMount, kNotifyVFSUnmount].map { name in
            var token: Int32 = 0
            return notify_register_check(name, &token) == NOTIFY_STATUS_OK ? token : nil
        }
    }

    func count() -> UInt64 {
        changes.withLock { changes in
            for token in tokens {
                var isNew: Int32 = 1
                if let token, notify_check(token, &isNew) != NOTIFY_STATUS_OK { isNew = 1 }
                if isNew != 0 { changes += 1 }
            }
            return changes
        }
    }
}
