import Foundation
import RollEngine

/// The words of "Keys" in the settings. Pure, for tests. An old test never looks like a new one: it has its date, what was
/// checked then, and why it says less now.
enum KeysTexts {
    /// "Each" is a promise about every backup place, so it needs an answer of the engine.
    static func intro(_ keys: KeysStatus?) -> String {
        let use = keys?.keysOpenEveryPlace == true
            ? "Each of these two keys opens your whole backup." : "You need one of these two keys to open your backup."
        return "Your files are encrypted before they leave this Mac. \(use) If you lose both, nobody can open it."
    }

    // MARK: Passphrase

    static let passphraseUse = "You type it to get your library on a new Mac. Album does not save it, so only you know it."

    static func passphraseSet(_ date: Date?, isInBackup: Bool?, now: Date = Date()) -> String {
        guard let date else { return "Album does not know when it was set" }
        return "Set \(on(date, now: now))" + (isInBackup == false ? ". Not in your backup yet." : "")
    }

    /// The line of the row. A new passphrase whose copy is still on its way opens nothing.
    static func passphrase(_ keys: KeysStatus, now: Date = Date()) -> String {
        keys.newPassphraseSince == nil
            ? passphraseSet(keys.passphraseSetAt, isInBackup: keys.passphraseInBackup, now: now) : notInBackupYet
    }

    private static let notInBackupYet = "The new one is not in your backup yet"

    /// What opens the backup while a new passphrase is on its way. "Your old one" would not say it: the user can have changed it twice
    /// before a copy arrived.
    private static func untilThen(_ keys: KeysStatus, now: Date) -> String {
        switch keys.oldPassphraseInBackup {
        case true?:
            guard let date = keys.passphraseSetAt else {
                return "Until it is there, the last passphrase that was in your backup opens it. Keep both."
            }
            let comma = isFromTheSameDay(date, keys) ? "," : ""
            return "Until it is there, \(passphrase(from: date, keys, now: now))\(comma) opens your backup. Keep both."
        case false?:
            return keys.paperKeyInBackup == true
                ? "Until it is there, no passphrase opens your backup. Your paper key does."
                : "Until it is there, none of your keys opens your backup."
        case nil: return "Until it is there, keep the passphrase from before and your paper key."
        }
    }

    /// "the passphrase from Tuesday 22 December". Two from the same day have the time too.
    private static func passphrase(from date: Date, _ keys: KeysStatus, now: Date) -> String {
        "the passphrase from " + (isFromTheSameDay(date, keys) ? RecoveryTexts.moment(date, now: now) : RecoveryTexts.day(date, now: now))
    }

    private static func isFromTheSameDay(_ date: Date, _ keys: KeysStatus) -> Bool {
        keys.newPassphraseSince.map { Calendar.current.isDate($0, inSameDayAs: date) } == true
    }

    /// Under the row. A passphrase that still counts is also said on a Mac that cannot change it.
    static func passphraseNotes(_ keys: KeysStatus?, isInactive: Bool = false, now: Date = Date()) -> [String] {
        let waits = keys.flatMap { $0.newPassphraseSince == nil ? nil : untilThen($0, now: now) }
        guard isInactive else { return [waits ?? passphraseUse] }
        return [waits, "Only the Mac that uses the library can change the passphrase."].compactMap(\.self)
    }

    /// A warning under the row: this Mac has no copy for a passphrase that it can send to these places.
    static func needsNewPassphrase(_ keys: KeysStatus?) -> String? {
        guard let places = keys?.placesWithoutPassphrase, !places.isEmpty else { return nil }
        return "Your passphrase does not open your backup in \(RecoveryTexts.list(places)). Choose “Change” and set a new one. "
            + "It goes to every backup place."
    }

    /// In the form of the test: the new passphrase would not open the backup now.
    static func whichPassphrase(_ keys: KeysStatus?, now: Date = Date()) -> String? {
        guard let keys, keys.newPassphraseSince != nil else { return nil }
        let start = "Your new passphrase is not in your backup yet"
        let orPaperKey = keys.paperKeyInBackup == false ? "." : ", or your paper key."
        switch keys.oldPassphraseInBackup {
        case true?:
            let old = keys.passphraseSetAt.map { passphrase(from: $0, keys, now: now) } ?? "the last one that was there"
            return "\(start). Type \(old)\(orPaperKey)"
        case false?:
            return keys.paperKeyInBackup == true
                ? "\(start), and no other passphrase opens it. Type your paper key."
                : "None of your keys opens your backup yet. Test when your new passphrase is there."
        case nil: return "\(start). Type the one from before\(orPaperKey)"
        }
    }

    static let newPassphrase =
        "Your photos are not encrypted again, and your paper key stays the same. You do not need the old passphrase."
    /// `keys` from after the change; nil when the engine did not answer since then.
    static func passphraseChanged(_ keys: KeysStatus?, now: Date = Date()) -> String {
        let start = "Your passphrase is changed."
        guard let keys else { return "\(start) Until the new one is in your backup, keep the one from before and your paper key." }
        return keys.passphraseInBackup == true
            ? "\(start) It is in your backup, and works on a new Mac now." : "\(start) \(notInBackupYet). \(untilThen(keys, now: now))"
    }

    /// A place with a delete lock keeps the copy for the old passphrase; the other one removes it by itself.
    static func oldPassphrase(_ places: [DestinationSettings]) -> String? {
        let locked = places.filter(\.needsDeleteKey).map(\.placeName)
        guard !locked.isEmpty else { return nil }
        return "The old passphrase still opens the copy in \(RecoveryTexts.list(locked)) until you remove it. "
            + "Recently deleted offers that when its lock ends."
    }

    // MARK: Paper key

    static let paperKeyUse =
        "The recovery key that you printed or wrote down. It opens your backup without the passphrase. Album has no copy, so it cannot show it again."
    static func paperKeyChecked(_ date: Date?, now: Date = Date()) -> String {
        date.map { "Last checked \(on($0, now: now))" } ?? "Last checked: never"
    }
    static let checkPaperKey = "Type the key from your paper. Album tries it in your backup places and forgets it."
    /// The engine says so only when the key opened a copy in every place that it asked: `places`. Nil: nobody knows which ones.
    static func paperKeyIsRight(_ places: [String]?) -> String {
        let opens = switch places {
        case nil: ""
        case []?: "This library has no backup place, so Album could not try it in a backup. "
        case let places?: "It opens your backup in \(RecoveryTexts.list(places)). "
        }
        return "This is the right paper key. \(opens)Put it back in its safe place."
    }
    static let wrongPaperKey = "This is a paper key, but not the one of this library. Look for another paper."
    static let notAPaperKey = "This is not a paper key. A paper key starts with \(KeyEntry.start)."

    // MARK: Test

    static let testUse = "Shows that your library can come back on a new Mac. It changes nothing."
    static let howTestWorks =
        "Album opens your backup with one of your keys, looks for every photo in it, and downloads a few to check them. This can take some minutes."
    static let testRuns = "Testing your backup. This can take some minutes. You can use Album meanwhile."

    enum TestState: Equatable {
        case never
        /// The last test found something wrong.
        case failed
        /// The library can come back, and something in the backup is not right.
        case problem
        /// It worked, and since then something changed or much time went by.
        case old(String)
        case worked

        /// The row has the warning sign.
        var warns: Bool { self != .worked }
    }

    static func state(_ keys: KeysStatus) -> TestState {
        guard let test = keys.lastTest else { return .never }
        guard test.ok else { return .failed }
        if let why = whyTestAgain(keys) { return .old(why) }
        return isClean(test) ? .worked : .problem
    }

    /// Why the last good test does not count any more. The page has no rule of its own: it is the engine's, the one that also
    /// lets originals leave this Mac, in the words of "Space on this Mac".
    private static func whyTestAgain(_ keys: KeysStatus) -> String? { keys.testReason?.message }

    /// Every photo is in every place that answered, and nothing else was found. The engine also says `ok` when one place has
    /// everything and the other one does not, and for an old passphrase.
    static func isClean(_ test: RecoveryTestResult) -> Bool {
        test.ok && test.usedOldPassphrase != true && test.problems.isEmpty && test.photosFound.values.allSatisfy { $0 >= test.photosInCatalog }
    }

    static func testLine(_ test: RecoveryTestResult?, now: Date = Date()) -> String {
        guard let test else { return "Last tested: never" }
        return "\(howItEnded(test)) \(on(test.date, now: now)), with your \(keyName(test))"
    }

    private static func howItEnded(_ test: RecoveryTestResult) -> String {
        if test.ending == .stopped { return "Stopped" }
        if test.isTooEarly { return "Not complete" }
        if test.hasOnlyGaps { return "Found a problem" }
        if !test.ok { return "Did not work" }
        return isClean(test) ? "Worked" : "Found a problem"
    }

    static let neverTested = "You have not tested yet that your library can come back."

    /// The result right after a test: "Recovery works. 410 of 410 photos found in both backup places. Tested with your paper key."
    static func result(_ test: RecoveryTestResult, places: [DestinationSettings], keys: KeysStatus? = nil) -> String {
        if test.ok, test.usedOldPassphrase == true { return keys?.newPassphraseSince == nil ? oldPassphraseWorked : onlyOldPassphraseWorks }
        if let ending = test.ending { return sentence(ending) }
        return "\(outcome(test, places: places)) Tested with your \(keyName(test))."
    }

    /// A test that looked at no photo says nothing about the library.
    private static func sentence(_ ending: RecoveryTestResult.Ending) -> String {
        switch ending {
        case .stopped: "The test stopped before it was complete."
        case .nothingToRecover: "This key is right, but your backup has no photos."
        case .newerAlbum: "A newer version of Album made this backup."
        case .diskFull: "This Mac has too little free space for the test."
        case .failed: "Album could not finish the test."
        }
    }

    private static let oldPassphraseWorked =
        "This is your old passphrase. It stops working when its copy is removed. Test again with the new one."

    private static let onlyOldPassphraseWorks =
        "This is your old passphrase. It opens your backup until the new one is there. Test again with the new one after that."

    /// The daily look of the engine compares names and sizes. It sends a lost file again when there is a file to send. It does not
    /// find a file with the right size and the wrong content, and it sends nothing while the backup is paused. It does not run on a
    /// Mac that only shows the library.
    private static func dailyLook(_ test: RecoveryTestResult, isPaused: Bool, isInactive: Bool) -> String {
        let gaps = test.gaps ?? []
        let isLost = test.photosFound.values.contains { $0 < test.photosInCatalog } || gaps.contains { $0.state == .lost }
        let isDamaged = test.hasDamagedFile || gaps.contains { $0.state == .stays && $0.parts.contains(.libraryInformation) }
        let keep = "Keep your photos on this Mac, and delete nothing in the backup."
        switch (isLost, isDamaged) {
        case (true, false) where isInactive:
            return "Only the Mac that uses the library sends lost files again. Keep your photos on this Mac, and test again tomorrow."
        case (true, true) where isInactive:
            return "Only the Mac that uses the library sends lost files again, and it does not find a damaged file. \(keep)"
        case (false, true) where isInactive: return keep
        case (true, _) where isPaused:
            return "Your backup is paused, so Album does not send a lost file again. Choose “Go on” on the Backup page, and test again tomorrow."
        case (true, false): return "\(sendsLostFiles) Keep your photos on this Mac, and test again tomorrow."
        case (true, true): return "\(sendsLostFiles) This look does not find a damaged file. \(keep)"
        case (false, true): return "Album looks at your backup each day, but this look does not find a damaged file. \(keep)"
        case (false, false): return "Keep your photos on this Mac, delete nothing in the backup, and test again tomorrow."
        }
    }

    private static let sendsLostFiles =
        "Album looks at your backup each day. It sends a lost file again if this Mac or another backup place has it."

    /// What to do after a test that found something. The engine finishes the uploads that are open, unless the user paused them.
    static func nextStep(
        _ test: RecoveryTestResult, places: [DestinationSettings], status: EngineStatus?, keys: KeysStatus? = nil, isInactive: Bool = false
    ) -> String? {
        guard !isClean(test), !(test.ok && test.usedOldPassphrase == true) else { return nil }
        switch test.ending {
        case .stopped: return "Check your backup places, then test again."
        case .newerAlbum: return "Update Album, then test again."
        case .diskFull: return "Free some space, then test again."
        case .failed: return "Check your backup places and restart Album, then test again."
        case .nothingToRecover, nil: break
        }
        if test.ending == nil, let place = places.first(where: { test.photosFound[$0.id] == nil }) {
            return "Check the connection of \(place.placeName), then test again."
        }
        let isPaused = status?.uploadsPaused == true
        if let step = repair(test, places: places, keys: keys, isPaused: isPaused, isInactive: isInactive) { return step }
        guard let status, status.pendingUploads > 0 || test.isTooEarly && isPaused else {
            if test.isTooEarly { return "Choose “Back up now” on the Backup page. Test again when everything is backed up." }
            return test.ending == .nothingToRecover
                ? "Test again when your photos are backed up. If they were there before, check the folder or the bucket of your backup places."
                : dailyLook(test, isPaused: isPaused, isInactive: isInactive)
        }
        return status.uploadsPaused
            ? "Your backup is paused. Choose “Go on” on the Backup page, and test again when everything is backed up."
            : "Album is still backing up. Test again when the Backup page says that everything is backed up."
    }

    /// What the user can do for a place that a key does not open and that Album does not repair by itself. A new passphrase goes to every
    /// place, and "Check paper key" puts a new copy where the old one does not open.
    private static func repair(
        _ test: RecoveryTestResult, places: [DestinationSettings], keys: KeysStatus?, isPaused: Bool, isInactive: Bool
    ) -> String? {
        guard let gaps = test.gaps, !gaps.isEmpty else { return nil }
        if isInactive { return "Only the Mac that uses the library can repair this. Keep your photos on this Mac." }
        func stays(_ part: PlaceGap.Part) -> [String] { gaps.filter { $0.state == .stays && $0.parts.contains(part) }.map(\.place) }
        let goOn = isPaused ? "Your backup is paused. Choose “Go on” on the Backup page first. " : ""
        if !stays(.passphraseCopy).isEmpty {
            // The result stays on the page until the next test.
            if keys?.newPassphraseSince != nil { return "Your new passphrase is not in your backup yet. Test again when it is there." }
            if let date = keys?.passphraseSetAt, date > test.date { return "Test again with your new passphrase." }
            return goOn + "Choose “Change” next to your passphrase and set a new one. It goes to every backup place. Then test again with "
                + "the new one."
        }
        let paperKey = stays(.paperKeyCopy)
        guard !paperKey.isEmpty else { return nil }
        // "Check paper key" has a date only when the key opens every place.
        if let date = keys?.paperKeyCheckedAt, date > test.date { return "Test again with your paper key." }
        return goOn + "Choose “Check” next to your paper key. Album then sends a new key file to "
            + "\(RecoveryTexts.list(paperKey.map(places.placeName))). Test again after that."
    }

    /// The numbers, or in words that something is wrong: then each problem has its own line, with its numbers.
    static func outcome(_ test: RecoveryTestResult, places: [DestinationSettings]) -> String {
        test.problems.isEmpty && test.ending == nil ? "\(verdict(test)) \(found(test, places: places))" : verdict(test)
    }

    /// What is wrong, a line each. An empty backup, a newer Album and a full disk have their own sentence.
    static func problems(_ test: RecoveryTestResult) -> [String] {
        [nil, .stopped, .failed].contains(test.ending) ? test.problems : []
    }

    private static func verdict(_ test: RecoveryTestResult) -> String {
        if let ending = test.ending { return sentence(ending) }
        if test.isTooEarly { return "Your backup is not complete yet." }
        if test.hasOnlyGaps { return "Your library can come back, but not from each backup place alone." }
        if !test.ok { return "Your library cannot come back completely yet." }
        return isClean(test) ? "Recovery works." : "Your library can come back, but the backup has a problem."
    }

    /// "410 of 410 photos found in both backup places." Two places with other numbers are named.
    static func found(_ test: RecoveryTestResult, places: [DestinationSettings]) -> String {
        let all = test.photosInCatalog.formatted()
        let counts = test.photosFound.sorted { $0.key > $1.key }
        guard let first = counts.first else { return "No backup place answered." }
        if counts.allSatisfy({ $0.value == first.value }) {
            let place = counts.count == 2 ? "both backup places" : places.placeName(first.key)
            return "\(first.value.formatted()) of \(all) photos found in \(place)."
        }
        return counts.map { "\($0.value.formatted()) of \(all) photos found in \(places.placeName($0.key))." }.joined(separator: " ")
    }

    static func filesChecked(_ count: Int) -> String? {
        switch count {
        case 0: nil
        case 1: "Album downloaded 1 photo and checked it."
        default: "Album downloaded \(count.formatted()) photos and checked them."
        }
    }

    private static func keyName(_ test: RecoveryTestResult) -> String {
        let passphrase = test.usedOldPassphrase == true ? "old passphrase" : "passphrase"
        return switch test.keyKind {
        case .passphrase: passphrase
        case .paperKey: "paper key"
        case .both: "\(passphrase) and your paper key"
        }
    }

    /// "today", "yesterday", "on Tuesday 22 December", "on 3 March 2026".
    static func on(_ date: Date, now: Date) -> String {
        let day = RecoveryTexts.day(date, now: now)
        return ["today", "yesterday"].contains(day) ? day : "on \(day)"
    }
}
