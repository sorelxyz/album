import Foundation
import RollCrypto

/// The steps of a recovery. Tests stop between any two of them.
enum RecoveryStep: String, CaseIterable, Sendable {
    // Load: nothing on this Mac has changed yet.
    case copied, cleared, listed, matched, merged, prepared
    // The library goes in. `replacing` is the last step before the one that counts, `replaced` the first after it.
    case keysStored, replacing, replaced, settingsSaved, finished
    // Fill in, for each photo.
    case downloaded, originalStored, checked
    /// The editing copy and the thumbnails are here, the original is not yet.
    case copyStored
    /// Next it is decided whether there is room for the original.
    case deciding
}

/// Facts about the library that are not in its catalog (`engine-state.json`): they belong to this Mac.
struct LibraryState: Codable, Sendable, Equatable {
    /// The library information that counts, as this Mac last saw it in a cloud.
    struct Active: Codable, Sendable, Equatable {
        var number: Int
        var suffix: String
        var macID: String
        var macName: String?
        /// The format that an app must know to change the library, when it is not the first one.
        var requiredFormat: Int?
        /// When that Mac took the library.
        var since: Date?
        /// This Mac gave its claim up for that Mac, which had saved a newer library.
        var hasNewerWork: Bool?
        /// The object name of that library's catalog copy, and the places that had it, in words. "Use this Mac again" takes no older one
        /// without a question. It stays when a third Mac takes the library.
        var newerCopy: String?
        var newerCopyPlaces: String?
        /// The Mac that made that copy, when `macName` is another one.
        var newerCopyMac: String?

        /// A newer version of Album used the library: this one can only show it.
        var needsNewerAlbum: Bool { (requiredFormat ?? 1) > LibraryInformation.currentFormat }
    }

    /// A place that a recovery did not hear: it can hold newer work of the Mac from before.
    struct Unheard: Codable, Sendable, Equatable {
        var place: String
        /// Set when the place answered later and has newer work: when it was saved, and by which Mac.
        var savedAt: Date?
        var macName: String?
    }

    var active: Active?
    var passphraseSetAt: Date?
    /// When the user typed a new passphrase that no recovery could use yet. It becomes `passphraseSetAt` when its copy was read back.
    var newPassphraseAt: Date?
    var paperKeyCheckedAt: Date?
    var lastTest: RecoveryTestResult?
    /// The public daily key that `lastTest` was made for.
    var lastTestRecipient: String?
    /// The keys and places of `lastTest` (`RecoveryTestAge.swift`).
    var lastTestSetup: TestedSetup?
    /// The latest date that this Mac had since `lastTest`: a clock that is set back makes no test young again.
    var latestDate: Date?
    /// Counts the times that a place was added, replaced or made new.
    var placeChanges: Int?
    /// When the clouds were last looked through for photos that this Mac does not know.
    var lastLook: Date?
    /// Photos that were only in one of the clouds at that time: another Mac could still be uploading them. The next look
    /// takes them as they are.
    var unfinishedAtLastLook: [String]?
    /// What the user should know after a recovery, until the next one.
    var message: String?
    var unheard: [Unheard]?
}

/// What a backup and a recovery need of the keys. It lives in memory only.
struct UnlockedKeys: Sendable {
    var daily: AgeIdentity
    var recoveryRecipient: String
    var kind: RecoveryKeyKind
    /// False for the keys that this Mac had already: nobody showed that a paper or a passphrase is right.
    var isTyped = true
    /// The passphrase copy of the daily key that the typed passphrase opened, as it is stored, with its number. Nil for the
    /// paper key. A copy that did not open here is only a name: nobody can say what is in it.
    var passphraseCopy: (number: Int, data: Data)?
    /// The object names of every passphrase copy of this daily key, with the places that have it.
    var passphraseCopies: [String: Set<String>] = [:]
    /// The copy of the daily key that the typed paper key opened, as it is stored.
    var paperCopy: Data?
    /// The backup has a file that says it is one.
    var hasPaperCopies = false
    /// The library information that counts, and whether some object did not pass the check.
    var information: LibraryInformation?
    var allInformation: [LibraryInformation] = []
    var problems: [String] = []
}

/// A library that `findLibrary` found, kept for `recoverLibrary`: in memory, for 30 minutes at most.
struct HeldLibrary: Sendable {
    static let lifetime: TimeInterval = 30 * 60

    var found: FoundLibrary
    var keys: UnlockedKeys
    var foundAt: Date
    /// The opened catalog copies, by copy id. They hold no keys.
    var files: [String: URL]
    var folder: URL
    /// Details files that were read already, by object name without its ending.
    var details: [String: DetailsFile]
    /// The newest copy of the catalog at that time, which is the suggested one.
    var newest: (name: String, turn: (number: Int, suffix: String)?)?
    /// What is wrong with the copies of the catalog, when a newer one than the suggested one can be lost.
    var damage: String?
    /// Places that did not list everything, and places whose folder is not there.
    var unanswered: [String] = []
    var withoutFolder: [String] = []
}
