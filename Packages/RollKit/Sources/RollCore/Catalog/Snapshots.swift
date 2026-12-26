import Foundation
import GRDB

extension Catalog {
    /// Writes a consistent copy of the whole catalog to `url` with `VACUUM INTO`. The copy is
    /// one self-contained file (rollback journal mode) that `openReadOnly` can open. Throws
    /// when a file exists at `url`.
    public func snapshot(to url: URL) throws {
        try database.writeWithoutTransaction { db in
            try db.execute(sql: "VACUUM INTO ?", arguments: [url.path])
        }
    }
}
