import Foundation
import RollCore
import RollEngine

/// Texts and numbers of the backup screen. Pure, so the rules are in one place.
enum BackupTexts {
    enum Stage {
        case mac, copy1, copy2

        /// "This Mac", "Cloud copy 1", "Drive copy 2".
        func title(_ setup: SetupState?) -> String {
            guard let destinationID else { return "This Mac" }
            return (setup?.destinations ?? []).placeName(destinationID)
        }

        /// The fixed destination ids of the two backup places.
        var destinationID: String? {
            switch self {
            case .mac: nil
            case .copy1: "hot"
            case .copy2: "cold"
            }
        }
    }

    /// One place is saved: the backup runs, and nothing counts as safe. No error.
    static let onePlace = "One backup place"
    static let addSecondPlace = "Add a second one to clean cards."

    /// "Connect Photos": an external drive with files to copy is not connected.
    static func connect(_ drive: String) -> String { "Connect \(drive)" }

    /// True when the pause stops a stage. Copying to this Mac never waits for the network.
    static func pauses(_ reason: PauseReason?, _ stage: Stage) -> Bool {
        guard let reason, stage != .mac else { return false }
        switch reason {
        case .destinationError(let id, _), .placeNotConnected(let id, _): return id == stage.destinationID
        default: return true
        }
    }

    /// Only the helper keeps uploading after the app quits; the engine in the app stops with it.
    static func keepOpenLine(mode: EngineSelection.Mode, bringingBack: Bool = false) -> String {
        if bringingBack {
            return mode == .helper
                ? "You can close the window. Your photos keep coming back, also after a restart."
                : "Keep \(AppName.full) open until every photo is back. If you quit, it goes on the next time."
        }
        return mode == .helper
            ? "You can close the window. The backup goes on, also after a restart."
            : "Keep \(AppName.full) open until everything is backed up. If you quit, it goes on the next time."
    }

    /// When the albums, edits and people went to the backup: they go by themselves, and "Back up now" is next to it.
    static func libraryDataLine(_ date: Date?, now: Date = Date()) -> String {
        guard let date else { return "Your albums, edits and people are not in your backup yet." }
        return "Your albums, edits and people were backed up \(RecoveryTexts.moment(date, now: now))."
    }

    /// "Not set up" for a place whose destination is not saved in the engine.
    static let notSetUp = "Not set up"

    /// True when the stage's destination is saved in the engine. This Mac always is; a backup place is
    /// not while the setup state is unknown.
    static func isSaved(_ stage: Stage, setup: SetupState?) -> Bool {
        guard let id = stage.destinationID else { return true }
        return setup?.destinations.contains { $0.id == id } == true
    }

    /// "1.2 GB of 11.5 GB", "Done and checked", "Waiting" or "Not set up". The headline has the time and the pause.
    static func stageLine(_ progress: StageProgress, destinationSaved: Bool = true) -> String {
        guard destinationSaved else { return notSetUp }
        if progress.total > 0, progress.done >= progress.total { return "Done and checked" }
        guard progress.bytesTotal > 0 else { return "Waiting" }
        return "\(Formats.bytes(progress.bytesDone)) of \(Formats.bytes(progress.bytesTotal))"
    }

    /// "Connect Photos" or "Checking" for a drive whose files nobody looked at yet; nil for every other place.
    static func uncheckedLine(_ place: DestinationStatus?) -> String? {
        guard let place, place.isUnchecked else { return nil }
        return place.missingDrive.map(connect) ?? "Checking"
    }

    static func fraction(_ progress: StageProgress) -> Double {
        if progress.bytesTotal > 0 { return min(1, Double(progress.bytesDone) / Double(progress.bytesTotal)) }
        if progress.total > 0 { return min(1, Double(progress.done) / Double(progress.total)) }
        return 0
    }

    /// "Safe" only when the engine verified the file on this Mac and on every destination. The
    /// progress fractions never decide it: an upload can reach 100 % before it is verified.
    static func isSafe(_ file: FileBackupState) -> Bool {
        file.fullyBackedUp
    }

    /// The files that an upload error holds back, with the error.
    static func stuckFiles(_ files: [FileBackupState]) -> [FileBackupState] {
        files.filter { $0.note != nil && !isSafe($0) }
    }

    /// A place without work of its own right now: a backup place when the engine says that everything is in it, and this
    /// Mac when nothing is copied to it.
    static func isResting(_ stage: Stage, _ progress: StageProgress, health: Health?, copying: Bool) -> Bool {
        guard progress == .idle else { return false }
        return stage == .mac ? !copying && health != nil : health == .safe || health == .onePlace
    }

    static func restingLine(_ stage: Stage) -> String {
        stage == .mac ? "Nothing to copy" : "Done and checked"
    }

    /// The clean-card sheet opens only when the engine says every kept file is fully backed up and
    /// the card is still mounted.
    static func asksToClean(status: CardImportStatus?, cardMounted: Bool) -> Bool {
        cardMounted && status?.everyKeptFileIsSafe == true
    }

    /// A stage as done when the engine reports every kept file safe; else unchanged. A stage whose
    /// destination is not saved is never shown as done.
    static func settled(
        _ stage: StageProgress, status: CardImportStatus?, keptBytes: Int64, destinationSaved: Bool = true
    ) -> StageProgress {
        guard destinationSaved else { return .idle }
        guard let status, status.everyKeptFileIsSafe, !(stage.total > 0 && stage.done >= stage.total) else { return stage }
        let bytes = max(stage.bytesTotal, keptBytes)
        return StageProgress(done: status.kept, total: status.kept, bytesDone: bytes, bytesTotal: bytes, bytesPerSecond: 0)
    }

    /// Where a photo is, for VoiceOver.
    static func place(_ state: BackupPhoto.State) -> String {
        switch state {
        case .inBothClouds: "in both backups"
        case .inOneCloud: "in one backup"
        case .onlyOnThisMac: "only on this Mac"
        }
    }

    /// "3 files did not go through yet."
    static func stuckLine(_ count: Int) -> String {
        "\(Formats.count(count, "file")) did not go through yet."
    }

    /// "3 files are in Recently Deleted."
    static func deletedLine(_ count: Int) -> String {
        "\(Formats.count(count, "file")) \(count == 1 ? "is" : "are") in Recently Deleted."
    }

    /// "One backup place. Add a second one to clean cards." Nil with both, with none (that is a problem), and while nobody knows.
    static func onePlaceLine(_ setup: SetupState?) -> String? {
        SetupCheck.placesSaved(setup) == 1 ? "\(onePlace). \(addSecondPlace)" : nil
    }

    /// A warning for two places on one physical disk. The app refuses a new place like that.
    static func oneDiskLine(_ status: EngineStatus?) -> String? {
        status?.destinations.contains(where: \.sharesDisk) == true ? oneDisk : nil
    }

    static let oneDisk = "Both backups are on one disk. If it breaks, both copies are gone. Use another drive for one of them."

    /// A warning for a place on a disk that takes it along. The app refuses a new place like that too.
    static func riskyDiskLine(_ place: DestinationStatus) -> String? {
        let disk: String? = switch place.riskyDisk {
        case .library: "is on the disk with your library. If it breaks,"
        case .mac: "is on the disk of your Mac. If it breaks,"
        case .diskImage: "is in a disk image. If the disk that holds it breaks,"
        case nil: nil
        }
        return disk.map { "\(place.placeName) \($0) the backup breaks too. Use another disk for this copy." }
    }

    /// "12 files on LUMIX S5IIX are in both backups." The engine says how many pass its gate.
    static func cleanLine(_ status: CardImportStatus, cardName: String) -> String {
        let count = status.deletableNow + status.olderBackedUp
        return "\(Formats.count(count, "file")) on \(cardName) \(count == 1 ? "is" : "are") in both backups."
    }

    /// Every kept file is on this Mac and checked: the card can go.
    static func cardCanGo(_ status: CardImportStatus?) -> Bool {
        guard let status, status.kept > 0 else { return false }
        return status.localVerified >= status.kept
    }

    /// Every kept file is on this Mac and checked, but not every one is backed up yet.
    static func onMacOnly(status: CardImportStatus?) -> Bool {
        cardCanGo(status) && status?.everyKeptFileIsSafe == false
    }

    static let cardCanGoLine = "All files are on this Mac and checked. You can take the card out, but do not format it yet."

    /// The message at the end of the copy: "64 photos are in. You can take the card out.", or how many photos did not
    /// come in. Nil while files are still copied or checked, after a cancel, and for dropped files.
    static func cardNews(
        session: ImportSession, progress: ImportProgress?, status: CardImportStatus?
    ) -> String? {
        guard session.source == .card, !session.cleanOnly, session.cancelOutcome == nil,
              let progress, progress.cardID == session.cardID, progress.finished, !progress.cancelled
        else { return nil }
        switch progress.total - progress.copied {
        case ...0: break
        case 1: return "1 photo was not copied. It is still on the card."
        case let left: return "\(left.formatted()) photos were not copied. They are still on the card."
        }
        guard cardCanGo(status) else { return nil }
        let photos = session.keptCount == 1 ? "1 photo is in." : "\(session.keptCount.formatted()) photos are in."
        return photos + " You can take the card out."
    }
}
