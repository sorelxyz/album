import Foundation
import RollCore

// MARK: - Favourites

extension Engine {
    public func setFavourite(assetIDs: [Int64], isFavourite: Bool) async throws {
        try requireChangesAllowed()
        guard try !catalog.setFavourite(ids: assetIDs, isFavourite: isFavourite).isEmpty else { return }
        emitEvent(.assetsChanged)
    }
}
