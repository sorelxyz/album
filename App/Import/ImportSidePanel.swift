import RollCore
import RollEngine
import SwiftUI

/// The library's panel for a card photo: the editor or the details. It stands beside the bar and the photo, over the
/// full height of the window.
struct ImportSidePanel: View {
    var state: ImportReviewState
    var editor: ImportPhotoEditor

    var body: some View {
        if state.showsPanel, let selection = state.selection, let current = selection.current, let details = state.details {
            PhotoSidePanel(
                tab: Binding(get: { state.panelTab }, set: { state.showTab($0, model: editor.model) }),
                edit: editor.model, source: editor.source,
                drawer: withAlbums(details, of: current.id, in: selection),
                drawerActions: InfoDrawerActions(
                    close: { state.closePanel(model: editor.model) },
                    addToCollection: { name in selection.addCollection(name, to: current.id) }))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // An edit after the last save would not be in the import.
                .disabled(state.starting)
        }
    }

    /// The albums chosen for this file in the review (they are made on import).
    private func withAlbums(_ model: InfoDrawerModel, of itemID: String, in selection: ImportSelection) -> InfoDrawerModel {
        var model = model
        model.collections = (selection.collections[itemID] ?? []).enumerated().map { index, name in
            CollectionSummary(
                id: Int64(index), name: name, count: selection.count(inCollection: name), coverAssetIDs: [],
                firstDate: .distantPast, lastDate: .distantPast)
        }
        return model
    }
}
