import Foundation
import GRDB

// MARK: - Sharing

extension Catalog {
    /// The id, the name and the live photos and videos of an album, oldest first. Nil when there is no such album.
    public func albumForSharing(name: String) throws -> (id: Int64, name: String, items: [AlbumItem])? {
        try database.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT id, name FROM collection WHERE name = ?", arguments: [name])
            else { return nil }
            return (row["id"], row["name"], try Self.albumItems(db, collectionID: row["id"]))
        }
    }

    private static func albumItems(_ db: Database, collectionID: Int64) throws -> [AlbumItem] {
        try Row.fetchAll(db, sql: """
            SELECT asset.*, edit.recipe AS editRecipe
            FROM asset JOIN assetCollection ON assetCollection.assetID = asset.id
            LEFT JOIN edit ON edit.assetID = asset.id
            WHERE assetCollection.collectionID = ? AND asset.deletedAt IS NULL
            ORDER BY asset.captureDate, asset.id
            """, arguments: [collectionID]
        ).map { AlbumItem(asset: try Asset(row: $0), recipe: $0["editRecipe"]) }
    }

    public func shares() throws -> [ShareRecord] {
        try database.read { db in try ShareRecord.order(Column("createdAt"), Column("id")).fetchAll(db) }
    }

    public func share(id: String) throws -> ShareRecord? {
        try database.read { db in try ShareRecord.fetchOne(db, key: id) }
    }

    public func shareItems(shareID: String) throws -> [ShareItemRecord] {
        try database.read { db in
            try ShareItemRecord.filter(Column("shareID") == shareID).order(Column("position")).fetchAll(db)
        }
    }

    public func shareFiles(shareID: String) throws -> [ShareFileRecord] {
        try database.read { db in try ShareFileRecord.filter(Column("shareID") == shareID).fetchAll(db) }
    }

    // MARK: Requests

    /// Saves a new link. Returns false when its album has one already.
    public func insertShare(_ share: ShareRecord, items: [ShareItemRecord]) throws -> Bool {
        try database.write { db in
            guard try ShareRecord.filter(Column("collectionID") == share.collectionID).fetchCount(db) == 0 else { return false }
            try share.insert(db)
            for item in items { try item.insert(db) }
            return true
        }
    }

    /// "Update link": the link is for these photos and videos from now on. A link that is being stopped stays so (false).
    public func requestShareUpdate(id: String, title: String, items: [ShareItemRecord], now: Date) throws -> Bool {
        try database.write { db in
            try db.execute(sql: """
                UPDATE share SET state = 'working', revision = revision + 1, title = ?, updatedAt = ?, problem = NULL
                WHERE id = ? AND state != 'stopping'
                """, arguments: [title, now, id])
            guard db.changesCount > 0 else { return false }
            try ShareItemRecord.filter(Column("shareID") == id).deleteAll(db)
            for item in items { try item.insert(db) }
            return true
        }
    }

    /// "Stop sharing". There is no way back from here.
    public func requestShareStop(id: String) throws {
        try database.write { db in
            try db.execute(
                sql: "UPDATE share SET state = 'stopping', problem = NULL WHERE id = ? AND state != 'stopping'", arguments: [id])
        }
    }

    /// After a recovery: an upload that was not finished on the other Mac does not go on by itself. Each link waits, with
    /// this sentence, until the user updates it or stops it. A link that was being stopped goes on: people could open it.
    /// Returns how many wait.
    ///
    /// The other Mac could finish an upload after this catalog was copied. So nobody knows whether people can open these. And
    /// what stopped the other Mac says nothing about this one.
    @discardableResult
    public func holdUnfinishedShares(_ problem: String) throws -> Int {
        try database.write { db in
            try db.execute(sql: """
                UPDATE share SET listMark = 'maybe'
                WHERE state IN ('working', 'held') AND published IS NULL AND listMark IS NOT 'kept'
                """)
            try db.execute(sql: "DELETE FROM shareEncode")
            try db.execute(sql: "UPDATE share SET state = 'held', problem = ? WHERE state = 'working'", arguments: [problem])
            return db.changesCount
        }
    }

    /// This catalog takes the place of `local` ("Use this Mac again"). What it says about a link counts. But the links that it
    /// does not have stay: people can have them, and the only keys to stop them are in `local`. Nobody knows what the storage has
    /// of them by now, so each waits for the user, with the sentence `problem`. A link that was being stopped on this Mac goes on
    /// with that, also when it is ready in this catalog.
    ///
    /// The user can also have stopped such a link on the other Mac. Files of it were in the storage, so `ListMark.kept` says that
    /// the storage knows the answer.
    ///
    /// The photos have other ids here, and `contentHash` says which is which. A file of a photo that is not here gets the id 0,
    /// which no photo has: it leaves the link like the file of a deleted photo.
    public func keepShares(of local: Catalog, problem: String) throws {
        let mine = try local.database.read { db in
            (shares: try ShareRecord.fetchAll(db),
             items: Dictionary(grouping: try ShareItemRecord.fetchAll(db), by: \.shareID),
             files: Dictionary(grouping: try ShareFileRecord.fetchAll(db), by: \.shareID),
             photos: try Row.fetchAll(db, sql: """
                SELECT id, contentHash FROM asset
                WHERE id IN (SELECT assetID FROM shareItem UNION SELECT assetID FROM shareFile)
                """).reduce(into: [Int64: String]()) { $0[$1["id"]] = $1["contentHash"] },
             albums: try Row.fetchAll(db, sql: "SELECT id, name FROM collection")
                .reduce(into: [Int64: String]()) { $0[$1["id"]] = $1["name"] })
        }
        guard !mine.shares.isEmpty else { return }
        try database.write { db in
            var ids: [Int64: Int64] = [:]
            for (id, hash) in mine.photos {
                ids[id] = try Int64.fetchOne(db, sql: "SELECT id FROM asset WHERE contentHash = ?", arguments: [hash])
            }
            for var share in mine.shares {
                if let known = try ShareRecord.fetchOne(db, key: share.id) {
                    if share.state == .stopping {
                        try db.execute(sql: "UPDATE share SET state = 'stopping', problem = NULL WHERE id = ?", arguments: [share.id])
                    }
                    // No word may say that nobody can open it when this Mac knows more.
                    if share.isOpen || share.mayBeOpen, !known.isOpen, !known.mayBeOpen {
                        try db.execute(sql: "UPDATE share SET listMark = 'maybe' WHERE id = ?", arguments: [share.id])
                    }
                    continue
                }
                share.collectionID = try share.collectionID.flatMap { mine.albums[$0] }.flatMap { name in
                    // An album has one link.
                    try Int64.fetchOne(db, sql: """
                        SELECT id FROM collection WHERE name = ? AND id NOT IN (SELECT collectionID FROM share WHERE collectionID IS NOT NULL)
                        """, arguments: [name])
                }
                let isStopping = share.state == .stopping
                (share.state, share.problem) = isStopping ? (.stopping, nil) : (.held, problem)
                // The list names photos by their ids in `local`.
                let wasThere = share.isOpen || share.listMark == .kept || (mine.files[share.id] ?? []).contains(where: \.isStored)
                (share.published, share.listMark) = (nil, wasThere && !isStopping ? .kept : .maybe)
                try share.insert(db)
                for var item in mine.items[share.id] ?? [] {
                    guard let id = ids[item.assetID] else { continue }
                    item.assetID = id
                    try item.insert(db)
                }
                for var file in mine.files[share.id] ?? [] {
                    file.assetID = ids[file.assetID] ?? 0
                    try file.insert(db)
                }
            }
        }
    }

    // MARK: Work

    public func setShareProblem(id: String, _ problem: String?) throws {
        try database.write { db in
            try db.execute(sql: "UPDATE share SET problem = ? WHERE id = ?", arguments: [problem, id])
        }
    }

    public func setShareItemLeftOut(shareID: String, assetID: Int64, _ reason: ShareItemRecord.LeftOut) throws {
        try database.write { db in
            try db.execute(
                sql: "UPDATE shareItem SET leftOut = ? WHERE shareID = ? AND assetID = ?",
                arguments: [reason.rawValue, shareID, assetID])
        }
    }

    /// The link gets a newer edit than the one that was asked for.
    public func setShareItemSource(shareID: String, assetID: Int64, _ source: String) throws {
        try database.write { db in
            try db.execute(
                sql: "UPDATE shareItem SET source = ? WHERE shareID = ? AND assetID = ?", arguments: [source, shareID, assetID])
        }
    }

    /// A photo or video with its edits; nil when it is not in the library.
    public func albumItem(assetID: Int64) throws -> AlbumItem? {
        try database.read { db in
            guard let asset = try Asset.fetchOne(db, key: assetID), asset.deletedAt == nil else { return nil }
            let recipe = try String.fetchOne(db, sql: "SELECT recipe FROM edit WHERE assetID = ?", arguments: [assetID])
            return AlbumItem(asset: asset, recipe: recipe)
        }
    }

    /// Before the file goes up: whatever happens, a stop knows its name.
    public func insertShareFile(_ file: ShareFileRecord) throws {
        try database.write { db in try file.insert(db) }
    }

    public func markShareFileStored(id: String) throws {
        try database.write { db in
            try db.execute(sql: "UPDATE shareFile SET isStored = 1 WHERE id = ?", arguments: [id])
        }
    }

    /// One list of the storage did not show them. The rows stay, so that their names are deleted before they are forgotten.
    public func markShareFilesLost(ids: [String]) throws {
        try database.write { db in
            for id in ids { try db.execute(sql: "UPDATE shareFile SET isStored = 0 WHERE id = ?", arguments: [id]) }
        }
    }

    public func deleteShareFiles(ids: [String]) throws {
        _ = try database.write { db in try ShareFileRecord.deleteAll(db, keys: ids) }
    }

    /// Visitors see this list now.
    public func setSharePublished(id: String, _ list: Data) throws {
        try database.write { db in
            try db.execute(sql: "UPDATE share SET published = ?, listMark = NULL WHERE id = ?", arguments: [list, id])
        }
    }

    /// Before the first list goes up, and after somebody looked whether it is there (nil: it is not).
    public func setShareListMark(id: String, _ mark: ShareRecord.ListMark?) throws {
        try database.write { db in
            try db.execute(sql: "UPDATE share SET listMark = ? WHERE id = ?", arguments: [mark?.rawValue, id])
        }
    }

    /// The work for this request is done. False when a newer request came in meanwhile.
    public func finishShare(id: String, revision: Int) throws -> Bool {
        try database.write { db in
            try db.execute(sql: """
                UPDATE share SET state = 'ready', problem = NULL WHERE id = ? AND revision = ? AND state = 'working'
                """, arguments: [id, revision])
            return db.changesCount > 0
        }
    }

    /// The storage has nothing of it any more.
    public func deleteShare(id: String) throws {
        _ = try database.write { db in try ShareRecord.deleteOne(db, key: id) }
    }

    /// A new address for the links in this place ("Public address" in the settings).
    public func setSharePublicAddress(_ address: String, endpoint: String, bucket: String) throws {
        try database.write { db in
            try db.execute(
                sql: "UPDATE share SET publicAddress = ? WHERE endpoint = ? AND bucket = ?",
                arguments: [address, endpoint, bucket])
        }
    }

    // MARK: Videos that stopped this Mac

    /// How often Album or the Mac stopped in the middle of the encode of this video for a link. It counts for every link: the
    /// same video would stop the Mac there too.
    public func shareEncodeInterruptions(assetID: Int64) throws -> Int {
        try database.read { db in
            try Int.fetchOne(db, sql: "SELECT interruptions FROM shareEncode WHERE assetID = ?", arguments: [assetID]) ?? 0
        }
    }

    public func setShareEncodeInterruptions(assetID: Int64, _ count: Int) throws {
        try database.write { db in
            try db.execute(sql: "DELETE FROM shareEncode WHERE assetID = ?", arguments: [assetID])
            guard count > 0 else { return }
            try db.execute(
                sql: "INSERT INTO shareEncode (assetID, interruptions) SELECT id, ? FROM asset WHERE id = ?",
                arguments: [count, assetID])
        }
    }

    /// "Try again": the link gets these videos after all. Each of them has one more try, so the next stop of the Mac is the
    /// last one. False when there is nothing to try.
    public func retryInterruptedShareVideos(id: String) throws -> Bool {
        try database.write { db in
            try db.execute(sql: """
                UPDATE share SET state = 'working', revision = revision + 1, problem = NULL
                WHERE id = ? AND state IN ('working', 'ready')
                  AND id IN (SELECT shareID FROM shareItem WHERE leftOut = 'interrupted')
                """, arguments: [id])
            guard db.changesCount > 0 else { return false }
            try db.execute(sql: """
                UPDATE shareEncode SET interruptions = 1
                WHERE assetID IN (SELECT assetID FROM shareItem WHERE shareID = ? AND leftOut = 'interrupted')
                """, arguments: [id])
            try db.execute(
                sql: "UPDATE shareItem SET leftOut = NULL WHERE shareID = ? AND leftOut = 'interrupted'", arguments: [id])
            return true
        }
    }

    // MARK: Deleted photos

    /// The photos that have to leave a link now, by share: those in Recently Deleted (or already purged), and those that the last
    /// "Update link" is not for any more. The catalog itself is the record of this work: nothing has to remember it after a crash.
    public func deletedAssetsInShares() throws -> [String: Set<Int64>] {
        try database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT shareID, assetID FROM (
                    SELECT shareID, assetID FROM shareItem UNION SELECT shareID, assetID FROM shareFile
                ) AS shared WHERE (
                    assetID NOT IN (SELECT id FROM asset WHERE deletedAt IS NULL)
                    OR NOT EXISTS (
                        SELECT 1 FROM shareItem WHERE shareItem.shareID = shared.shareID AND shareItem.assetID = shared.assetID)
                ) AND shareID NOT IN (SELECT id FROM share WHERE state = 'stopping')
                """
            ).reduce(into: [:]) { $0[$1["shareID"], default: []].insert($1["assetID"]) }
        }
    }

    /// Forgets photos that left a link: its list has none of them, and the storage none of their files. An "Update link" after
    /// `revision` can want such a photo again: then only its old files are forgotten.
    public func forgetSharedAssets(shareID: String, assetIDs: Set<Int64>, revision: Int) throws {
        try database.write { db in
            for id in assetIDs {
                try Self.forgetItem(db, shareID: shareID, assetID: id, revision: revision)
                try db.execute(sql: "DELETE FROM shareFile WHERE shareID = ? AND assetID = ?", arguments: [shareID, id])
            }
        }
    }

    /// The storage has no file of these photos any more, but the list of the link still names them. The rows of the files stay until
    /// the list follows, so the photos stay in `deletedAssetsInShares`, also when the user restores one meanwhile.
    public func markSharedAssetsGone(shareID: String, assetIDs: Set<Int64>, revision: Int) throws {
        try database.write { db in
            for id in assetIDs {
                try db.execute(sql: "UPDATE shareFile SET isStored = 0 WHERE shareID = ? AND assetID = ?", arguments: [shareID, id])
                try Self.forgetItem(db, shareID: shareID, assetID: id, revision: revision)
            }
        }
    }

    private static func forgetItem(_ db: Database, shareID: String, assetID: Int64, revision: Int) throws {
        try db.execute(sql: """
            DELETE FROM shareItem WHERE shareID = ? AND assetID = ? AND (
                shareID IN (SELECT id FROM share WHERE revision = ?)
                OR assetID NOT IN (SELECT id FROM asset WHERE deletedAt IS NULL))
            """, arguments: [shareID, assetID, revision])
    }

    // MARK: For the app

    /// A link with the photos of its album now and the photos it was made for, read at one moment.
    public struct ShareOverview: Sendable {
        public var share: ShareRecord
        /// The name of the album now; nil when it is gone.
        public var collection: String?
        public var album: [AlbumItem]
        /// Without the photos in Recently Deleted: they are on their way out, and no change that the user has to send.
        public var items: [(record: ShareItemRecord, kind: MediaKind, name: String)]
        public var files: [ShareFileRecord]
    }

    public func shareOverviews() throws -> [ShareOverview] {
        try database.read { db in
            try ShareRecord.order(Column("createdAt"), Column("id")).fetchAll(db).map { share in
                let name = try share.collectionID.flatMap {
                    try String.fetchOne(db, sql: "SELECT name FROM collection WHERE id = ?", arguments: [$0])
                }
                let items = try Row.fetchAll(db, sql: """
                    SELECT shareItem.*, asset.kind, asset.originalName FROM shareItem JOIN asset ON asset.id = shareItem.assetID
                    WHERE shareID = ? AND asset.deletedAt IS NULL ORDER BY position
                    """, arguments: [share.id]
                ).map { row in
                    (record: try ShareItemRecord(row: row), kind: MediaKind(rawValue: row["kind"]) ?? .photo,
                     name: row["originalName"] as String)
                }
                return ShareOverview(
                    share: share, collection: name,
                    album: try name == nil ? [] : Self.albumItems(db, collectionID: share.collectionID ?? 0), items: items,
                    files: try ShareFileRecord.filter(Column("shareID") == share.id).fetchAll(db))
            }
        }
    }
}
