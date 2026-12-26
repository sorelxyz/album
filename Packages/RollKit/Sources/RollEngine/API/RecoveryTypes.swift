import Foundation

/// What the user typed to open a backup. It is held for one call and never saved or logged.
public enum RecoveryKey: Codable, Hashable, Sendable {
    case passphrase(String)
    /// The paper key (`AGE-SECRET-KEY-1…`).
    case paperKey(String)
    /// Both: a backup that no version with recovery has updated needs the two.
    case both(passphrase: String, paperKey: String)

    static let paperKeyPrefix = "AGE-SECRET-KEY-1"

    /// One field takes both: a text that starts like a paper key is one, in any case and with spaces or line breaks in it
    /// (it is copied from paper). Everything else is a passphrase, exactly as typed.
    public static func parse(_ text: String) -> RecoveryKey {
        paperKey(in: text).map(RecoveryKey.paperKey) ?? .passphrase(text)
    }

    /// The paper key without the white space, in upper case; nil when the text is no paper key.
    static func paperKey(in text: String) -> String? {
        let compact = String(String.UnicodeScalarView(
            text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })).uppercased()
        return compact.hasPrefix(paperKeyPrefix) ? compact : nil
    }
}

/// A key is never in a log, a message or a dump.
extension RecoveryKey: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String {
        switch self {
        case .passphrase: "RecoveryKey.passphrase(hidden)"
        case .paperKey: "RecoveryKey.paperKey(hidden)"
        case .both: "RecoveryKey.both(hidden)"
        }
    }

    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// Which key opened a backup.
public enum RecoveryKeyKind: String, Codable, Sendable, Hashable {
    case passphrase, paperKey, both
}

/// A library in the connected cloud copies, as `findLibrary` found it.
public struct FoundLibrary: Codable, Sendable, Hashable {
    /// Names this search for `recoverLibrary`. It is valid for 30 minutes.
    public var id: String
    /// The Mac that the library is used on, when the backup says so.
    public var macName: String?
    /// The suggested copy first, then earlier ones.
    public var copies: [LibraryCopy]
    /// The backup has no copy of the daily key for the paper key alone, so next time it asks for both keys too.
    public var needsBothKeys: Bool

    public init(id: String, macName: String?, copies: [LibraryCopy], needsBothKeys: Bool) {
        self.id = id
        self.macName = macName
        self.copies = copies
        self.needsBothKeys = needsBothKeys
    }
}

/// One saved state of the library.
public struct LibraryCopy: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var date: Date
    public var macName: String?
    public var photos: Int
    public var videos: Int
    public var collections: Int
    public var edits: Int
    public var people: Int
    /// Photos and videos in the cloud that this copy does not know. They come back too.
    public var addedLater: Int
    /// The copy to offer first. At most one has it.
    public var isSuggested: Bool
    /// One sentence about this copy that the user must know before the choice.
    public var note: String?

    static let detailsOnlyID = "details"
    /// No saved copy opens, so the library comes from the details file of each photo. `addedLater` is then its whole size.
    public var isDetailsOnly: Bool { id == Self.detailsOnlyID }

    public init(
        id: String, date: Date, macName: String?, photos: Int, videos: Int, collections: Int, edits: Int, people: Int,
        addedLater: Int, isSuggested: Bool, note: String? = nil
    ) {
        self.id = id
        self.date = date
        self.macName = macName
        self.photos = photos
        self.videos = videos
        self.collections = collections
        self.edits = edits
        self.people = people
        self.addedLater = addedLater
        self.isSuggested = isSuggested
        self.note = note
    }
}

/// How far a recovery is.
public struct RecoveryStatus: Codable, Sendable, Hashable {
    public enum Phase: Codable, Sendable, Hashable {
        case idle
        /// The library is being put together. Nothing on this Mac has changed yet.
        case loading
        /// The library is here; `done` of `total` pictures are back.
        case fillingIn(done: Int, total: Int)
    }

    public var phase: Phase
    /// Photos of the library whose original is in no cloud that Album can read.
    public var waiting: [WaitingPhoto]
    public var message: String?

    public init(phase: Phase, waiting: [WaitingPhoto] = [], message: String? = nil) {
        self.phase = phase
        self.waiting = waiting
        self.message = message
    }

    public static let idle = RecoveryStatus(phase: .idle)
}

/// A photo that waits for its file: an import of the same file completes it, with its edits and collections.
public struct WaitingPhoto: Codable, Sendable, Hashable, Identifiable {
    public enum Reason: String, Codable, Sendable, Hashable {
        /// It never reached a cloud, as far as the recovered copy knows.
        case neverUploaded
        /// It was in a cloud, and no cloud has it now. This is an error.
        case missing
        /// It can be in the cloud copy that is not connected or did not answer.
        case otherCopy
        /// It is only in a cold archive, which takes hours to read.
        case archived
    }

    public var assetID: Int64
    public var name: String
    public var date: Date
    public var reason: Reason

    public var id: Int64 { assetID }

    public init(assetID: Int64, name: String, date: Date, reason: Reason) {
        self.assetID = assetID
        self.name = name
        self.date = date
        self.reason = reason
    }
}

/// The answer of "Test recovery".
public struct RecoveryTestResult: Codable, Sendable, Hashable {
    /// Why a test ended before it looked at the photos.
    public enum Ending: String, Codable, Sendable, Hashable {
        /// A backup place gave no answer, or none in time. It says nothing about the library.
        case stopped
        /// The key is right, and the backup has no photos.
        case nothingToRecover
        /// Only a newer version of Album can read the backup.
        case newerAlbum
        /// This Mac has too little free space for the test.
        case diskFull
        case failed
    }

    /// The library can come back completely with this key.
    public var ok: Bool
    public var date: Date
    /// Photos and videos of the recovered library, those added after the catalog copy included.
    public var photosInCatalog: Int
    /// How many of them each cloud copy has, by destination id.
    public var photosFound: [String: Int]
    /// Originals that were downloaded, decrypted and compared.
    public var filesChecked: Int
    public var keyKind: RecoveryKeyKind
    /// What is wrong, one sentence each.
    public var problems: [String]
    /// True when the passphrase was one from before the last change: it opens the backup only as long as its copy is there.
    /// Nil for the paper key, and in a result of an older version of Album.
    public var usedOldPassphrase: Bool?
    /// Nil when the test looked at the photos: only then `ok` and the numbers are about the library.
    public var ending: Ending?
    /// What single backup places do not have. Each one has its sentence in `problems` too. Nil in a result of an older version of
    /// Album, which did not look for it.
    public var gaps: [PlaceGap]?

    /// The library came back in the test, and not every backup place alone can bring it back with this key.
    public var hasOnlyGaps: Bool {
        guard let gaps, !gaps.isEmpty, ending == nil else { return false }
        return Set(problems).isSubset(of: gaps.map(\.problem))
    }

    /// Nothing is wrong: this Mac still has to send something to a backup place. The test can run again after that.
    public var isTooEarly: Bool { hasOnlyGaps && gaps?.allSatisfy { $0.state == .onItsWay } == true }

    public init(
        ok: Bool, date: Date, photosInCatalog: Int, photosFound: [String: Int], filesChecked: Int,
        keyKind: RecoveryKeyKind, problems: [String], usedOldPassphrase: Bool? = nil, ending: Ending? = nil,
        gaps: [PlaceGap]? = nil
    ) {
        self.gaps = gaps
        self.ok = ok
        self.date = date
        self.photosInCatalog = photosInCatalog
        self.photosFound = photosFound
        self.filesChecked = filesChecked
        self.keyKind = keyKind
        self.problems = problems
        self.usedOldPassphrase = usedOldPassphrase
        self.ending = ending
    }
}

/// Something that a backup place needs to bring the library back when it is the only one left, and that it does not have.
public struct PlaceGap: Codable, Sendable, Hashable {
    public enum Part: String, Codable, Sendable, Hashable, CaseIterable {
        /// A copy of the daily key that the typed passphrase opens, and one that the typed paper key opens.
        case passphraseCopy, paperKeyCopy
        case libraryInformation
        case catalogCopy
    }

    public enum State: String, Codable, Sendable, Hashable {
        /// This Mac did not send it yet, and does that by itself.
        case onItsWay
        /// It was there. The daily look sends it again.
        case lost
        /// Album does not repair it by itself: this Mac has nothing to send, or the file in the place is damaged.
        case stays
    }

    /// The destination id.
    public var place: String
    public var parts: [Part]
    public var state: State
    public var problem: String

    public init(place: String, parts: [Part], state: State, problem: String) {
        self.place = place
        self.parts = parts
        self.state = state
        self.problem = problem
    }
}

/// Why the last recovery test says nothing about the backup of today. The engine has the one rule (`recoveryTestReason`).
public enum RecoveryTestReason: String, Codable, Sendable, Hashable, CaseIterable {
    case neverTested
    /// It found something wrong.
    case lastTestFailed
    /// It ended before it looked at the photos, because the network went away for example, or a backup place does not have
    /// everything yet (`isTooEarly`). The good test before it does not count.
    case lastTestStopped
    case tooOld
    case passphraseChanged
    case paperKeyChanged
    /// A backup place was added, replaced or removed.
    case placeChanged

    /// One plain sentence for the settings.
    public var message: String {
        switch self {
        case .neverTested: "Test the recovery first."
        case .lastTestFailed: "The last test found a problem. Test the recovery again."
        case .lastTestStopped: "The last test was not complete. Test the recovery again."
        case .tooOld: "Test the recovery again: the last test was more than six months ago."
        case .passphraseChanged: "Test the recovery again: your passphrase changed after the last test."
        case .paperKeyChanged: "Test the recovery again: your paper key changed after the last test."
        case .placeChanged: "Test the recovery again: your backup places changed after the last test."
        }
    }
}

/// The answer to a typed paper key.
public struct PaperKeyCheck: Codable, Sendable, Hashable {
    public var isRight: Bool
    /// The names of the backup places where the right key opened a copy. Empty: there is no place. Nil: a helper from before does not
    /// say it.
    public var places: [String]?

    public init(isRight: Bool, places: [String]? = nil) {
        self.isRight = isRight
        self.places = places
    }
}

/// What Settings shows about the keys and the active Mac.
public struct KeysStatus: Codable, Sendable, Hashable {
    public struct ActiveMac: Codable, Sendable, Hashable {
        public var isThisMac: Bool
        /// The active Mac's name; nil when it is not known.
        public var name: String?

        public init(isThisMac: Bool, name: String?) {
            self.isThisMac = isThisMac
            self.name = name
        }
    }

    public var passphraseSetAt: Date?
    /// A backup place has the copy that the newest passphrase opens, so it works on a new Mac. Nil without keys.
    public var passphraseInBackup: Bool?
    public var paperKeyCheckedAt: Date?
    public var lastTest: RecoveryTestResult?
    /// Why `lastTest` does not count. Nil: it counts, or the answer is from a helper that does not know this yet.
    public var testReason: RecoveryTestReason?
    public var activeMac: ActiveMac
    /// Since when another Mac is the active one; nil when this Mac is, or when it is not known.
    public var activeSince: Date?
    /// The catalog came from another Mac (Migration Assistant, a backup of the disk): `findLibrary` asks for a key, then
    /// `takeOverLibrary` makes this Mac the active one.
    public var movedFromAnotherMac: Bool
    /// When the user typed a new passphrase whose copy is not in the backup yet; nil when there is none.
    public var newPassphraseSince: Date?
    /// While a new passphrase waits: true when a backup place has the copy for an earlier one. It was set at `passphraseSetAt`, which is
    /// nil when nobody knows. False: no passphrase opens the backup. Nil: this Mac cannot say.
    public var oldPassphraseInBackup: Bool?
    /// While a new passphrase waits: whether a backup place has the copy for the paper key.
    public var paperKeyInBackup: Bool?
    /// The names of the backup places that no passphrase opens, on a Mac that has no copy for one to send there: its library came back
    /// with the paper key. A new passphrase goes to every place. Nil when there is no such place.
    public var placesWithoutPassphrase: [String]?
    /// Each of the two keys alone opens every backup place, as far as this Mac knows. Nil without a backup, and from a helper from before.
    public var keysOpenEveryPlace: Bool?
    /// True on a Mac that took the library over and gave it up again: a backup place answered later, and another Mac had saved a
    /// newer library there. Nil in every other case.
    public var otherMacHasNewerWork: Bool?

    public init(
        passphraseSetAt: Date? = nil, paperKeyCheckedAt: Date? = nil, lastTest: RecoveryTestResult? = nil,
        testReason: RecoveryTestReason? = nil, activeMac: ActiveMac, activeSince: Date? = nil, movedFromAnotherMac: Bool = false,
        passphraseInBackup: Bool? = nil, newPassphraseSince: Date? = nil, otherMacHasNewerWork: Bool? = nil,
        oldPassphraseInBackup: Bool? = nil, paperKeyInBackup: Bool? = nil, placesWithoutPassphrase: [String]? = nil,
        keysOpenEveryPlace: Bool? = nil
    ) {
        self.placesWithoutPassphrase = placesWithoutPassphrase
        self.keysOpenEveryPlace = keysOpenEveryPlace
        self.oldPassphraseInBackup = oldPassphraseInBackup
        self.paperKeyInBackup = paperKeyInBackup
        self.newPassphraseSince = newPassphraseSince
        self.otherMacHasNewerWork = otherMacHasNewerWork
        self.passphraseSetAt = passphraseSetAt
        self.passphraseInBackup = passphraseInBackup
        self.paperKeyCheckedAt = paperKeyCheckedAt
        self.lastTest = lastTest
        self.testReason = testReason
        self.activeMac = activeMac
        self.activeSince = activeSince
        self.movedFromAnotherMac = movedFromAnotherMac
    }

    enum CodingKeys: String, CodingKey {
        case passphraseSetAt, passphraseInBackup, paperKeyCheckedAt, lastTest, testReason, activeMac, activeSince, movedFromAnotherMac
        case newPassphraseSince, otherMacHasNewerWork, oldPassphraseInBackup, paperKeyInBackup, placesWithoutPassphrase
        case keysOpenEveryPlace
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        passphraseSetAt = try c.decodeIfPresent(Date.self, forKey: .passphraseSetAt)
        passphraseInBackup = try c.decodeIfPresent(Bool.self, forKey: .passphraseInBackup)
        paperKeyCheckedAt = try c.decodeIfPresent(Date.self, forKey: .paperKeyCheckedAt)
        lastTest = try c.decodeIfPresent(RecoveryTestResult.self, forKey: .lastTest)
        testReason = try c.decodeIfPresent(RecoveryTestReason.self, forKey: .testReason)
        activeMac = try c.decode(ActiveMac.self, forKey: .activeMac)
        activeSince = try c.decodeIfPresent(Date.self, forKey: .activeSince)
        movedFromAnotherMac = try c.decodeIfPresent(Bool.self, forKey: .movedFromAnotherMac) ?? false
        newPassphraseSince = try c.decodeIfPresent(Date.self, forKey: .newPassphraseSince)
        otherMacHasNewerWork = try c.decodeIfPresent(Bool.self, forKey: .otherMacHasNewerWork)
        oldPassphraseInBackup = try c.decodeIfPresent(Bool.self, forKey: .oldPassphraseInBackup)
        paperKeyInBackup = try c.decodeIfPresent(Bool.self, forKey: .paperKeyInBackup)
        placesWithoutPassphrase = try c.decodeIfPresent([String].self, forKey: .placesWithoutPassphrase)
        keysOpenEveryPlace = try c.decodeIfPresent(Bool.self, forKey: .keysOpenEveryPlace)
    }
}
