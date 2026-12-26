import Foundation
import GRDB

// MARK: - Space

extension Catalog {
    /// The photos and videos with a small copy on this Mac: they open at once, also when their original is only in the backup.
    public func assetsWithCopy() throws -> Set<Int64> {
        try database.read { db in
            try Set(Int64.fetchAll(db, sql: "SELECT assetID FROM localCopy WHERE state = 'ready'"))
        }
    }
}
