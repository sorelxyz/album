import Foundation

/// Why nothing leaves this Mac although the originals need more than the limit.
public enum SpaceBlock: Codable, Sendable, Hashable {
    case needsTwoPlaces
    /// Both places take hours to read.
    case needsReadablePlace
    /// Without a good recovery test nothing leaves.
    case recoveryTest(RecoveryTestReason)
    case notActiveMac
    case recovering
    case uploadsPaused
    case importing
    case keysNotReadable
    /// A place did not answer (its name).
    case noAnswer(place: String)
    /// Every original that could leave is still on its way to a place, in use, or on its card.
    case waitsForBackup
    /// The small copies are made only on power and when the Mac is not hot.
    case waitsForPower
    /// The small copies need space too: this many GB have to be free.
    case lowSpace(gigabytes: Int)
    /// The same, when only videos wait for it.
    case lowSpaceForVideos
    /// This Mac stopped while Album made a small copy (the name of the original). It is tried once more, a day later.
    case interrupted(name: String)
    /// Only originals are left that always stay.
    case onlyFixedOriginals
    /// The file cannot be removed: it is locked in the Finder, for example (its name).
    case refused(name: String)
    /// Both places read a file back to confirm it, and both need long for this one (its name): one answer is too old when
    /// the other one comes. The next try is a day later.
    case slowPlaces(name: String)
    /// The user wants to change this place (its name), and nothing but it has the originals: they stay here until then.
    case placeChanges(place: String)

    /// No place has said since the start of Album that this Mac is the active one, or this Mac still has to say it there.
    case activeMacNotKnown
    /// Photos of a recovery wait for their file.
    case photosWait

    /// The user can do something about it, and originals leave after that.
    public var isForUser: Bool {
        switch self {
        case .needsTwoPlaces, .recoveryTest: true
        default: false
        }
    }

    public var isLowSpace: Bool {
        switch self {
        case .lowSpace, .lowSpaceForVideos: true
        default: false
        }
    }

    /// One plain sentence for the settings.
    public var message: String {
        switch self {
        case .needsTwoPlaces: "Connect a second backup place first."
        case .needsReadablePlace: "Both backup places take hours to read. Album needs one that answers at once."
        case .recoveryTest(let reason): reason.message
        case .notActiveMac: "This library is used on another Mac now."
        case .recovering: "Your photos are still coming back from the backup."
        case .uploadsPaused: "Uploads are paused."
        case .importing: "Album is importing now."
        case .keysNotReadable: "Album cannot read its key in the keychain."
        case .noAnswer(let place): "\(place) does not answer now."
        case .waitsForBackup: "The other originals are new, in use, or not in both backup places yet."
        case .waitsForPower: "Album continues when this Mac is on power and not hot."
        case .lowSpace(let gigabytes): "This Mac has too little free space for small copies. Album needs \(gigabytes) GB."
        case .lowSpaceForVideos: "This Mac has too little free space for small copies of videos. Album needs 20 GB."
        case .interrupted(let name):
            "This Mac or Album stopped during the small copy of \(name), so Album tries it once more tomorrow."
        case .onlyFixedOriginals: "The other originals always stay on this Mac."
        case .refused(let name): "macOS does not let Album remove \(name) now, so Album tries again tomorrow."
        case .slowPlaces(let name): "Both backup places need too long to confirm \(name), so Album tries again tomorrow."
        case .placeChanges(let place): "Every original stays until you change \(place), for 7 days at most."
        case .activeMacNotKnown: "Album first asks your backup which Mac uses this library."
        case .photosWait: "Some photos still wait for their file. Until they are back, every original stays."
        }
    }
}

/// "Space on this Mac" in the settings.
public struct SpaceStatus: Codable, Sendable, Hashable {
    /// What the originals on this Mac need.
    public var usedBytes: Int64
    /// Nil: "Keep all originals".
    public var limitBytes: Int64?
    public var originalsHere: Int
    /// Photos and videos whose original is in the backup and not on this Mac.
    public var originalsOnlyInBackup: Int
    public var editingCopiesReady: Int
    /// Photos that have an editing copy or can get one.
    public var editingCopiesTotal: Int
    /// Originals that always stay, because no faithful small copy can be made of them.
    public var originalsWithoutCopy: Int
    /// Videos whose small copy did not work. They are tried again with a new version of Album or by `retrySmallCopies`.
    public var failedVideos: Int
    /// Photos whose small copy stopped this Mac twice. Only `retrySmallCopies` tries them again.
    public var failedPhotos: Int
    /// The size of all small copies, of photos and of videos.
    public var copiesBytes: Int64
    /// Why no small copies are made now, in one sentence, when some are missing and `blockedReason` does not say it.
    public var copiesWait: String?
    /// Originals on this Mac that are not what was imported (their file names). They are never removed.
    public var damagedOriginals: [String]
    /// Why nothing leaves, in one sentence. Nil when nothing has to leave or when it works.
    public var blockedReason: String?
    /// The user wants to change a backup place that has the only readable copy of some originals: how far it is, and when the
    /// place can be changed.
    public var placeChange: String?

    public init(
        usedBytes: Int64 = 0, limitBytes: Int64? = nil, originalsHere: Int = 0, originalsOnlyInBackup: Int = 0,
        editingCopiesReady: Int = 0, editingCopiesTotal: Int = 0, originalsWithoutCopy: Int = 0, failedVideos: Int = 0,
        failedPhotos: Int = 0, copiesBytes: Int64 = 0, copiesWait: String? = nil, damagedOriginals: [String] = [], blockedReason: String? = nil,
        placeChange: String? = nil
    ) {
        self.usedBytes = usedBytes
        self.limitBytes = limitBytes
        self.originalsHere = originalsHere
        self.originalsOnlyInBackup = originalsOnlyInBackup
        self.editingCopiesReady = editingCopiesReady
        self.editingCopiesTotal = editingCopiesTotal
        self.originalsWithoutCopy = originalsWithoutCopy
        self.failedVideos = failedVideos
        self.failedPhotos = failedPhotos
        self.copiesBytes = copiesBytes
        self.copiesWait = copiesWait
        self.damagedOriginals = damagedOriginals
        self.blockedReason = blockedReason
        self.placeChange = placeChange
    }

    /// After an update the old helper can answer for a moment: a field that it does not know is empty.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func number(_ key: CodingKeys) throws -> Int { try c.decodeIfPresent(Int.self, forKey: key) ?? 0 }
        self.init(
            usedBytes: try c.decodeIfPresent(Int64.self, forKey: .usedBytes) ?? 0,
            limitBytes: try c.decodeIfPresent(Int64.self, forKey: .limitBytes), originalsHere: try number(.originalsHere),
            originalsOnlyInBackup: try number(.originalsOnlyInBackup), editingCopiesReady: try number(.editingCopiesReady),
            editingCopiesTotal: try number(.editingCopiesTotal), originalsWithoutCopy: try number(.originalsWithoutCopy),
            failedVideos: try number(.failedVideos), failedPhotos: try number(.failedPhotos),
            copiesBytes: try c.decodeIfPresent(Int64.self, forKey: .copiesBytes) ?? 0,
            copiesWait: try c.decodeIfPresent(String.self, forKey: .copiesWait),
            damagedOriginals: try c.decodeIfPresent([String].self, forKey: .damagedOriginals) ?? [],
            blockedReason: try c.decodeIfPresent(String.self, forKey: .blockedReason),
            placeChange: try c.decodeIfPresent(String.self, forKey: .placeChange))
    }
}

/// What a limit would do, for the question before it is set.
public struct SpacePreview: Codable, Sendable, Hashable {
    /// Originals that can leave this Mac at once, and their size. Both backup places have them, and a small copy is here.
    public var leaving: Int
    public var leavingBytes: Int64
    /// Originals that leave after Album made their small copies. Both backup places have them too.
    public var afterCopies: Int
    public var afterCopiesBytes: Int64
    /// Originals that have to leave too, and that are not in both backup places yet.
    public var waiting: Int
    /// Why nothing leaves at first. Nil: it starts at once.
    public var block: SpaceBlock?
    /// Why Album cannot make the small copies for `afterCopies` now. `lowSpaceForVideos`: it can make the ones of the photos.
    public var copiesBlock: SpaceBlock?

    public var all: Int { leaving + afterCopies }
    public var allBytes: Int64 { leavingBytes + afterCopiesBytes }

    /// Nothing is in the way of the first ones.
    public var startsAtOnce: Bool {
        guard block == nil else { return false }
        return leaving > 0 || (afterCopies > 0 && (copiesBlock == nil || copiesBlock == .lowSpaceForVideos))
    }

    public init(
        leaving: Int = 0, leavingBytes: Int64 = 0, afterCopies: Int = 0, afterCopiesBytes: Int64 = 0, waiting: Int = 0,
        block: SpaceBlock? = nil, copiesBlock: SpaceBlock? = nil
    ) {
        self.leaving = leaving
        self.leavingBytes = leavingBytes
        self.afterCopies = afterCopies
        self.afterCopiesBytes = afterCopiesBytes
        self.waiting = waiting
        self.block = block
        self.copiesBlock = copiesBlock
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            leaving: try c.decodeIfPresent(Int.self, forKey: .leaving) ?? 0,
            leavingBytes: try c.decodeIfPresent(Int64.self, forKey: .leavingBytes) ?? 0,
            afterCopies: try c.decodeIfPresent(Int.self, forKey: .afterCopies) ?? 0,
            afterCopiesBytes: try c.decodeIfPresent(Int64.self, forKey: .afterCopiesBytes) ?? 0,
            waiting: try c.decodeIfPresent(Int.self, forKey: .waiting) ?? 0,
            block: try c.decodeIfPresent(SpaceBlock.self, forKey: .block),
            copiesBlock: try c.decodeIfPresent(SpaceBlock.self, forKey: .copiesBlock))
    }
}

/// What the edit panel and the player open.
public enum EditSource: Codable, Sendable, Hashable {
    case original(URL)
    /// The editing copy of a photo (`EditRenderSource(editingCopy:)`), or the small video of a video.
    case editingCopy(URL)

    public var url: URL {
        switch self {
        case .original(let url), .editingCopy(let url): url
        }
    }
}
