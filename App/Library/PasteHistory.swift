import RollCore
import RollEngine

/// The pastes in the library that ⌘Z takes back when their message is gone, the last one first. Not in the undo manager of the
/// window: a text field without steps of its own passes ⌘Z on to that one, and the user would undo a paste while typing.
@MainActor
final class PasteHistory {
    /// The edits of the same photos, before a paste and after it.
    final class Paste {
        let before: [SavedEdit]
        let after: [SavedEdit]

        init(before: [SavedEdit], after: [SavedEdit]) {
            self.before = before
            self.after = after
        }

        func only(_ photos: Set<Int64>) -> Paste {
            Paste(before: before.filter { photos.contains($0.assetID) }, after: after.filter { photos.contains($0.assetID) })
        }
    }

    private let engine: any RollEngineAPI
    private let toasts: ToastCenter
    private var pastes: [Paste] = []

    init(engine: any RollEngineAPI, toasts: ToastCenter) {
        self.engine = engine
        self.toasts = toasts
        toasts.onUndo = { [weak self] in self?.end() }
    }

    /// A paste was saved. Its message has an Undo, and later ⌘Z does the same.
    func add(_ paste: Paste, words: String) {
        // The message ends the steps of before (`onUndo`), but a paste is only the next one.
        let steps = pastes + [paste]
        toasts.show(words) { self.takeBack(paste, isSaid: true) }
        pastes = steps
    }

    var canUndo: Bool { !pastes.isEmpty }

    /// ⌘Z without a message. Only while nobody types.
    func undo() {
        if let last = pastes.last { takeBack(last, isSaid: false) }
    }

    /// The user did something else after the pastes: ⌘Z must not reach past it. A message with an Undo does this by itself.
    func end() { pastes = [] }

    /// - Parameter isSaid: the user clicked Undo in the message of this paste, and knows what it does.
    private func takeBack(_ paste: Paste, isSaid: Bool) {
        pastes.removeAll { $0 === paste }
        Task {
            do {
                let back = paste.only(try await save(paste.before, over: paste.after))
                guard !isSaid, !back.before.isEmpty else { return }
                toasts.show(EditPasteWords.takenBack(back.before.count), action: putBack(back))
            } catch {
                // ⌘Z can try it again.
                pastes.append(paste)
                toasts.show(error.localizedDescription)
            }
        }
    }

    private func putBack(_ paste: Paste) -> ToastCenter.Action {
        ToastCenter.Action(title: EditPasteWords.putBack) {
            Task {
                do {
                    let again = paste.only(try await self.save(paste.after, over: paste.before)), count = again.after.count
                    guard count > 0 else { return }
                    self.add(again, words: EditPasteWords.pasted(count, leavesOutVideos: false))
                } catch {
                    self.toasts.show(error.localizedDescription, action: self.putBack(paste))
                }
            }
        }
    }

    /// Returns the photos that got their edit of `new`. One that got another edit than `old` since then keeps it.
    private func save(_ new: [SavedEdit], over old: [SavedEdit]) async throws -> Set<Int64> {
        var edits: [SavedEdit] = []
        for (new, old) in zip(new, old)
        where try await (engine.edit(assetID: old.assetID) ?? EditRecipe()) == old.recipe { edits.append(new) }
        if !edits.isEmpty { try await engine.saveEdits(edits) }
        return Set(edits.map(\.assetID))
    }
}
