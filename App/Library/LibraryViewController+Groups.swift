import AppKit
import RollCore
import RollEngine

// MARK: - Groups of similar photos

extension LibraryViewController {
    /// A click on the number: the group opens in its place, or closes again. The tile with the number stays where it is in the
    /// window.
    func toggleGroup(of asset: Asset) {
        guard let group = content.group(of: asset) else { return }
        var open = content.groups.open
        if open.remove(group.id) == nil { open.insert(group.id) }
        setOpenGroups(open)
    }

    func setOpenGroups(_ ids: Set<Int64>) {
        // The first tile of the group that changes: the closed one, or the first of the open ones, which stand in its place.
        let changed = content.groups.open.symmetricDifference(ids)
        let item = content.assets.firstIndex { asset in content.group(of: asset).map { changed.contains($0.id) } ?? false }
        let clip = scrollView.contentView.bounds.minY
        let anchor = item.flatMap { item in
            layout.frame(of: item).map { Anchor(item: item, unitY: 0, viewY: $0.minY - clip) }
        }
        content.setOpen(ids)
        showTiles(keeping: anchor)
    }

    /// What the menu of a right-click says about groups. Only on the page that shows them.
    func groupItems(for assets: [Asset]) -> [NSMenuItem] {
        guard page == .library else { return [] }
        let photos = assets.filter { $0.kind == .photo && !$0.isAIEdit }, ids = photos.compactMap(\.id)
        let groups = photos.compactMap { content.group(of: $0) }
        var items: [NSMenuItem] = []
        if photos.count > 1, groups.count < photos.count || Set(groups.map(\.id)).count > 1 {
            items.append(PhotoMenuItem("Group") { [weak self] in self?.change { try await $0.groupPhotos(ids: ids) } })
        }
        if assets.count == 1, let id = ids.first, let group = groups.first, group.top != id {
            items.append(PhotoMenuItem("Put on top") { [weak self] in self?.change { try await $0.putOnTop(assetID: id) } })
        }
        if !photos.isEmpty, photos.count == assets.count, groups.count == photos.count {
            items.append(PhotoMenuItem("Take out of the group") { [weak self] in
                self?.change { try await $0.takeOutOfGroup(ids: ids) }
            })
        }
        return items.isEmpty ? [] : [.separator()] + items
    }

    /// The page shows the change when the engine says that the photos changed.
    private func change(_ call: @escaping @Sendable (any RollEngineAPI) async throws -> Void) {
        let engine = environment.engine, toasts = environment.toasts, pastes = environment.pastes
        Task { [weak self] in
            do {
                try await call(engine)
                pastes.end()
                self?.clearSelection()
            } catch {
                toasts.show(error.localizedDescription)
            }
        }
    }
}
