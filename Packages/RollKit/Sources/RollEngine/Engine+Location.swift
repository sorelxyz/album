import Foundation
import RollCore

// MARK: - Location

extension Engine {
    public func setLocation(assetIDs: [Int64], place: String?) async throws {
        try requireChangesAllowed()
        try catalog.setLocation(assetIDs: assetIDs, place: place)
        emitEvent(.assetsChanged)
    }
}
