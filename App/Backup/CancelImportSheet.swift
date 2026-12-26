import RollEngine
import SwiftUI

// MARK: - Import cancel and drag-in

/// Texts and rules of "Cancel import" and of imports of dropped files. Pure, for tests.
extension BackupTexts {
    /// True while files of the session's import are still being copied to this Mac: there is something to cancel.
    /// False before the engine's first progress, after its last one (`finished`), and in the clean-only flow.
    static func isCopying(_ progress: ImportProgress?, session: ImportSession?) -> Bool {
        guard let progress, let session, session.isActive, !session.cleanOnly, session.cancelOutcome == nil,
              progress.cardID == session.cardID
        else { return false }
        return !progress.finished
    }

    /// Files of the import that are in the library now: done, less the dropped files that were there already.
    static func filesInRoll(_ progress: ImportProgress) -> Int {
        max(0, progress.copied - progress.duplicates)
    }

    /// Files of the import that are not done yet; a cancel leaves them out.
    static func filesLeft(_ progress: ImportProgress) -> Int {
        max(0, progress.total - progress.copied)
    }

    static let cancelTitle = "Cancel import?"

    /// "12 files are in the library and finish backing up. 340 files stay on the card and are not imported."
    static func cancelBody(inRoll: Int, left: Int, source: ImportSession.Source) -> String {
        let first = switch inRoll {
        case 0: "No file is in the library yet."
        case 1: "1 file is in the library and finishes backing up."
        default: "\(inRoll.formatted()) files are in the library and finish backing up."
        }
        let second = switch (source, left) {
        case (.card, 1): "1 file stays on the card and is not imported."
        case (.card, _): "\(left.formatted()) files stay on the card and are not imported."
        case (.files, 1): "1 file is not imported."
        case (.files, _): "\(left.formatted()) files are not imported."
        }
        return first + " " + second
    }

    /// The line under the headline after a cancel: "Import cancelled. 12 files are in the library and finish
    /// backing up. 340 files stay on the card and are not imported."
    static func cancelledLine(_ outcome: ImportSession.CancelOutcome, source: ImportSession.Source) -> String {
        "Import cancelled. " + cancelBody(inRoll: outcome.inRoll, left: outcome.notImported, source: source)
    }

    /// "2 files were already in the library. 1 file is not a photo or video and was skipped.", then the unreadable items;
    /// nil when a drop skipped nothing.
    static func skippedLine(_ progress: ImportProgress) -> String? {
        var parts: [String] = []
        switch progress.duplicates - progress.inRecentlyDeleted - progress.deletedForGood {
        case ...0: break
        case 1: parts.append("1 file was already in the library.")
        case let count: parts.append("\(count.formatted()) files were already in the library.")
        }
        switch progress.inRecentlyDeleted {
        case 0: break
        case 1: parts.append("1 file is in Recently Deleted. Restore it there.")
        case let count: parts.append("\(count.formatted()) files are in Recently Deleted. Restore them there.")
        }
        switch progress.deletedForGood {
        case 0: break
        case 1: parts.append("You deleted 1 file before. It was not imported. Keep the file if you still want it.")
        case let count:
            parts.append("You deleted \(count.formatted()) files before. They were not imported. Keep the files if you still want them.")
        }
        switch progress.unsupported {
        case 0: break
        case 1: parts.append("1 file is not a photo or video and was skipped.")
        case let count: parts.append("\(count.formatted()) files are not photos or videos and were skipped.")
        }
        if progress.unreadable > 0 { parts.append(EngineError.unreadableDropMessage(progress.unreadable)) }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// True when the card tab of `cardID` shows the backup screen instead of the review: while the session's import
    /// of that card runs or waits for its clean-card step. After a cancel the review opens, so the files left on the
    /// card can be imported. It also opens when the copy ended (`copied`) and the card has more new files than the
    /// user skipped: a copy failed, or the card came back with new photos.
    static func cardTabShowsBackup(
        _ session: ImportSession?, cardID: String, card: CardSummary?, copied: Bool
    ) -> Bool {
        guard let session, session.cardID == cardID, session.isActive, session.cancelOutcome == nil else { return false }
        if session.cleanOnly || !copied { return true }
        return (card?.newCount ?? 0) <= session.skippedCount
    }

    /// A drop with more photos and videos than this asks first.
    static let largeDropThreshold = 1000

    /// "Import 4,210 files?"
    static func largeDropTitle(_ count: Int) -> String {
        "Import \(count.formatted()) files?"
    }

    static let largeDropMessage = "\(AppName.full) copies them to this Mac and backs them up."

    /// Why a drop is refused while a card import is active.
    static let cardImportActive = "Finish or cancel the card import first."

    /// The outcome of a cancel from the engine's last progress (`finished` and `cancelled`) and the progress before
    /// it (`total` there counted every file of the import).
    static func cancelOutcome(final: ImportProgress, before: ImportProgress?) -> ImportSession.CancelOutcome {
        let planned = before.map { max($0.total, final.total) } ?? final.total
        return ImportSession.CancelOutcome(
            inRoll: filesInRoll(final), notImported: max(0, planned - final.total))
    }
}

/// "Cancel import?": the counts of what stays and what is left out, then "Cancel import" or "Keep importing".
/// The counts follow the import while the sheet is open. The sheet closes by itself when the copy ends first.
struct CancelImportSheet: View {
    var environment: AppEnvironment
    var session: ImportSession
    var close: () -> Void

    @State private var cancelling = false
    @State private var failure: String?

    private var progress: ImportProgress? {
        environment.importProgress.flatMap { $0.cardID == session.cardID ? $0 : nil }
    }

    var body: some View {
        BackupSheet(title: BackupTexts.cancelTitle) {
            SheetText(message(progress))
            if let failure { SheetText(failure) }
        } buttons: {
            Button("Keep importing", action: close)
                .buttonStyle(.roll(.secondary, onPanel: true))
                .keyboardShortcut(.cancelAction)
                .disabled(cancelling)
            Button(action: cancel) { BusyLabel(title: "Cancel import", busy: cancelling) }
                .buttonStyle(.roll(.primary))
                .disabled(cancelling)
        }
        .onChange(of: BackupTexts.isCopying(environment.importProgress, session: environment.importSession)) { _, copying in
            // The copy ended on its own: nothing is left to cancel.
            if !copying, !cancelling { close() }
        }
    }

    private func message(_ progress: ImportProgress?) -> String {
        guard let progress else { return BackupTexts.cancelBody(inRoll: 0, left: session.keptCount, source: session.source) }
        return BackupTexts.cancelBody(
            inRoll: BackupTexts.filesInRoll(progress), left: BackupTexts.filesLeft(progress), source: session.source)
    }

    private func cancel() {
        cancelling = true
        failure = nil
        Task {
            do {
                try await environment.cancelImport()
                close()
            } catch {
                failure = "The import could not be cancelled: \(error.localizedDescription)"
            }
            cancelling = false
        }
    }
}
