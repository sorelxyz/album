import Foundation
import RollEngine

/// Starts the import of a review.
///
/// The engine imports a photo with the edit that its card session holds. An edit that did not get there would be lost
/// without a word, so the import does not start while a photo to import has one.
@MainActor
enum ImportStart {
    enum Outcome: Equatable {
        case started(ImportSession)
        /// The names of the files whose edit the engine does not have, also after another try.
        case unsavedEdits([String])
        case failed(String)
    }

    /// `withoutUnsavedEdits`: the user chose to import those photos as they are.
    static func run(
        engine: any RollEngineAPI, cardID: String, card: CardSummary?, selection: ImportSelection,
        editor: ImportPhotoEditor, withoutUnsavedEdits: Bool = false
    ) async -> Outcome {
        // The decisions of this moment: the review can change while the edits are saved.
        let decisions = selection.decisions()
        let session = ImportSession.make(selection: selection, cardID: cardID, card: card)
        let unsaved = await editor.flush()
        let lost = decisions.filter { $0.keep && unsaved.contains($0.itemID) }
        if !lost.isEmpty, !withoutUnsavedEdits {
            return .unsavedEdits(lost.map { selection.item(id: $0.itemID)?.fileName ?? $0.itemID })
        }
        do {
            try await engine.startImport(cardID: cardID, decisions: decisions)
            return .started(session)
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
