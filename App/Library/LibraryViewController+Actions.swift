import AppKit
import RollCore
import SwiftUI

// MARK: - Clicks, keys and the chosen photos

extension LibraryViewController: LibraryGridActions {
    func gridItem(at point: CGPoint) -> GridHit? {
        guard let item = layout.item(at: point), let frame = layout.frame(of: item) else { return nil }
        let inside = CGPoint(x: point.x - frame.minX, y: point.y - frame.minY)
        if PhotoCell.checkTarget.contains(inside) { return GridHit(item: item, part: .check) }
        if let number = content.numbers[item],
           PhotoCell.numberFrame(in: frame.size, count: number.count).insetBy(dx: -6, dy: -6).contains(inside) {
            return GridHit(item: item, part: .number)
        }
        // While photos are chosen, a click on a photo chooses, also in its corner. The bar has the heart then.
        guard selection.isEmpty, content.assets.indices.contains(item) else { return GridHit(item: item) }
        let heart = PhotoCell.heartFrame(in: frame.size, duration: PhotoCell.duration(content.assets[item]))
        return GridHit(item: item, part: heart.insetBy(dx: -4, dy: -4).contains(inside) ? .heart : .photo)
    }

    func gridClicked(_ hit: GridHit, modifiers: NSEvent.ModifierFlags) {
        guard content.assets.indices.contains(hit.item) else { return }
        let asset = content.assets[hit.item]
        let isPlain = modifiers.isDisjoint(with: [.shift, .command])
        switch hit.part {
        case .heart where isPlain: setFavourite([asset], !asset.isFavourite)
        case .number where isPlain: toggleGroup(of: asset)
        default: gridClicked(asset, onCheck: hit.onCheck, modifiers: modifiers)
        }
    }

    func gridClicked(_ item: Int, onCheck: Bool, modifiers: NSEvent.ModifierFlags) {
        gridClicked(GridHit(item: item, part: onCheck ? .check : .photo), modifiers: modifiers)
    }

    /// A plain click opens the photo. While photos are chosen it chooses.
    func gridClicked(_ asset: Asset, onCheck: Bool, modifiers: NSEvent.ModifierFlags) {
        guard let id = asset.id else { return }
        if modifiers.contains(.shift) {
            selection.extend(to: id, order: order)
        } else if onCheck || modifiers.contains(.command) || !selection.isEmpty {
            selection.toggle(id)
        } else {
            environment.openPhoto(id, context: query)
            return
        }
        selectionChanged()
    }

    func gridClickedBeside(modifiers: NSEvent.ModifierFlags) {
        guard !selection.isEmpty, modifiers.isDisjoint(with: [.shift, .command]) else { return }
        clearSelection()
    }

    func gridTakes(_ item: Int) -> Bool {
        content.assets.indices.contains(item) && content.assets[item].id.map(selection.contains) == true
    }

    func gridHeld(_ item: Int?) {
        guard item != held else { return }
        let changed = [held, item].compactMap(\.self)
        held = item
        for item in changed { showTile(item, animated: true) }
    }

    func gridKey(_ key: LibraryGridView.Key) -> Bool {
        switch key {
        case .zoom(let step):
            zoom(by: step)
        case .delete:
            delete(chosen)
        case .escape:
            guard !selection.isEmpty else { return false }
            clearSelection()
        case .open:
            guard let id = selection.focus ?? chosen.first?.id, selection.contains(id) else { return false }
            environment.openPhoto(id, context: query)
        case .favourite:
            return toggleFavourites()
        case .arrow(let direction, let extends):
            move(direction, extends: extends)
        }
        return true
    }

    /// The arrows choose the photo next to the last one, ⇧ with the photos in between.
    private func move(_ direction: LibraryLayout.Direction, extends: Bool) {
        let from = selection.focus.flatMap { id in content.assets.firstIndex { $0.id == id } }
        let target = from.map { layout.item(direction, of: $0) ?? $0 }
            ?? layout.item(nearest: CGPoint(x: 0, y: scrollView.documentVisibleRect.minY + 1))
        guard let target, let id = content.assets[target].id, let frame = layout.frame(of: target) else { return }
        if extends { selection.extend(to: id, order: order) } else { selection.choose(id) }
        gridView.scrollToVisible(frame.insetBy(dx: 0, dy: -Theme.gap))
        selectionChanged()
    }

    func gridChooseAll() {
        selection.chooseAll(order)
        selectionChanged()
    }

    var gridCanUndo: Bool { environment.toasts.current?.undo != nil || environment.pastes.canUndo }
    func gridUndo() {
        if !environment.toasts.undo() { environment.pastes.undo() }
    }

    private var order: [Int64] { content.assets.compactMap(\.id) }

    /// The chosen photos, in the order of the grid.
    var chosen: [Asset] {
        content.assets.filter { $0.id.map(selection.contains) ?? false }
    }

    func clearSelection() {
        selection.clear()
        selectionChanged()
    }

    /// Draws the tiles again and shows, changes or takes away the bar at the bottom of the window.
    func selectionChanged() {
        for case let cell as PhotoCell in gridView.visibleItems() {
            guard let item = gridView.indexPath(for: cell)?.item else { continue }
            show(cell, item: item, animated: true)
        }
        // The open panel follows the chosen photos, and goes with the last one.
        if !environment.photosToExport.isEmpty { environment.photosToExport = chosenPhotos }
        guard !selection.isEmpty else {
            environment.shell.bottomBar = nil
            return
        }
        let assets = chosen
        environment.shell.bottomBar = AnyView(SelectionBar(count: selection.count) { [weak self] in
            self?.clearSelection()
        } actions: {
            LibrarySelectionActions(
                isAlbum: page.albumName != nil, areFavourites: assets.allSatisfy(\.isFavourite),
                hasPhotos: assets.contains { $0.kind == .photo },
                isExporting: { [environment] in !environment.photosToExport.isEmpty },
                addToAlbum: { [weak self] in self.map { $0.addToAlbum($0.chosen) } },
                removeFromAlbum: { [weak self] in self.map { $0.removeFromAlbum($0.chosen) } },
                favourite: { [weak self] in _ = self?.toggleFavourites() },
                export: { [weak self] in self?.exportChosen() },
                delete: { [weak self] in self.map { $0.delete($0.chosen) } })
        })
    }

    // MARK: Pointer

    func gridHovered(_ hit: GridHit?) {
        guard hit != hovered else { return }
        let before = hovered?.item
        hovered = hit
        for item in Set([before, hit?.item].compactMap(\.self)) { showTile(item, animated: false) }
    }

    /// The photos moved under a pointer that stands still.
    func hoverAfterScroll() {
        guard hovered != nil else { return }
        hover(at: view.window?.mouseLocationOutsideOfEventStream)
    }

    /// `point` is in the window.
    func hover(at point: CGPoint?) {
        guard let point, view.window != nil else { return }
        let inGrid = gridView.convert(point, from: nil)
        gridHovered(gridView.visibleRect.contains(inGrid) ? gridItem(at: inGrid) : nil)
    }

    private func showTile(_ item: Int, animated: Bool) {
        guard let cell = gridView.item(at: IndexPath(item: item, section: 0)) as? PhotoCell else { return }
        show(cell, item: item, animated: animated)
    }

    func show(_ cell: PhotoCell, item: Int, animated: Bool) {
        cell.show(
            PhotoCell.Look(
                isChosen: gridTakes(item), pointer: hovered?.item == item ? hovered?.part : nil, offersHeart: selection.isEmpty,
                isHeld: held == item), animated: animated)
    }
}

// MARK: - What can be done with photos

extension LibraryViewController {
    /// The menu of a right-click: for the chosen photos when the photo is one of them, else for this photo.
    func gridMenu(_ item: Int) -> NSMenu? {
        guard content.assets.indices.contains(item), let id = content.assets[item].id else { return nil }
        let assets = selection.contains(id) ? chosen : [content.assets[item]]
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(PhotoMenuItem("Add to album…") { [weak self] in self?.addToAlbum(assets) })
        if page.albumName != nil {
            menu.addItem(PhotoMenuItem("Remove from album") { [weak self] in self?.removeFromAlbum(assets) })
        }
        let show = PhotoMenuItem("Show in Finder") { [weak self] in self?.showInFinder(assets) }
        show.isEnabled = assets.count == 1 || assets.contains { $0.localPath != nil }
        menu.addItem(show)
        for item in groupItems(for: assets) { menu.addItem(item) }
        menu.addItem(.separator())
        let delete = PhotoMenuItem(assets.count == 1 ? "Delete" : "Delete \(LibraryWords.count(assets))") { [weak self] in
            self?.delete(assets)
        }
        delete.keyEquivalent = "\u{8}"
        delete.keyEquivalentModifierMask = []
        menu.addItem(delete)
        return menu
    }

    func addToAlbum(_ assets: [Asset]) {
        guard !assets.isEmpty else { return }
        environment.albumPrompt = AlbumPrompt(assetIDs: assets.compactMap(\.id))
    }

    /// Videos have no JPG.
    private var chosenPhotos: [Int64] { chosen.filter { $0.kind == .photo }.compactMap(\.id) }

    private func exportChosen() { environment.exportPhotos(assetIDs: chosenPhotos) }

    /// The photos stay in the library.
    func removeFromAlbum(_ assets: [Asset]) {
        guard let name = page.albumName, !assets.isEmpty else { return }
        let ids = assets.compactMap(\.id), words = LibraryWords.count(assets)
        let engine = environment.engine, toasts = environment.toasts
        Task { [weak self] in
            do {
                try await engine.removeFromCollection(assetIDs: ids, name: name, deletingIfEmpty: false)
            } catch {
                toasts.show(error.localizedDescription)
                return
            }
            self?.clearSelection()
            toasts.show("\(words) removed from \(name)") {
                Task {
                    do {
                        try await engine.addToCollection(assetIDs: ids, name: name)
                    } catch {
                        toasts.show(error.localizedDescription)
                    }
                }
            }
        }
    }

    /// Moves photos to Recently Deleted, with Undo. Asks first only for a large number (`DeleteConfirmation`).
    func delete(_ assets: [Asset]) {
        guard !assets.isEmpty else { return }
        guard assets.count > DeleteConfirmation.askAbove else { return deleteNow(assets) }
        DeleteConfirmation.ask(count: assets.count, in: view.window) { [weak self] in self?.deleteNow(assets) }
    }

    private func deleteNow(_ assets: [Asset]) {
        let ids = assets.compactMap(\.id), words = LibraryWords.count(assets)
        let engine = environment.engine, toasts = environment.toasts
        glidesNext = true
        Task { [weak self] in
            do {
                try await engine.deleteAssets(ids: ids)
            } catch {
                DeleteConfirmation.showFailure(error, in: self?.view.window)
                return
            }
            self?.clearSelection()
            toasts.show("\(words) deleted") {
                self?.glidesNext = true
                Task {
                    do {
                        try await engine.restoreAssets(ids: ids)
                    } catch {
                        toasts.show(error.localizedDescription)
                    }
                }
            }
        }
    }

    /// One photo comes from the cloud first when it is not on this Mac, as in the photo view. Of many, only those that
    /// are here show.
    private func showInFinder(_ assets: [Asset]) {
        let here = assets.compactMap(\.localPath).map { URL(fileURLWithPath: $0) }
        guard here.isEmpty, let id = assets.first?.id else {
            NSWorkspace.shared.activateFileViewerSelecting(here)
            return
        }
        let engine = environment.engine, toasts = environment.toasts
        Task {
            do {
                NSWorkspace.shared.activateFileViewerSelecting([try await engine.originalURL(assetID: id)])
            } catch {
                toasts.show(error.localizedDescription)
            }
        }
    }
}

/// A menu item that runs a closure.
final class PhotoMenuItem: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(chosen(_:)), keyEquivalent: "")
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    @objc private func chosen(_ sender: Any?) { run() }
}

// MARK: - File > Save as JPG

extension LibraryViewController: SavesAsJPG, NSMenuItemValidation {
    func saveAsJPG(_ sender: Any?) { exportChosen() }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(saveAsJPG(_:)): !chosenPhotos.isEmpty
        case #selector(copy(_:)): !selection.isEmpty
        case #selector(paste(_:)): !selection.isEmpty && environment.editClipboard.recipe != nil
        default: true
        }
    }
}
