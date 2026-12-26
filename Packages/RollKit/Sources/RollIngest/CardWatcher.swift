import DiskArbitration
import Foundation

/// A mounted file system volume.
public struct MountedVolume: Sendable, Hashable {
    public var url: URL
    public var name: String
    public var volumeUUID: String?
    public var isRemovable: Bool

    public init(url: URL, name: String, volumeUUID: String?, isRemovable: Bool) {
        self.url = url
        self.name = name
        self.volumeUUID = volumeUUID
        self.isRemovable = isRemovable
    }

    /// The id of the camera card on this volume (`CardSummary.id`): the volume UUID, or the mount point without one.
    public var cardID: String {
        volumeUUID ?? url.standardizedFileURL.path
    }

    /// Describes the volume mounted at `url` (name from the file system, UUID and removable
    /// flag from DiskArbitration, with URL resource values as the fallback).
    public static func describe(_ url: URL) -> MountedVolume {
        let values = try? url.resourceValues(forKeys: [
            .volumeNameKey, .volumeUUIDStringKey, .volumeIsRemovableKey, .volumeIsEjectableKey,
        ])
        var uuid = values?.volumeUUIDString
        var removable = (values?.volumeIsRemovable ?? false) || (values?.volumeIsEjectable ?? false)

        if let session = DASessionCreate(kCFAllocatorDefault),
           let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, url as CFURL),
           let description = DADiskCopyDescription(disk) as? [CFString: Any] {
            if let value = description[kDADiskDescriptionVolumeUUIDKey],
               CFGetTypeID(value as CFTypeRef) == CFUUIDGetTypeID(),
               let string = CFUUIDCreateString(kCFAllocatorDefault, (value as! CFUUID)) {
                uuid = string as String
            }
            let mediaRemovable = description[kDADiskDescriptionMediaRemovableKey] as? Bool ?? false
            let mediaEjectable = description[kDADiskDescriptionMediaEjectableKey] as? Bool ?? false
            removable = removable || mediaRemovable || mediaEjectable
        }
        return MountedVolume(
            url: url.standardizedFileURL,
            name: values?.volumeName ?? url.lastPathComponent,
            volumeUUID: uuid,
            isRemovable: removable
        )
    }
}

/// Watches for volumes being mounted and unmounted.
///
/// It uses DiskArbitration on a dispatch queue, not `NSWorkspace` notifications: the engine runs in
/// RollHelper, a launch agent with no AppKit run loop, and there `NSWorkspace.didMountNotification`
/// never arrives (a card inserted after the helper started was not seen until the helper restarted).
/// Callbacks run on an internal serial queue, not on the main thread. Each mounted volume is reported
/// once, until it is unmounted.
public final class CardWatcher: @unchecked Sendable {
    private let handler: Handler
    private let queue = DispatchQueue(label: "app.roll.CardWatcher", qos: .utility)
    private let lock = NSLock()
    private var session: DASession?
    private var context: Unmanaged<Handler>?

    public init(
        onMount: @escaping @Sendable (MountedVolume) -> Void,
        onUnmount: @escaping @Sendable (URL) -> Void
    ) {
        handler = Handler(onMount: onMount, onUnmount: onUnmount)
    }

    deinit {
        stop()
    }

    /// Starts observing. Calling it again while started does nothing.
    /// Volumes that are already mounted are not reported; use `mountedVolumes()` for those.
    public func start() {
        lock.lock()
        defer { lock.unlock() }
        guard session == nil, let session = DASessionCreate(kCFAllocatorDefault) else { return }
        let context = Unmanaged.passRetained(handler)
        let pointer = context.toOpaque()
        queue.sync { handler.seedMounted(session: session) }
        DARegisterDiskDescriptionChangedCallback(
            session, nil, [kDADiskDescriptionVolumePathKey] as CFArray,
            { disk, _, pointer in
                guard let pointer else { return }
                Unmanaged<Handler>.fromOpaque(pointer).takeUnretainedValue().changed(disk)
            }, pointer)
        DARegisterDiskDisappearedCallback(
            session, nil,
            { disk, pointer in
                guard let pointer else { return }
                Unmanaged<Handler>.fromOpaque(pointer).takeUnretainedValue().disappeared(disk)
            }, pointer)
        DASessionSetDispatchQueue(session, queue)
        self.session = session
        self.context = context
    }

    public func stop() {
        lock.lock()
        let session = self.session
        let context = self.context
        self.session = nil
        self.context = nil
        lock.unlock()
        guard let session else { return }
        DASessionSetDispatchQueue(session, nil)
        // A callback already queued still runs on `queue`; release the handler after it.
        queue.async { context?.release() }
    }

    /// The volumes mounted now, hidden system volumes excluded.
    public static func mountedVolumes() -> [MountedVolume] {
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeNameKey, .volumeUUIDStringKey, .volumeIsRemovableKey],
            options: [.skipHiddenVolumes]
        ) ?? []
        return urls.map(MountedVolume.describe)
    }

    /// Turns DiskArbitration events into mount and unmount reports. Used only on `queue`.
    final class Handler: @unchecked Sendable {
        private let onMount: @Sendable (MountedVolume) -> Void
        private let onUnmount: @Sendable (URL) -> Void
        /// The mount point of each mounted disk, by BSD name. Volumes mounted before `start()` are in it
        /// from the start (they are reported by `mountedVolumes()`, not here), so their unmount is reported.
        private var mounted: [String: URL] = [:]

        init(onMount: @escaping @Sendable (MountedVolume) -> Void, onUnmount: @escaping @Sendable (URL) -> Void) {
            self.onMount = onMount
            self.onUnmount = onUnmount
        }

        func seedMounted(session: DASession) {
            for volume in CardWatcher.mountedVolumes() {
                guard let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, volume.url as CFURL),
                      let name = Self.bsdName(disk) else { continue }
                mounted[name] = volume.url.standardizedFileURL
            }
        }

        func changed(_ disk: DADisk) {
            guard let name = Self.bsdName(disk) else { return }
            let description = DADiskCopyDescription(disk) as? [CFString: Any]
            if let url = description?[kDADiskDescriptionVolumePathKey] as? URL {
                volumeMounted(at: url.standardizedFileURL, bsdName: name)
            } else {
                volumeUnmounted(bsdName: name)
            }
        }

        func disappeared(_ disk: DADisk) {
            guard let name = Self.bsdName(disk) else { return }
            volumeUnmounted(bsdName: name)
        }

        func volumeMounted(at url: URL, bsdName: String) {
            guard mounted[bsdName] != url else { return }
            if let old = mounted[bsdName] { onUnmount(old) }
            mounted[bsdName] = url
            onMount(MountedVolume.describe(url))
        }

        func volumeUnmounted(bsdName: String) {
            guard let url = mounted.removeValue(forKey: bsdName) else { return }
            onUnmount(url)
        }

        private static func bsdName(_ disk: DADisk) -> String? {
            DADiskGetBSDName(disk).map { String(cString: $0) }
        }
    }
}
