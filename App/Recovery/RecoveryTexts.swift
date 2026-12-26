import Foundation
import os
import RollEngine

/// The words of the pages that bring a library back. Pure, for tests.
///
/// The two keys are "passphrase" and "paper key" everywhere, and a sentence says only what was really checked.
enum RecoveryTexts {
    // MARK: What went wrong

    private static let log = Logger(subsystem: "app.roll.Roll", category: "recovery")

    /// The error of a search, a recovery or a test, for a user who typed `key`. An error that only a developer understands
    /// goes to the log, and the page says `otherwise`.
    static func problem(
        _ error: any Error, key: RecoveryKeyKind? = nil, otherwise: String = "Something in Album did not work. Try again in a moment."
    ) -> String {
        guard let error = error as? EngineError else {
            if error is NoSetupAnswer { return noAnswer }
            log.error("\(String(describing: error), privacy: .private)")
            return otherwise
        }
        switch error {
        case .passphraseDoesNotMatch:
            return key == .both
                ? "The passphrase does not open this backup. Check capital letters and spaces."
                : "This passphrase does not open this backup. Check capital letters and spaces, or use your paper key."
        case .recoveryKeyDoesNotMatch:
            return key == .both
                ? "The paper key does not open this backup. It can belong to another library. Look for another paper."
                : "This paper key does not open this backup. It can belong to another library. Try your passphrase, or another paper."
        case .bothKeysNeeded:
            return "This backup is from an older version of Album. It needs your passphrase and your paper key together."
        case .newerAlbumNeeded:
            return "Update Album first. A newer version made this backup."
        case .backupCheckFailed(let place):
            return "Album could not reach \(place). Check the connection, then try again."
        case .onlyColdArchive:
            return onlyColdArchive()
        case .nothingToRecover:
            return "This key is right, but this backup has no photos yet."
        case .recoveryInProgress:
            return "Album is bringing your library back now. Wait for that to finish."
        case .findAgain:
            return "Too much time went by. Type your key again, and Album looks for your library again."
        case .uploadsNotFinished:
            return uploadsNotFinished(nil)
        case .keysMissing:
            return "Album cannot read its key on this Mac. Unlock the keychain, then try again."
        case .keysAlreadySetUp:
            return "This Mac already has a library of its own, so nothing was changed."
        case .paperKeyNotChecked(let places):
            return "This paper key belongs to your library, but the check is not complete. \(places) Keep the paper, and check it again later."
        default:
            return error.localizedDescription
        }
    }

    static func onlyColdArchive(_ place: String = "This backup place") -> String {
        "\(place) is a cold archive: its files take hours to come back, so Album cannot start with it. Connect your other backup place."
    }

    /// The engine says that nothing runs any more, and that the library is not here.
    static func stopped(_ purpose: RecoveryFlow.Purpose) -> String {
        switch purpose {
        case .newMac: "Album stopped before your library was complete. Nothing on this Mac changed. Try again."
        case .copiedDisk: "Album stopped before you could use the library on this Mac. Try again."
        }
    }

    // MARK: Connect

    static func noLibrary(in places: [String]) -> String {
        "There is no Album library in \(list(places)). Check the folder or the bucket name."
    }

    /// Why nothing is known about these places, with what the user can do. Places without an answer share one sentence.
    static func unanswered(_ existing: ExistingKeys, places: [DestinationSettings]) -> String {
        var sentences: [String] = []
        var silent: [String] = []
        for id in existing.unreachable {
            let name = places.placeName(id)
            let isServer = places.first { $0.id == id }?.kind != .s3
            switch existing.reasons[id] ?? .noAnswer {
            case .noAnswer: silent.append(name)
            case .driveIsAway(let drive): sentences.append("Connect \(drive), then try again.")
            case .loginRefused:
                let what = isServer ? "the user name or the password" : "the access key or the secret key"
                sentences.append("\(name) refused \(what). Check both, then test the connection again.")
            case .serverNotTrusted:
                sentences.append("Album did not look in \(name) yet. Test its connection, and trust its server key first.")
            case .serverKeyChanged:
                sentences.append(
                    "\(name) shows another key than the one that you trusted. Ask who runs the server before you go on.")
            }
        }
        if !silent.isEmpty { sentences.append("Album could not reach \(list(silent)). Check the connection, then try again.") }
        return sentences.joined(separator: " ")
    }

    static let noAnswer = "Album got no answer from its helper on this Mac. Try again in a moment."

    static func coldArchive(_ place: String) -> String {
        "\(place) is a cold archive. A photo that is only there takes hours to come back."
    }

    // MARK: What was found

    /// "410 photos and videos, 3 albums, 13 edits, 5 people". Nothing is said about what a copy has none of.
    static func contents(_ copy: LibraryCopy) -> String {
        // Nobody knows yet which of them are videos.
        if copy.isDetailsOnly { return copy.addedLater == 1 ? "1 photo or video" : "\(copy.addedLater.formatted()) photos and videos" }
        var parts = [items(photos: copy.photos, videos: copy.videos)]
        if copy.collections > 0 { parts.append(Formats.count(copy.collections, "album")) }
        if copy.edits > 0 { parts.append(Formats.count(copy.edits, "edit")) }
        if copy.people > 0 { parts.append(copy.people == 1 ? "1 person" : "\(copy.people.formatted()) people") }
        return parts.joined(separator: ", ")
    }

    static func items(photos: Int, videos: Int) -> String {
        if videos == 0 { return Formats.count(photos, "photo") }
        if photos == 0 { return Formats.count(videos, "video") }
        return "\((photos + videos).formatted()) photos and videos"
    }

    /// "From today, 11:49, on “MacBook Pro”". Nil when the library comes from the details of its photos.
    static func origin(_ copy: LibraryCopy, now: Date = Date()) -> String? {
        copy.isDetailsOnly ? nil : "From \(moment(copy.date, now: now))" + (copy.macName.map { ", on “\($0)”" } ?? "")
    }

    static func addedLater(_ count: Int) -> String? {
        switch count {
        case 0: nil
        case 1: "1 more photo was added after this copy. It comes back too."
        default: "\(count.formatted()) more photos were added after this copy. They come back too."
        }
    }

    static func whatIsLost(_ copy: LibraryCopy) -> String {
        copy.isDetailsOnly
            ? "Photos that never reached your backup cannot come back."
            : "Two things cannot come back: changes that you made after this copy, and photos that never reached your backup."
    }
    static let oldMacFirst = "Does your old Mac still work? Open Album there first and choose Back up now."

    // MARK: Fill in

    /// "Bringing back 124 of 410".
    static func fillTitle(done: Int, total: Int) -> String { "Bringing back \(done.formatted()) of \(total.formatted())" }

    /// Where the file of a waiting photo is, in a word or two: on its grey tile.
    static func shortReason(_ reason: WaitingPhoto.Reason) -> String {
        switch reason {
        case .neverUploaded: "Never uploaded"
        case .missing: "Missing"
        case .otherCopy: "Other backup"
        case .archived: "Archive"
        }
    }

    /// The same in the list, with what the user can do.
    static func reason(_ reason: WaitingPhoto.Reason, places: Int) -> String {
        switch reason {
        case .neverUploaded: "Never uploaded. The file can still be on your old Mac or on the card."
        case .missing: "Missing in \(places == 2 ? "both backup places" : "your backup"). Import the file again if you have it."
        case .otherCopy: "It can be in the backup place that is not connected or did not answer."
        case .archived: "Only in a cold archive. It takes hours to come back."
        }
    }

    /// "3 photos wait for their file."
    static func waitingLine(_ count: Int) -> String {
        count == 1 ? "1 photo waits for its file." : "\(count.formatted()) photos wait for their files."
    }

    // MARK: The active Mac

    /// What the bar says on a Mac that only shows the library.
    static func inactiveBar(_ keys: KeysStatus, now: Date = Date()) -> String {
        if keys.movedFromAnotherMac {
            return "This library came from another Mac. This Mac shows it, but does not change it until you type one of your keys."
        }
        if keys.otherMacHasNewerWork == true, let why = onlyShows(keys) {
            return why + " “Use this Mac again” gets that work, and keeps a copy of this library in a file."
        }
        let since = keys.activeSince.map { ", since \(moment($0, now: now))" } ?? ""
        return "This library is now used on \(macName(keys.activeMac.name))\(since). This Mac shows it, but does not change it."
    }

    /// Why this Mac does not use the library that it brought back or took over. Nil on the active Mac, and for a copied disk: there
    /// nobody took anything over yet.
    static func onlyShows(_ keys: KeysStatus?) -> String? {
        guard let keys, !keys.activeMac.isThisMac, !keys.movedFromAnotherMac else { return nil }
        return Engine.lateClaimMessage(name: keys.activeMac.name, hasNewerWork: keys.otherMacHasNewerWork == true)
    }

    /// Right after "Use this Mac again".
    static func tookOver(_ keys: KeysStatus?) -> String { onlyShows(keys) ?? "You use the library on this Mac again" }

    // The last page of a recovery. It stays open while Album asks the backup places, and one of them can have newer work.

    static func doneHeading(_ purpose: RecoveryFlow.Purpose, keys: KeysStatus?) -> String {
        if onlyShows(keys) != nil { return "This Mac only shows the library" }
        return purpose == .newMac ? "Your library is back" : "You use the library on this Mac now"
    }

    static func doneNotes(_ status: RecoveryStatus, keys: KeysStatus?) -> [String] {
        let why = onlyShows(keys).flatMap { status.message?.contains($0) == true ? nil : $0 }
        return [why, status.message].compactMap(\.self)
    }

    static func photosComeBack(_ keys: KeysStatus?) -> String {
        "Your photos come back now, the newest first. \(onlyShows(keys) == nil ? "You can use Album now. " : "")A photo that you open comes first."
    }

    static func useAgain(_ keys: KeysStatus?) -> String? {
        onlyShows(keys) == nil ? nil : "To use the library here, choose “Use this Mac again” above your photos. Album then gets the newest "
            + "library from the backup, and keeps a copy of this one in a file."
    }

    static func macName(_ name: String?) -> String { name.map { "“\($0)”" } ?? "another Mac" }

    static func takeOverParagraphs(_ keys: KeysStatus) -> [String] {
        let name = keys.activeMac.name.map { "“\($0)”" }
        let what = keys.otherMacHasNewerWork == true
            ? "\(name ?? "Another Mac") saved newer work, and this Mac gets it from the backup."
            : "This Mac gets the library as it is in the backup."
        return ["\(what) \(name ?? "The other Mac") then only shows the library, as this Mac does now.", lossHere, lossThere]
    }

    static let missingWorkTitle = "Go on without this newer work?"

    /// The second question: the newer work is in a place that does not give it now.
    static func missingWork(_ work: RecoveryCenter.MissingWork) -> [String] {
        [
            problem(EngineError.newerWorkOutOfReach(mac: work.mac, places: work.places)),
            "If you go on, this Mac gets the newest library that Album can read. The newer work of "
                + "\(work.mac.map { "“\($0)”" } ?? "the other Mac") is not in it.",
        ]
    }

    /// The same question on a copied disk, under the copy that was found.
    static let copiedDiskParagraphs = [
        "This Mac gets the library as it is in this copy. The other Mac then only shows the library.", lossHere, lossThere,
    ]

    private static let lossHere = "Changes on this Mac that are not in the backup are replaced. Album keeps a copy of the old library "
        + "in a file. The photos on this Mac stay."
    private static let lossThere = "Changes on the other Mac that are not in the backup yet do not come over. To keep them, open Album "
        + "there first and choose Back up now."

    /// The engine lets no other Mac's library in while photos of this one are on their way. Says what they wait for.
    static func uploadsNotFinished(_ status: EngineStatus?) -> String {
        let end = "then wait until it is finished."
        let what = if status?.uploadsPaused == true {
            "You paused the backup. Press “Go on” on the Backup page, \(end)"
        } else if let drive = status?.destinations.compactMap(\.missingDrive).first {
            "Connect \(drive), \(end)"
        } else if let place = status?.destinations.first(where: { $0.reachable == false }) {
            "\(place.placeName) does not answer. Check the connection, \(end)"
        } else {
            "Wait until their backup is finished."
        }
        return "Some photos of this Mac are not in the backup yet. \(what)"
    }

    // MARK: Dates and names

    /// "today, 11:49", "yesterday, 18:20", "Tuesday 22 December, 18:20", "22 December 2025, 18:20".
    static func moment(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        "\(day(date, now: now, calendar: calendar)), \(Formats.date(date, pattern: "HH:mm", offsetSeconds: nil))"
    }

    static func day(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        if days == 0 { return "today" }
        if days == 1 { return "yesterday" }
        if (2...6).contains(days) { return Formats.date(date, pattern: "EEEE d MMMM", offsetSeconds: nil) }
        return Formats.date(date, pattern: "d MMMM yyyy", offsetSeconds: nil)
    }

    /// "Cloud copy 1 and Cloud copy 2".
    static func list(_ names: [String]) -> String {
        names.count > 1 ? names.dropLast().joined(separator: ", ") + " and " + (names.last ?? "") : names.first ?? "your backup"
    }
}
