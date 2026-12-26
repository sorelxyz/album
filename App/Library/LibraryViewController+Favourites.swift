import AppKit
import RollCore

// MARK: - Favourites

extension LibraryViewController {
    /// F: the chosen photos, else the photo under the pointer.
    func toggleFavourites() -> Bool {
        var assets = chosen
        if assets.isEmpty, let item = hovered?.item, content.assets.indices.contains(item) { assets = [content.assets[item]] }
        guard !assets.isEmpty else { return false }
        setFavourite(assets, !assets.allSatisfy(\.isFavourite))
        return true
    }

    /// VoiceOver's action on a tile: the photo as it is now, not as it was when the tile was made.
    func toggleFavourite(id: Int64?) {
        guard let asset = content.assets.first(where: { $0.id == id }) else { return }
        setFavourite([asset], !asset.isFavourite)
    }

    /// The grid shows the change at once. Several photos say what happened, with Undo: they did not all have the same heart
    /// before.
    func setFavourite(_ assets: [Asset], _ isFavourite: Bool) {
        let changed = assets.filter { $0.isFavourite != isFavourite }
        let ids = changed.compactMap(\.id)
        guard !ids.isEmpty else { return }
        showFavourite(ids, isFavourite)
        let engine = environment.engine, toasts = environment.toasts, pastes = environment.pastes
        let words = LibraryWords.count(changed) + (isFavourite ? " added to Favourites" : " removed from Favourites")
        Task { [weak self] in
            do {
                try await engine.setFavourite(assetIDs: ids, isFavourite: isFavourite)
            } catch {
                self?.showFavourite(ids, !isFavourite)
                toasts.show(error.localizedDescription)
                return
            }
            pastes.end()
            guard ids.count > 1 else { return }
            toasts.show(words) {
                Task { [weak self] in
                    self?.showFavourite(ids, !isFavourite)
                    do {
                        try await engine.setFavourite(assetIDs: ids, isFavourite: !isFavourite)
                    } catch {
                        self?.showFavourite(ids, isFavourite)
                        toasts.show(error.localizedDescription)
                    }
                }
            }
        }
    }

    /// The photos above the first changed one stay where they are; the others glide. On the page of the favourites a photo that
    /// is not one any more leaves.
    private func showFavourite(_ ids: [Int64], _ isFavourite: Bool) {
        var changed = content
        changed.setFavourite(Set(ids), isFavourite)
        // The engine tells of the change too, and a photo that left comes back with that.
        glidesNext = true
        glide {
            if changed.assets.count == content.assets.count {
                content = changed
                layout.tall = content.tall
                place(keeping: topAnchor)
            } else {
                replace(with: changed)
            }
        }
        for case let cell as PhotoCell in gridView.visibleItems() {
            guard let item = gridView.indexPath(for: cell)?.item, content.assets.indices.contains(item) else { continue }
            cell.mark(content.assets[item], pops: true)
            cell.load(environment.thumbnails, pixelSize: pixelSize(of: item))
        }
        hover(at: view.window?.mouseLocationOutsideOfEventStream)
        selectionChanged()
    }
}
