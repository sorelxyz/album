import Foundation
import RollCore
import RollEngine

// MARK: - Edits

extension StubEngine {
    func edit(assetID: Int64) async -> EditRecipe? { state.withLock { $0.edits[assetID] } }
    func saveEdit(assetID: Int64, recipe: EditRecipe) async throws {
        state.withLock { $0.edits[assetID] = recipe }
    }
    func revertEdit(assetID: Int64) async throws { throw Unused() }

    // MARK: - Edits in the import review
    func reviewRecipe(cardID: String, itemID: String) async throws -> EditRecipe? {
        guard let recipes = state.withLock({ $0.reviewRecipes }) else { throw Unused() }
        return recipes[itemID]
    }
    func saveReviewRecipe(cardID: String, itemID: String, recipe: EditRecipe) async throws {
        try state.withLock { state in
            guard state.reviewRecipes != nil else { throw Unused() }
            guard state.recipeFailures == 0 else {
                state.recipeFailures -= 1
                throw CocoaError(.fileWriteUnknown)
            }
            state.reviewRecipes?[itemID] = recipe
        }
    }
    func reviewEditSource(cardID: String, itemID: String) async throws -> EditSourceInfo { throw Unused() }
    func renderReviewItem(
        cardID: String, itemID: String, recipe: EditRecipe, maxPixel: Int, wholeFrame: Bool
    ) async throws -> Data { throw Unused() }
}
