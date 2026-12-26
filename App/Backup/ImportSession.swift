import Foundation
import RollEngine

/// The import that the backup screen follows, from "Import" (or a drop of files on the window) until the card is
/// cleaned or kept.
struct ImportSession: Equatable, Sendable {
    enum Clean: Equatable, Sendable {
        /// The backup is still running.
        case waiting
        /// Everything is verified: the clean-card sheet asks.
        case asking
        case cleaning
        case cleaned(CleanResult)
        /// The flow ended: "Keep on card", the card was ejected, or the user closed an error.
        case closed
        case failed(String)
    }

    var cardID: String
    /// "LUMIX S5IIX".
    var cardName: String
    /// The files kept in the review (until the engine's `importStatus` answers).
    var keptCount: Int
    var keptBytes: Int64
    var skippedCount: Int
    var clean = Clean.waiting
    /// Opened with "Clean card" from the card review (no import in this flow): the sheet offers every
    /// card file that passes the gate, older ones included.
    var cleanOnly = false
    /// The second question of "Delete all", with the numbers that the user reads. `AppEnvironment` closes it when they are not
    /// true any more, or the card is out.
    var question: EmptyCardChoice?
    /// The delete that runs or failed is "Delete all".
    var isEmptying = false
    /// The page on which the user said yes. It stays while the files go (`AppEnvironment.startCleaning`).
    var pageOfDelete: CleanPage?
    // MARK: - Import cancel and drag-in
    /// Where the files come from: a camera card, or files dropped on the window (then `cardID` is the import id
    /// that the engine returned, and there is no card to clean).
    var source = Source.card
    /// Set once the engine stopped an import that the user cancelled.
    var cancelOutcome: CancelOutcome?
    /// The user knows how the copy ended (`BackupTexts.cardNews`).
    var saidCardNews = false

    enum Source: Equatable, Sendable {
        case card, files
    }

    /// What a cancel left: files in Roll (they finish backing up) and files that were not imported.
    struct CancelOutcome: Equatable, Sendable {
        var inRoll: Int
        var notImported: Int
    }

    /// False once the flow is closed: the card tab opens the review again.
    var isActive: Bool {
        switch clean {
        case .closed: false
        default: true
        }
    }
}

extension ImportSession {
    /// The session for the kept files of a review. Older files and every safety count come from
    /// the engine (`AppEnvironment.importStatus`), not from the review.
    @MainActor
    static func make(selection: ImportSelection, cardID: String, card: CardSummary?) -> ImportSession {
        ImportSession(
            cardID: cardID, cardName: card.map(CardTexts.name) ?? "Card",
            keptCount: selection.keptCount, keptBytes: selection.keptBytes,
            skippedCount: selection.items.count - selection.keptCount)
    }

    /// The import of files dropped on the window. Its counts come from the engine's progress and status.
    static func files(importID: String) -> ImportSession {
        ImportSession(
            cardID: importID, cardName: "Dropped files", keptCount: 0, keptBytes: 0, skippedCount: 0, source: .files)
    }

    /// The flow of "Clean card" in the review: straight to the clean-card sheet.
    static func cleanOnly(cardID: String, card: CardSummary?) -> ImportSession {
        ImportSession(
            cardID: cardID, cardName: card.map(CardTexts.name) ?? "Card", keptCount: 0, keptBytes: 0, skippedCount: 0,
            clean: .asking, cleanOnly: true)
    }
}
