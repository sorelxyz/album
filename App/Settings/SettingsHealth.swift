import Foundation
import RollEngine

/// The parts of the settings: each is a row, and a page of its own. The raw value is its name in `ROLL_DEV_ROUTE=settings:<part>`.
enum SettingsPart: String, CaseIterable {
    case places, keys, sharing, space, ai, finder, mac

    var title: String {
        switch self {
        case .places: "Backup places"
        case .keys: "Keys"
        case .sharing: "Sharing"
        case .space: "Space on this Mac"
        case .ai: "AI edits"
        case .finder: "Finder"
        case .mac: "On this Mac"
        }
    }

    var glyph: Glyph {
        switch self {
        case .places: .cloud
        case .keys: .key
        case .sharing: .link
        case .space: .drive
        case .ai: .effects
        case .finder: .file
        case .mac: .mac
        }
    }
}

/// What the page "Settings" says: one sentence about the backup, with a button when it needs the person, and the state of
/// each row. Pure, for tests.
///
/// The most serious thing is said first, and only that one. "Everything is backed up" needs the word of the engine, two saved
/// places, and nothing that waits: whatever the app does not know is never said as a good thing.
struct SettingsHealth: Equatable {
    enum Action: Equatable {
        case open(SettingsPart)
        case checkPaperKey, testRecovery
        /// The library came with a copied disk: one of its keys opens it.
        case typeKey
        case tryAgain, goOn
        /// The photos that wait for their files are a list there.
        case openBackup

        /// For the tooltip.
        var help: String {
            switch self {
            case .open(let part): "Open \(part.title)"
            case .checkPaperKey: "Open Keys and type the key from your paper"
            case .testRecovery: "Open Keys and see that your library can come back"
            case .typeKey: "Type one of the keys of this library"
            case .tryAgain: "Ask the backup places again"
            case .goOn: "Let the backup go on"
            case .openBackup: "Open Backup"
            }
        }
    }

    struct Button: Equatable {
        var title: String
        var action: Action
    }

    struct State: Equatable {
        var text: String
        /// It needs the person: ink, with the warning sign.
        var warns = false
    }

    enum Trouble {
        /// The engine did not start.
        case notRunning
        /// The helper gives no answer, so it can be at work.
        case noAnswer
    }

    /// What the app knows. Nil is "not known yet".
    struct Facts {
        /// The bar at the bottom of the window has the reason.
        var trouble: Trouble?
        /// macOS waits for a yes in Login Items. The bar at the bottom of the window has the button.
        var needsApproval = false
        var setup: SetupState?
        var status: EngineStatus?
        var progress = BackupProgress.idle
        var recovery = RecoveryStatus.idle
        var keys: KeysStatus?
        var keysState = SetupCheck.KeysState.confirmed
        var libraryCount = 0

        var space: SpaceStatus?
        var sharing = Sharing()
        /// Nil until the keychain answered.
        var hasAIKey: Bool?
        var hasFinderFolder = true
        var finderProblem: String?
        var cacheSize: Int64?

        struct Sharing: Equatable {
            var isLoaded = false
            var hasProblem = false
            var hasStorage = false
            var canShare = false
            /// The links are there, and the storage that they are in is not set up on this Mac.
            var lostStorage = false
            var links = 0
        }

        /// "Cloud copy 1" is what every text calls the place with this id.
        func name(_ place: DestinationStatus) -> String { (setup?.destinations ?? []).placeName(place.id) }
    }

    var sentence: String
    var button: Button?

    init(_ sentence: String, _ title: String? = nil, _ action: Action = .tryAgain) {
        self.sentence = sentence
        button = title.map { Button(title: $0, action: action) }
    }

    static let allWell = "Everything is backed up in two places."
    static let needsApproval = "The backup has not started. Allow Album in Login Items first."
    /// The engine did not say yet what is set up.
    static let gettingReady = "Album is getting ready."

    // MARK: The sentence

    static func make(_ facts: Facts) -> SettingsHealth {
        switch facts.trouble {
        case .notRunning: return SettingsHealth("The backup is not running, so nothing new is backed up now.")
        case .noAnswer: return SettingsHealth("The backup does not answer, so Album cannot say how it is.")
        case nil: break
        }
        if facts.needsApproval { return SettingsHealth(needsApproval) }
        guard let setup = facts.setup else { return SettingsHealth(gettingReady) }
        if SetupCheck.destinationsMissing(setup) {
            return SettingsHealth("Nothing is backed up yet. Choose where your copies go.", "Add a backup place", .open(.places))
        }
        if !setup.hasKeys {
            return SettingsHealth("Your backup has no keys yet, so nothing is backed up.", "Set up keys", .open(.keys))
        }
        guard let status = facts.status else { return unknown }
        return stopped(facts, setup, status) ?? endangered(facts, status) ?? waits(facts, setup, status) ?? well(facts, setup, status)
    }

    private static let unknown = SettingsHealth("Looking at your backup…")

    /// The backup does not go on.
    private static func stopped(_ facts: Facts, _ setup: SetupState, _ status: EngineStatus) -> SettingsHealth? {
        let words = words(facts, status)
        // Before the question of the engine: a Mac that only shows the library has nothing to repair.
        if let why = RecoveryTexts.onlyShows(facts.keys) { return SettingsHealth(why) }
        if let problem = BackupProblem.make(
            words: words, pause: facts.progress.pause, setup: setup, recovery: facts.recovery, keys: facts.keys) {
            switch problem.action {
            case .setUpKeys: return SettingsHealth(problem.text, "Set up keys", .open(.keys))
            case .openSettings: return SettingsHealth(problem.text, "Add a backup place", .open(.places))
            case .tryAgain: return SettingsHealth(problem.text, "Try again", .tryAgain)
            case .showWaiting: return SettingsHealth(problem.text, "Open the Backup page", .openBackup)
            case .typeKey: return SettingsHealth(problem.text, "Type your key", .typeKey)
            case nil: return SettingsHealth(problem.text)
            }
        }
        if let place = silent(status) { return SettingsHealth("\(facts.name(place)) does not answer.", "Try again", .tryAgain) }
        return nil
    }

    /// The backup goes on, and could be of no use on the day that it is needed.
    private static func endangered(_ facts: Facts, _ status: EngineStatus) -> SettingsHealth? {
        if let keys = facts.keys, foundProblem(keys) {
            return SettingsHealth("Your last recovery test found a problem.", "See what it found", .open(.keys))
        }
        if SetupCheck.recoveryUnconfirmed(setup: facts.setup, keysState: facts.keysState) {
            return SettingsHealth(
                "Your paper key is not confirmed. Without it, a forgotten passphrase closes your backup for good.",
                "Check paper key", .checkPaperKey)
        }
        if let places = facts.keys?.placesWithoutPassphrase, !places.isEmpty {
            return SettingsHealth(
                "Your passphrase does not open your backup in \(RecoveryTexts.list(places)).", "Set a new one", .open(.keys))
        }
        if let line = BackupTexts.oneDiskLine(status) ?? status.destinations.lazy.compactMap(BackupTexts.riskyDiskLine).first {
            return SettingsHealth(line, "See backup places", .open(.places))
        }
        return nil
    }

    /// Something waits for the person, or only for time.
    private static func waits(_ facts: Facts, _ setup: SetupState, _ status: EngineStatus) -> SettingsHealth? {
        if status.uploadsPaused {
            return SettingsHealth("The backup is paused, so new photos are only on this Mac.", "Go on", .goOn)
        }
        let isDone = status.health == .safe || status.health == .onePlace
        if let place = status.destinations.first(where: { $0.missingDrive != nil }), let drive = place.missingDrive {
            if place.isUnchecked { return SettingsHealth("Connect \(drive), so that Album can look at the files on it.") }
            if !isDone { return SettingsHealth("Connect \(drive). New photos wait for it.") }
        }
        if words(facts, status).state == .bringingBack { return SettingsHealth(words(facts, status).sentence) }
        if SetupCheck.placesSaved(setup) == 1 {
            return SettingsHealth(
                "You have one backup place. With a second one, your photos are safe when the first one breaks.",
                "Add a second place", .open(.places))
        }
        if !isDone { return SettingsHealth(words(facts, status).sentence) }
        if !facts.recovery.waiting.isEmpty {
            return SettingsHealth(RecoveryTexts.waitingLine(facts.recovery.waiting.count), "Open the Backup page", .openBackup)
        }
        return nil
    }

    /// Everything is where it belongs, as far as anybody can know without a test.
    private static func well(_ facts: Facts, _ setup: SetupState, _ status: EngineStatus) -> SettingsHealth {
        guard status.health == .safe, SetupCheck.placesSaved(setup) == 2, !status.destinations.contains(where: \.isUnchecked) else {
            return unknown
        }
        guard facts.libraryCount > 0 else { return SettingsHealth("Your backup is ready. New photos go to both places.") }
        let test: String
        switch facts.keys.map({ KeysTexts.state($0) }) {
        case .worked?, nil: return SettingsHealth(allWell)
        case .never?: test = "Test once that it can come back."
        case .old(let why)?: test = why
        // What a test found is said before.
        case .failed?, .problem?: test = "The last recovery test was not complete."
        }
        return SettingsHealth("\(allWell) \(test)", "Test recovery", .testRecovery)
    }

    /// Without the copy from a card: the photos that it brings are no problem of the backup.
    private static func words(_ facts: Facts, _ status: EngineStatus) -> BackupWords {
        BackupWords.make(
            status: status, progress: facts.progress, importProgress: nil, libraryCount: facts.libraryCount, recovery: facts.recovery)
    }

    private static func silent(_ status: EngineStatus) -> DestinationStatus? {
        status.destinations.first { $0.reachable == false && $0.missingDrive == nil }
    }

    /// Not a test that ended before it could find anything, and not a good one that is old.
    private static func foundProblem(_ keys: KeysStatus) -> Bool {
        guard let test = keys.lastTest, test.ending != .stopped, !test.isTooEarly else { return false }
        return [.failed, .problem].contains(KeysTexts.state(keys))
    }

    // MARK: The rows

    /// Nil: not known yet.
    static func state(of part: SettingsPart, _ facts: Facts) -> State? {
        switch part {
        case .places: facts.trouble != nil ? notNow : facts.setup.map { places(facts, $0) }
        case .keys: facts.trouble != nil ? notNow : facts.setup.flatMap { keys(facts, $0) }
        case .sharing: facts.trouble != nil ? notNow : sharing(facts.sharing)
        case .space: facts.trouble != nil ? notNow : facts.space.map(space)
        case .ai: facts.hasAIKey.map { State(text: $0 ? "On" : "Not set up") }
        case .finder: finder(facts)
        case .mac: facts.cacheSize.map { State(text: "Cache: \(Formats.bytes($0))") }
        }
    }

    private static let notNow = State(text: "Not available now", warns: true)

    private static func places(_ facts: Facts, _ setup: SetupState) -> State {
        let count = SetupCheck.placesSaved(setup) ?? 0
        guard count > 0 else { return State(text: BackupTexts.notSetUp, warns: true) }
        if let status = facts.status {
            if let place = silent(status) { return State(text: "\(facts.name(place)) does not answer", warns: true) }
            if status.health != .safe, case .destinationError(let id, _)? = facts.progress.pause {
                return State(text: "\(setup.destinations.placeName(id)) has a problem", warns: true)
            }
            if BackupTexts.oneDiskLine(status) != nil { return State(text: "Both on one disk", warns: true) }
            if status.destinations.contains(where: { $0.riskyDisk != nil }) { return State(text: "Not on a disk of its own", warns: true) }
            if let drive = status.destinations.lazy.compactMap(\.missingDrive).first { return State(text: BackupTexts.connect(drive)) }
        }
        return count == 1 ? State(text: "One of two", warns: true) : State(text: "Two places")
    }

    private static func keys(_ facts: Facts, _ setup: SetupState) -> State? {
        guard setup.hasKeys else { return State(text: BackupTexts.notSetUp, warns: true) }
        if SetupCheck.recoveryUnconfirmed(setup: setup, keysState: facts.keysState) {
            return State(text: "Paper key not confirmed", warns: true)
        }
        guard let keys = facts.keys else { return nil }
        if keys.placesWithoutPassphrase?.isEmpty == false { return State(text: "Needs a new passphrase", warns: true) }
        switch KeysTexts.state(keys) {
        case .worked: return keys.lastTest.map { State(text: "Tested \(KeysTexts.on($0.date, now: Date()))") }
        // Without a place there is nothing to test yet.
        case .never: return State(text: "Never tested", warns: SetupCheck.placesSaved(setup) != 0)
        case .failed, .problem, .old: return State(text: foundProblem(keys) ? "The last test found a problem" : "Test it again", warns: true)
        }
    }

    private static func sharing(_ sharing: Facts.Sharing) -> State? {
        if sharing.hasProblem { return State(text: "No answer", warns: true) }
        guard sharing.isLoaded else { return nil }
        if sharing.lostStorage { return State(text: "Set up the storage again", warns: true) }
        guard sharing.hasStorage else { return State(text: BackupTexts.notSetUp) }
        guard sharing.canShare else { return State(text: "Not tested", warns: true) }
        return State(text: sharing.links == 0 ? "Ready" : Formats.count(sharing.links, "link"))
    }

    private static func space(_ space: SpaceStatus) -> State {
        if space.limitBytes != nil, space.blockedReason != nil { return State(text: "Nothing leaves yet", warns: true) }
        return State(text: space.limitBytes == nil && space.originalsOnlyInBackup == 0 ? "All originals are here" : SpaceTexts.used(space))
    }

    private static func finder(_ facts: Facts) -> State {
        guard facts.hasFinderFolder else { return State(text: "Not available") }
        guard let problem = facts.finderProblem else { return State(text: "On") }
        return State(text: problem == FinderDomain.disabledMessage ? "Turned off" : "Does not work", warns: true)
    }
}

extension BackupWords {
    /// "98 of 312 backed up. Done by 9:20 PM."
    var sentence: String {
        [title, detail].compactMap(\.self).map { $0.last.map { ".!?…".contains($0) } == true ? $0 : $0 + "." }.joined(separator: " ")
    }
}
