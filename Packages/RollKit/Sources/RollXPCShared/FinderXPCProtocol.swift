import Foundation

/// The helper's read-only service for the Finder folder (the File Provider extension `RollFinder`), on the Mach
/// service `<team>.app.roll.finder`. A sandboxed extension may look up Mach services whose names begin with an
/// app group it belongs to (`<team>.app.roll`). The service lists the library, opens originals, and moves an original
/// that the user deleted in Finder to Recently Deleted (as a delete in the app); nothing else.
@objc public protocol FinderXPCProtocol {
    /// The folders or files in `path`: "" is the root (years), `YYYY` lists months, `YYYY/MM` lists originals.
    /// Entries come back in the order of `FinderEntry.path`'s parts; `name` is what Finder shows.
    func children(ofFolder path: String, reply: @escaping ([FinderEntry]) -> Void)
    /// A read-only handle on the original (downloaded first when it is not on this Mac), or an error text.
    func openOriginal(assetID: Int64, reply: @escaping (FileHandle?, String?) -> Void)
    /// A number that changes when the tree changes (assets added, deleted or restored).
    func changeToken(reply: @escaping (Int64) -> Void)
    /// Moves the asset to Recently Deleted (the user deleted it in Finder). Replies nil, or an error text.
    func moveToRecentlyDeleted(assetID: Int64, reply: @escaping (String?) -> Void)
}

/// One folder or file of the Finder folder. `path` is its identifier: `YYYY`, `YYYY/MM`, or `YYYY/MM/#<assetID>` for a
/// file. A file's identifier never holds its name: the name of a twin can change (" (2)" goes away when the earlier
/// twin is deleted), and Finder must see that as a rename of the same item, never as another file at the old name.
@objc(RollFinderEntry)
public final class FinderEntry: NSObject, NSSecureCoding, Sendable {
    public let path: String
    public let name: String
    public let isFolder: Bool
    /// Bytes of the original; 0 for folders.
    public let size: Int64
    /// The capture date (of the newest original in a folder).
    public let modified: Date
    /// The asset of a file; 0 for folders.
    public let assetID: Int64

    public init(path: String, name: String, isFolder: Bool, size: Int64, modified: Date, assetID: Int64) {
        self.path = path
        self.name = name
        self.isFolder = isFolder
        self.size = size
        self.modified = modified
        self.assetID = assetID
    }

    public static var supportsSecureCoding: Bool { true }

    public func encode(with coder: NSCoder) {
        coder.encode(path as NSString, forKey: "path")
        coder.encode(name as NSString, forKey: "name")
        coder.encode(isFolder, forKey: "isFolder")
        coder.encode(size, forKey: "size")
        coder.encode(modified as NSDate, forKey: "modified")
        coder.encode(assetID, forKey: "assetID")
    }

    public init?(coder: NSCoder) {
        guard let path = coder.decodeObject(of: NSString.self, forKey: "path") as String?,
              let name = coder.decodeObject(of: NSString.self, forKey: "name") as String?,
              let modified = coder.decodeObject(of: NSDate.self, forKey: "modified") as Date?
        else { return nil }
        self.path = path
        self.name = name
        isFolder = coder.decodeBool(forKey: "isFolder")
        size = coder.decodeInt64(forKey: "size")
        self.modified = modified
        assetID = coder.decodeInt64(forKey: "assetID")
    }

    override public func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? FinderEntry else { return false }
        return path == other.path && name == other.name && isFolder == other.isFolder && size == other.size
            && modified == other.modified && assetID == other.assetID
    }

    override public var hash: Int {
        var hasher = Hasher()
        hasher.combine(path)
        hasher.combine(assetID)
        return hasher.finalize()
    }

    override public var description: String {
        "FinderEntry(\(path), \(isFolder ? "folder" : "asset \(assetID), \(size) bytes"))"
    }
}

public enum RollFinderXPC {
    /// The extension's bundle id (embedded in Album.app).
    public static let extensionBundleID = "app.roll.Roll.Finder"
    /// The app group of the app, the helper and the extension is `<team>.app.roll`; the service is in it.
    static let serviceSuffix = "app.roll.finder"

    /// `<team>.app.roll.finder`; nil for a value that is not a team id.
    public static func serviceName(teamID: String) -> String? {
        guard RollXPC.isValidTeamID(teamID) else { return nil }
        return "\(teamID).\(serviceSuffix)"
    }

    /// The requirement the helper puts on clients of the Finder service: the extension, signed by `teamID`.
    public static func clientRequirement(teamID: String) -> String? {
        RollXPC.requirement(identifier: extensionBundleID, teamID: teamID)
    }

    /// The interface of the service (both sides use it).
    public static func interface() -> NSXPCInterface {
        let interface = NSXPCInterface(with: FinderXPCProtocol.self)
        let entries = NSSet(array: [NSArray.self, FinderEntry.self]) as! Set<AnyHashable>
        interface.setClasses(
            entries, for: #selector(FinderXPCProtocol.children(ofFolder:reply:)), argumentIndex: 0, ofReply: true)
        return interface
    }
}
