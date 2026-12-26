import AppKit
import RollCore

// MARK: - Delete

extension PhotoViewController {
    /// Moves this photo to Recently Deleted, then shows the next one (or goes back). As in the library, there is no question
    /// for one photo: the message has an Undo.
    func deleteCurrent() {
        guard let asset = state.details?.asset, let id = asset.id, id == state.assetID, id != deleting, !isLeaving else { return }
        deleting = id
        let engine = environment.engine, pastes = environment.pastes, toasts = environment.toasts
        let words = "\(LibraryWords.count([asset])) deleted"
        Task { [weak self] in
            // Before the engine has it: the engine tells of the delete before it answers, and then the page reads its list again
            // without the photo.
            await self?.listIsRead(with: id)
            let index = self?.ids.firstIndex(of: id), next = self.flatMap { PhotoOrder.after(id, in: $0.ids) }
            do {
                try await engine.deleteAssets(ids: [id])
            } catch {
                self?.deleting = nil
                DeleteConfirmation.showFailure(error, in: self?.view.window)
                return
            }
            pastes.end()
            self?.takeOut(id, next: next)
            toasts.show(words) {
                Task { [weak self] in
                    do {
                        try await engine.restoreAssets(ids: [id])
                        self?.putBack(id, at: index)
                    } catch {
                        toasts.show(error.localizedDescription)
                    }
                }
            }
        }
    }

    /// The deleted photo goes from the list and from the page.
    private func takeOut(_ id: Int64, next: (id: Int64, isLater: Bool)?) {
        ids.removeAll { $0 == id }
        // The user is at another photo already.
        guard state.assetID == id, !isLeaving else { return }
        guard let next else { return environment.closePhoto() }
        swap.start(from: next.isLater ? .right : .left, leavingTo: .small)
        environment.openPhoto(next.id, context: context)
    }

    /// Undo. The photo comes back into its place in the list, and onto the page when that is still open.
    private func putBack(_ id: Int64, at index: Int?) {
        if deleting == id { deleting = nil }
        guard view.window != nil, !isLeaving else { return }
        if let index, !ids.contains(id) { ids.insert(id, at: min(index, ids.count)) }
        guard state.assetID != id, !ai.isOpen else { return }
        let isLater = (ids.firstIndex(of: state.assetID) ?? 0) > (ids.firstIndex(of: id) ?? 0)
        swap.start(from: .small, leavingTo: isLater ? .right : .left)
        environment.openPhoto(id, context: context)
    }
}

/// The photo that takes the place of a deleted one. Pure, for tests.
enum PhotoOrder {
    /// The next one, or the one before it at the end; nil when there is no other.
    static func after(_ id: Int64, in ids: [Int64]) -> (id: Int64, isLater: Bool)? {
        guard let index = ids.firstIndex(of: id) else { return nil }
        if ids.indices.contains(index + 1) { return (ids[index + 1], true) }
        return index > 0 ? (ids[index - 1], false) : nil
    }
}
