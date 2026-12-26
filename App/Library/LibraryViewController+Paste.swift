import AppKit
import RollCore
import RollEngine

// MARK: - One edit on many photos

/// The words of copy and paste in the library.
enum EditPasteWords {
    static let copied = "Edit copied"
    static let nothingToCopy = "This photo has no edit to copy"
    static let noVideos = "Videos have no edits."

    /// "Edit pasted on 12 photos. Videos have no edits."
    static func pasted(_ photos: Int, leavesOutVideos: Bool) -> String {
        let words = "Edit pasted on \(Formats.count(photos, "photo"))"
        return leavesOutVideos ? "\(words). \(noVideos)" : words
    }

    static let putBack = "Put it back"

    /// After ⌘Z without a message on screen: nothing else says what it did.
    static func takenBack(_ photos: Int) -> String { "The edit is taken back on \(Formats.count(photos, "photo"))" }

    static func question(_ photos: Int) -> String { "Paste the edit on \(Formats.count(photos, "photo"))?" }
}

/// The question before an edit goes on very many photos.
@MainActor
enum PasteConfirmation {
    /// Up to this many photos get the edit without a question: the message after it has an Undo.
    static let askAbove = 200

    /// Runs `confirmed` on Paste.
    static func ask(count: Int, in window: NSWindow?, confirmed: @escaping @MainActor () -> Void) {
        let alert = NSAlert()
        alert.messageText = EditPasteWords.question(count)
        alert.addButton(withTitle: "Paste")
        alert.addButton(withTitle: "Cancel")
        guard let window else { return }
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { confirmed() }
        }
    }
}

/// Edit > Copy and Edit > Paste.
extension LibraryViewController {
    /// The edit of the chosen photo; of several, that of the one that was clicked last.
    @objc func copy(_ sender: Any?) {
        let assets = chosen
        guard let asset = assets.first(where: { $0.id == selection.focus }) ?? assets.first, let id = asset.id else { return }
        let engine = environment.engine, toasts = environment.toasts, clipboard = environment.editClipboard
        guard asset.kind == .photo else { return toasts.show(EditPasteWords.noVideos) }
        Task {
            do {
                // An edit with only a crop or masks has nothing for another photo.
                guard let edit = try await engine.edit(assetID: id)?.copied, !edit.isIdentity
                else { return toasts.show(EditPasteWords.nothingToCopy) }
                clipboard.recipe = edit
                toasts.show(EditPasteWords.copied)
            } catch {
                toasts.show(error.localizedDescription)
            }
        }
    }

    @objc func paste(_ sender: Any?) {
        guard let edit = environment.editClipboard.recipe, !selection.isEmpty else { return }
        let assets = chosen, photos = assets.filter { $0.kind == .photo }.compactMap(\.id)
        guard !photos.isEmpty else { return environment.toasts.show(EditPasteWords.noVideos) }
        let words = EditPasteWords.pasted(photos.count, leavesOutVideos: photos.count < assets.count)
        guard photos.count > PasteConfirmation.askAbove else { return paste(edit, on: photos, words: words) }
        confirmPaste(photos.count, view.window) { [weak self] in self?.paste(edit, on: photos, words: words) }
    }

    /// Crop and masks of each photo stay as they are.
    private func paste(_ edit: EditRecipe, on photos: [Int64], words: String) {
        let engine = environment.engine, toasts = environment.toasts, pastes = environment.pastes
        Task {
            do {
                var before: [SavedEdit] = [], after: [SavedEdit] = []
                for id in photos {
                    let old = try await engine.edit(assetID: id) ?? EditRecipe()
                    before.append(SavedEdit(assetID: id, recipe: old))
                    after.append(SavedEdit(assetID: id, recipe: old.pasting(edit)))
                }
                try await engine.saveEdits(after)
                pastes.add(PasteHistory.Paste(before: before, after: after), words: words)
            } catch {
                toasts.show(error.localizedDescription)
            }
        }
    }
}
