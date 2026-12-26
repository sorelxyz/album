import Foundation
import RollCore
import RollEngine

// MARK: - Groups, location and many edits

extension StubEngine {
    func groupPhotos(ids: [Int64]) async throws { record("group", ids) }
    func takeOutOfGroup(ids: [Int64]) async throws { record("take out", ids) }
    func putOnTop(assetID: Int64) async throws { record("top", [assetID]) }
    func setLocation(assetIDs: [Int64], place: String?) async throws { record("location", assetIDs, ": \(place ?? "none")") }
    func saveEdits(_ edits: [SavedEdit]) async throws {
        try state.withLock { state in
            if let failure = state.saveEditsFailure { throw failure }
            for edit in edits { state.edits[edit.assetID] = edit.recipe.isIdentity ? nil : edit.recipe }
            state.savedEdits.append(edits.count)
        }
    }
}
