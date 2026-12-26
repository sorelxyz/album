import RollEngine

/// "Delete all 126 from the card" in the clean-card sheet: its numbers and its words. Pure, for tests.
struct EmptyCardChoice: Equatable, Sendable {
    /// The photos and videos that go: all on the card, without `stays`.
    var deletes: Int
    /// Of `deletes`: those that are not in Album. The engine gets the number that the user saw.
    var notInAlbum: Int
    /// In Album, but without a checked backup: they stay on the card.
    var stays: Int
    /// Says which files `notInAlbum` counts (`CardImportStatus.notInAlbumMark`). It goes back to the engine with the yes.
    var mark: Int

    private var amount: String {
        if stays > 0 { return "\(deletes.formatted()) of \((deletes + stays).formatted())" }
        return deletes == 1 ? "1 file" : "all \(deletes.formatted())"
    }

    var title: String { "Delete \(amount) from the card" }
    var confirm: String { "Delete \(amount)" }

    var help: String {
        switch notInAlbum {
        case 0: "Also deletes the backed-up files that the other button leaves"
        case 1: "Also deletes 1 photo that is not in \(AppName.full), after one more question"
        default: "Also deletes \(notInAlbum.formatted()) photos that are not in \(AppName.full), after one more question"
        }
    }

    var question: String {
        notInAlbum == 1 ? "1 photo is only on this card" : "\(notInAlbum.formatted()) photos are only on this card"
    }

    var warning: String {
        notInAlbum == 1
            ? "It is not in \(AppName.full). After this, nobody can bring it back."
            : "They are not in \(AppName.full). After this, nobody can bring them back."
    }

    var staysLine: String? { stays > 0 ? CleanTexts.notCheckedLine(stays) : nil }
}

extension EmptyCardChoice {
    /// Nil when the engine does not know the numbers.
    init?(_ status: CardImportStatus?) {
        guard let status, let onCard = status.onCard, let notInAlbum = status.notInAlbum, let stays = status.inAlbumNotSafe,
              let mark = status.notInAlbumMark
        else { return nil }
        self.init(deletes: onCard - stays, notInAlbum: notInAlbum, stays: stays, mark: mark)
    }
}

/// What the clean-card sheet shows until a delete has ended.
enum CleanPage: Equatable, Sendable {
    /// The second question of "Delete all".
    case question(EmptyCardChoice)
    /// The backed-up files can go.
    case delete(CardImportStatus)
    /// No backup is waited for: "Clean card" found nothing to delete, or "Delete all" broke off. Nil while nobody knows what is
    /// on the card.
    case left(CardImportStatus?, isMounted: Bool)
    /// After an import: the sheet asks again when the backups are checked.
    case checking
}

extension ImportSession {
    func page(_ status: CardImportStatus?, isMounted: Bool) -> CleanPage {
        // The numbers change with each file that goes, and with each backup that ends.
        if clean == .cleaning, let pageOfDelete { return pageOfDelete }
        if let question { return .question(question) }
        // After "Delete all" the imported files can be gone already: then there is nothing for the main button.
        if let status {
            let hasFiles = CleanTexts.offersClean(status)
            if cleanOnly ? hasFiles : status.everyKeptFileIsSafe && (hasFiles || !isEmptying) { return .delete(status) }
        }
        // While the card is out, the app keeps the last answer of the engine.
        return cleanOnly || isEmptying ? .left(isMounted ? status : nil, isMounted: isMounted) : .checking
    }
}

extension AppEnvironment {
    var cleanPage: CleanPage? { importSession?.page(importStatus, isMounted: sessionCardIsMounted) }

    /// The user said yes to a delete on the page that shows now.
    func startCleaning(isEmptying: Bool) {
        guard var session = importSession else { return }
        session.pageOfDelete = cleanPage
        session.clean = .cleaning
        session.isEmptying = isEmptying
        importSession = session
    }
}

extension CleanTexts {
    /// The choice, or nil when it deletes no more than the main button (`deleteCount`) or the engine does not know the numbers.
    static func emptyChoice(_ status: CardImportStatus, deleteCount: Int) -> EmptyCardChoice? {
        EmptyCardChoice(status).flatMap { $0.deletes > deleteCount ? $0 : nil }
    }

    /// The backup is not done, a place did not answer, or the file on the card is not the one that was imported.
    static func notCheckedLine(_ count: Int) -> String {
        count == 1
            ? "1 file stays on the card. \(AppName.full) could not check its backups."
            : "\(count.formatted()) files stay on the card. \(AppName.full) could not check their backups."
    }

    /// The page when the main button has no file to delete, for example after "Delete all" broke off: what is on the card now.
    static func left(_ status: CardImportStatus?, isMounted: Bool) -> (title: String, text: String?) {
        guard isMounted else { return ("The card is out", "Put it in again to see what is left on it.") }
        guard let choice = EmptyCardChoice(status), let onCard = status?.onCard else {
            return ("Looking at the card", "\(AppName.full) checks what is on it.")
        }
        switch onCard {
        case 0: return ("No photos or videos are left on the card", nil)
        case 1: return ("1 file is left on the card", choice.notInAlbum == 1 ? "It is not in \(AppName.full)." : nil)
        default:
            let one = choice.notInAlbum == 1
            return (
                "\(onCard.formatted()) files are left on the card",
                choice.notInAlbum == 0 ? nil
                    : "\(choice.notInAlbum.formatted()) of them \(one ? "is" : "are") not in \(AppName.full).")
        }
    }

    /// The engine throws only before it deletes the first file. Without its answer nobody knows how far it came.
    static func emptyingFailed(_ error: any Error) -> String {
        let isAnswer = switch error {
        case XPCEngineError.connection, XPCEngineError.unexpectedResponse, XPCEngineError.timedOut, is DecodingError: false
        default: true
        }
        return error.localizedDescription
            + (isAnswer ? " No file was deleted." : " Some files can be gone from the card already.")
    }
}
