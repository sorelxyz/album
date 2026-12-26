import Foundation
import IOKit
import SystemConfiguration

/// How the engine recognises the Mac it runs on.
struct MacIdentity: Sendable {
    /// The hardware id of this Mac. It never leaves the Mac: the catalog holds a salted digest of it.
    var hardware: @Sendable () -> String?
    /// The name in System Settings → General → Sharing.
    var name: @Sendable () -> String?

    static let live = MacIdentity(hardware: { platformUUID() }, name: { SCDynamicStoreCopyComputerName(nil, nil) as String? })

    /// What the catalog keeps to know this Mac again: a digest that says nothing about the hardware by itself.
    func digest(macID: String) -> String? {
        hardware().map { id in
            var hasher = SHA256Hasher()
            hasher.update(Data("\(macID)|\(id)".utf8))
            return hasher.hex()
        }
    }

    private static func platformUUID() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        return IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
    }
}
