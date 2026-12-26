import RollCore
import RollEngine
import SwiftUI

/// The numbers and sentences of the clean-card sheet. They come only from the engine's card
/// status (`CardImportStatus`) and its saved destinations. Pure, for tests.
enum CleanTexts {
    /// "Delete <n> files": what the engine would delete now, plus the older files when chosen.
    static func deleteCount(_ status: CardImportStatus, alsoOlder: Bool) -> Int {
        status.deletableNow + (alsoOlder ? status.olderBackedUp : 0)
    }

    /// The review offers "Clean card" when files on the card pass the engine's gate: kept ones of this
    /// session or older ones (for example after a restart).
    static func offersClean(_ status: CardImportStatus?) -> Bool {
        guard let status else { return false }
        return status.deletableNow + status.olderBackedUp > 0
    }

    /// The sheet of "Clean card": "12 files on the card are in both backups. …"
    static func cleanOnlyHeadline(_ status: CardImportStatus) -> String {
        let count = status.deletableNow + status.olderBackedUp
        let files = count == 1 ? "1 file on the card is" : "\(count.formatted()) files on the card are"
        return "\(files) in both backups. Each file was read back and its checksum compared."
    }

    /// The number of destinations: from the saved setup, else from the engine status.
    static func destinationCount(setup: SetupState?, status: EngineStatus?) -> Int {
        setup?.destinations.count ?? status?.destinations.count ?? 0
    }

    /// "both backups" for two destinations.
    static func copies(_ count: Int) -> String {
        switch count {
        case 0: "no backup"
        case 1: "the backup"
        case 2: "both backups"
        default: "all \(count) backups"
        }
    }

    /// "All 12 files are in both backups. …"
    static func headline(_ status: CardImportStatus, destinationCount: Int) -> String {
        let files = status.fullyBackedUp == 1 ? "The file is" : "All \(status.fullyBackedUp.formatted()) files are"
        return "\(files) in \(copies(destinationCount)). Each file was read back and its checksum compared."
    }

    /// "Also delete 6 older files that were backed up on 19 December".
    static func olderText(_ status: CardImportStatus, timeZone: TimeZone = .current) -> String {
        let one = status.olderBackedUp == 1
        let files = one ? "1 older file that was" : "\(status.olderBackedUp.formatted()) older files that were"
        guard let date = status.olderBackedUpSince else { return "Also delete \(files) backed up earlier" }
        let day = Formats.date(date, pattern: "d MMMM", offsetSeconds: timeZone.secondsFromGMT(for: date))
        return "Also delete \(files) backed up on \(day)"
    }

    /// "The card is clean" only when nothing is left on it: no refused, skipped or other file.
    static func cleanedTitle(_ result: CleanResult) -> String {
        result.cardIsEmpty ? "The card is clean" : "Some files stay on the card"
    }

    /// "Deleted 126 files from the card. 14 of them were not in Album.", then what stays on it and why.
    static func cleanedText(_ result: CleanResult) -> String {
        var parts = [
            result.deleted == 1 ? "Deleted 1 file from the card." : "Deleted \(result.deleted.formatted()) files from the card."
        ]
        switch result.deletedNotInAlbum {
        case 0: break
        case 1: parts.append((result.deleted == 1 ? "It was" : "1 of them was") + " not in \(AppName.full).")
        case let count: parts.append("\(count.formatted()) of them were not in \(AppName.full).")
        }
        if result.refused > 0 { parts.append(notCheckedLine(result.refused)) }
        if result.notDeleted > 0 {
            parts.append(
                result.notDeleted == 1
                    ? "1 file was not deleted and stays on the card."
                    : "\(result.notDeleted.formatted()) files were not deleted and stay on the card.")
        }
        if result.skippedNotKept > 0 {
            parts.append(
                result.skippedNotKept == 1
                    ? "1 skipped file stays on the card."
                    : "\(result.skippedNotKept.formatted()) skipped files stay on the card.")
        }
        if result.otherFiles > 0 {
            parts.append(
                result.otherFiles == 1
                    ? "1 other file on the card was not imported."
                    : "\(result.otherFiles.formatted()) other files on the card were not imported.")
        }
        return parts.joined(separator: " ")
    }

    /// One check line per place: "Cloud copy 1, checked", "Drive copy 2, checked". This Mac has a line only for the originals
    /// that are here: "9 of 12 on this Mac, checked".
    static func checkLines(_ destinations: [DestinationSettings], status: CardImportStatus, alsoOlder: Bool) -> [String] {
        var all = deleteCount(status, alsoOlder: alsoOlder)
        var here = all - status.deletableOnlyInBackup - (alsoOlder ? status.olderOnlyInBackup : 0)
        // No file is left on the card: the kept ones.
        if all == 0 { (all, here) = (status.kept, status.localVerified) }
        let mac = here >= all ? "On this Mac, checked"
            : here > 0 ? "\(here.formatted()) of \(all.formatted()) on this Mac, checked" : nil
        return [mac].compactMap(\.self) + destinations.map { "\($0.placeName), checked" }
    }
}

/// Asks to delete the backed-up files from the card once the engine reports every kept file as
/// verified on this Mac and on every destination. The engine checks each file again before it
/// deletes it (`cleanCard`); files that fail the check stay on the card.
///
/// "Delete all" (`emptyCard`) also deletes what is only on the card, after a second question.
struct CleanCardSheet: View {
    var environment: AppEnvironment
    var session: ImportSession

    @State private var alsoOlder = true
    @State private var ejectError: String?

    /// The engine's status; the "ask" step needs every kept file to be safe.
    private var status: CardImportStatus? { environment.importStatus }
    /// The saved destinations, else the ones in the engine status (before the setup state arrives).
    private var destinations: [DestinationSettings] {
        environment.setup?.destinations
            ?? environment.status?.destinations.map { DestinationSettings(id: $0.id, kind: $0.kind) } ?? []
    }

    var body: some View {
        switch session.clean {
        case .cleaned(let result):
            cleaned(result)
        case .failed(let message):
            BackupSheet(title: "The card was not cleaned") {
                SheetText(message)
            } buttons: {
                if session.isEmptying {
                    // To the first page, with the numbers of now.
                    Button("Back") {
                        ask(nil)
                        update(.asking)
                    }
                    .buttonStyle(.roll(.secondary, onPanel: true))
                    .help("Look at the card again")
                }
                Button("Close") { finish(.closed, openLibrary: false) }.buttonStyle(.roll(.primary))
            }
        default:
            switch page {
            case .question(let choice): askAgain(choice)
            case .delete(let status): askToDelete(status)
            case .left(let status, let isMounted): whatIsLeft(status, isMounted: isMounted)
            case .checking:
                BackupSheet(title: "Checking the backups") {
                    SheetText("\(AppName.full) asks again when every kept file is checked on this Mac and in every backup.")
                } buttons: {
                    keepOnCard
                }
            }
        }
    }

    private var page: CleanPage { session.page(status, isMounted: environment.sessionCardIsMounted) }

    // MARK: Ask

    private func whatIsLeft(_ status: CardImportStatus?, isMounted: Bool) -> some View {
        let left = CleanTexts.left(status, isMounted: isMounted)
        let choice = status.flatMap { CleanTexts.emptyChoice($0, deleteCount: 0) }
        return BackupSheet(title: left.title) {
            if let text = left.text { SheetText(text) }
            otherFiles
            if let choice { deleteAll(choice) } else if let line = EmptyCardChoice(status)?.staysLine { SheetText(line) }
        } buttons: {
            Button("Close") { finish(.closed, openLibrary: false) }
                .buttonStyle(.roll(.secondary, onPanel: true))
                .keyboardShortcut(.cancelAction)
                .disabled(session.clean == .cleaning)
        }
    }

    @ViewBuilder private var otherFiles: some View {
        if let others = CardTexts.otherFilesLine(environment.cards.first { $0.id == session.cardID }) {
            SheetText(others + ". They stay on the card. Copy them yourself before you format it.")
        }
    }

    /// The third choice. It deletes at once only when nothing of it is only on the card.
    private func deleteAll(_ choice: EmptyCardChoice) -> some View {
        let isBusy = session.clean == .cleaning
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Button(choice.title) {
                    if choice.notInAlbum > 0 { ask(choice) } else { empty(choice) }
                }
                .buttonStyle(.roll(.plain, onPanel: true))
                .padding(.leading, -11)
                .disabled(isBusy)
                .help(choice.help)
                if isBusy, session.isEmptying { ProgressView().controlSize(.small) }
            }
            if let line = choice.staysLine { SheetText(line) }
        }
    }

    private var keepOnCard: some View {
        Button("Keep on card") { finish(.closed, openLibrary: true) }
            .buttonStyle(.roll(.secondary, onPanel: true))
            .keyboardShortcut(.cancelAction)
            .disabled(session.clean == .cleaning)
    }

    private func askToDelete(_ status: CardImportStatus) -> some View {
        let deleteCount = CleanTexts.deleteCount(status, alsoOlder: alsoOlder || session.cleanOnly)
        let isBusy = session.clean == .cleaning
        return BackupSheet(title: "Delete the backed-up files from the card?") {
            SheetText(
                session.cleanOnly
                    ? CleanTexts.cleanOnlyHeadline(status)
                    : CleanTexts.headline(
                        status,
                        destinationCount: CleanTexts.destinationCount(setup: environment.setup, status: environment.status)))
            VStack(alignment: .leading, spacing: 8) {
                ForEach(CleanTexts.checkLines(destinations, status: status, alsoOlder: alsoOlder || session.cleanOnly), id: \.self) { line in
                    HStack(spacing: 8) {
                        GlyphIcon(.tick, size: 16)
                        Text(line)
                    }
                }
            }
            otherFiles
            if status.olderBackedUp > 0, !session.cleanOnly {
                Toggle(CleanTexts.olderText(status), isOn: $alsoOlder).toggleStyle(TickToggleStyle())
            }
            if let choice = CleanTexts.emptyChoice(status, deleteCount: deleteCount) { deleteAll(choice) }
        } buttons: {
            keepOnCard
            Button {
                clean()
            } label: {
                BusyLabel(title: "Delete \(Formats.count(deleteCount, "file"))", busy: isBusy && !session.isEmptying)
            }
            .buttonStyle(.roll(.primary))
            .disabled(isBusy || deleteCount == 0)
        }
    }

    /// The second question: photos that are only on this card go for ever. Return does not answer it.
    private func askAgain(_ choice: EmptyCardChoice) -> some View {
        let isBusy = session.clean == .cleaning
        return BackupSheet(title: choice.question) {
            SheetText(choice.warning)
            if let line = choice.staysLine { SheetText(line) }
        } buttons: {
            Button("Back") { ask(nil) }
                .buttonStyle(.roll(.secondary, onPanel: true))
                .keyboardShortcut(.cancelAction)
                .disabled(isBusy)
                .help("Delete nothing now")
            Button { empty(choice) } label: { BusyLabel(title: choice.confirm, busy: isBusy) }
                .buttonStyle(.roll(.primary))
                .disabled(isBusy)
                .help("This cannot be undone")
        }
    }

    private func clean() {
        let engine = environment.engine
        // "Clean card" from the review offers every file that passes the gate, older ones included.
        let includeOlder = session.cleanOnly || (alsoOlder && (status?.olderBackedUp ?? 0) > 0)
        let cardID = session.cardID
        start(isEmptying: false)
        Task {
            do {
                let result = try await engine.cleanCard(cardID: cardID, includeOlderBackedUp: includeOlder)
                update(.cleaned(result))
            } catch {
                update(.failed(error.localizedDescription + " No file was deleted that is not backed up."))
            }
        }
    }

    private func empty(_ choice: EmptyCardChoice) {
        let engine = environment.engine
        let cardID = session.cardID
        start(isEmptying: true)
        Task {
            do {
                update(.cleaned(
                    try await engine.emptyCard(cardID: cardID, notInAlbum: choice.notInAlbum, mark: choice.mark)))
            } catch {
                update(.failed(CleanTexts.emptyingFailed(error)))
            }
        }
    }

    // MARK: Done

    private func cleaned(_ result: CleanResult) -> some View {
        BackupSheet(title: CleanTexts.cleanedTitle(result)) {
            SheetText(CleanTexts.cleanedText(result))
            if let ejectError { SheetText(ejectError) }
        } buttons: {
            if environment.sessionCardIsMounted {
                // The card did not go: the sheet must not hold the user.
                if ejectError != nil {
                    Button("Close") { finish(nil, openLibrary: true) }
                        .buttonStyle(.roll(.secondary, onPanel: true))
                        .keyboardShortcut(.cancelAction)
                }
                Button("Eject card and open library", action: eject)
                    .buttonStyle(.roll(.primary))
                    .keyboardShortcut(.defaultAction)
            } else {
                Button("Open library") { finish(nil, openLibrary: true) }
                    .buttonStyle(.roll(.primary))
                    .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func eject() {
        let engine = environment.engine
        let cardID = session.cardID
        Task {
            do {
                try await engine.ejectCard(cardID: cardID)
                finish(nil, openLibrary: true)
            } catch {
                ejectError = "The card could not be ejected: \(error.localizedDescription)"
            }
        }
    }

    // MARK: Helpers

    private func update(_ clean: ImportSession.Clean) {
        guard var current = environment.importSession, current.cardID == session.cardID else { return }
        current.clean = clean
        environment.importSession = current
    }

    private func start(isEmptying: Bool) {
        guard environment.importSession?.cardID == session.cardID else { return }
        environment.startCleaning(isEmptying: isEmptying)
    }

    /// Opens the second question of "Delete all", or closes it.
    private func ask(_ question: EmptyCardChoice?) {
        guard environment.importSession?.cardID == session.cardID else { return }
        environment.importSession?.question = question
    }

    /// Ends the flow (`.closed` when `clean` is nil). The card tab then opens the review again.
    private func finish(_ clean: ImportSession.Clean?, openLibrary: Bool) {
        update(clean ?? .closed)
        if openLibrary { environment.route = .library(SearchQuery()) }
    }
}

/// A choice with a round tick: ink when it is on.
/// A round tick and its words.
struct TickToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                GlyphIcon(.tick, size: 11)
                    .foregroundStyle(configuration.isOn ? Color.rollOnInk : .clear)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(configuration.isOn ? Color.rollInk : .rollFill2))
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
                configuration.label.multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}
