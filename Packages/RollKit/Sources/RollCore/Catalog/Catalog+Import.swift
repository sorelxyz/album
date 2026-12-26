import Foundation
import GRDB

// MARK: - Import cancel and drag-in

extension Catalog {
    /// True when an asset (in any state, deleted ones too) has this size. A dropped file of another size cannot be
    /// a duplicate, so the import hashes a file before its copy only when this is true.
    public func hasAsset(byteSize: Int64) throws -> Bool {
        try database.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM asset WHERE byteSize = ?)", arguments: [byteSize])
                ?? false
        }
    }
}
