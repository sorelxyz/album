import Foundation
import RollCore
import RollEngine

// MARK: - Favourites and AI edits

extension StubEngine {
    func setFavourite(assetIDs: [Int64], isFavourite: Bool) async throws {
        record(isFavourite ? "favourite" : "no favourite", assetIDs)
    }

    /// The new AI edit has the id of its source plus 1000.
    func addAIEdit(sourceID: Int64, imageFile: URL, prompt: String) async throws -> Int64 {
        record("AI edit of", [sourceID], ": \(prompt)")
        return sourceID + 1_000
    }

    func releaseAIEdits(ids: [Int64]) async throws { record("release", ids) }
}
