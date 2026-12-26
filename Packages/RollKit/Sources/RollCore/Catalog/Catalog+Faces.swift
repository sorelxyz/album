import CoreGraphics
import Foundation
import GRDB

/// A face to save for an asset. `personID` nil makes a new unnamed person, unless `startsPerson` is
/// false: then the face is saved without a person.
public struct NewFace: Sendable, Hashable {
    /// Normalized to the image, origin bottom-left.
    public var rect: CGRect
    public var quality: Float
    public var embedding: [Float]
    public var personID: Int64?
    public var startsPerson: Bool

    public init(rect: CGRect, quality: Float, embedding: [Float], personID: Int64?, startsPerson: Bool = true) {
        self.rect = rect
        self.quality = quality
        self.embedding = embedding
        self.personID = personID
        self.startsPerson = startsPerson
    }
}

/// A face row of the catalog.
public struct StoredFace: Sendable, Hashable {
    public var id: Int64
    public var assetID: Int64
    public var personID: Int64?
    public var rect: CGRect
    public var quality: Float
    public var embedding: [Float]
    public var captureDate: Date
}

extension Catalog {
    /// People with fewer faces than this are not listed (`people()`).
    public static let minimumFacesToShow = 3

    // MARK: - Scanning

    /// Photos whose faces were not looked for yet, oldest capture first, without `excluding`. Photos in
    /// Recently Deleted are not scanned, and AI edits never: they have the people of their original. A photo whose
    /// original a recovery has not brought back yet waits: a scan without a picture would count as "no faces".
    public func assetsNeedingFaceScan(limit: Int, excluding: Set<Int64> = []) throws -> [Asset] {
        let skipped = excluding.sorted()
        let notIn = skipped.isEmpty
            ? "" : "AND id NOT IN (\(Array(repeating: "?", count: skipped.count).joined(separator: ", ")))"
        return try database.read { db in
            var arguments: StatementArguments = [MediaKind.photo.rawValue]
            arguments += StatementArguments(skipped)
            arguments += [limit]
            return try Asset.fetchAll(db, sql: """
                SELECT * FROM asset WHERE kind = ? AND facesScannedAt IS NULL AND deletedAt IS NULL AND aiPrompt IS NULL \(notIn)
                  AND \(Self.notWaitingForRecoverySQL)
                ORDER BY captureDate, id LIMIT ?
                """, arguments: arguments)
        }
    }

    /// Unnamed people that are not hidden: the only people the scan may merge into somebody by itself.
    public func unnamedShownPersonIDs() throws -> Set<Int64> {
        try database.read { db in
            Set(try Int64.fetchAll(db, sql: "SELECT id FROM person WHERE name IS NULL AND hidden = 0"))
        }
    }

    /// The people that the user ignores. New faces of them join them, so they do not come back for naming.
    public func hiddenPersonIDs() throws -> Set<Int64> {
        try database.read { db in Set(try Int64.fetchAll(db, sql: "SELECT id FROM person WHERE hidden = 1")) }
    }

    /// Photos scanned for faces, and all photos (photos in Recently Deleted and AI edits are not counted: they are not
    /// scanned).
    public func faceScanCounts() throws -> (done: Int, total: Int) {
        try database.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT COUNT(*) AS total, COUNT(facesScannedAt) AS done FROM asset
                WHERE kind = ? AND deletedAt IS NULL AND aiPrompt IS NULL
                """, arguments: [MediaKind.photo.rawValue])
            return (row?["done"] ?? 0, row?["total"] ?? 0)
        }
    }

    /// Replaces the faces of an asset with `faces` and marks it scanned, in one transaction, so a
    /// scan that stops half way leaves no part of an asset behind. A `personID` that no longer exists
    /// gets a new person. Each person's cover is their face with the highest quality.
    @discardableResult
    public func saveFaces(assetID: Int64, faces: [NewFace], scannedAt: Date) throws -> [StoredFace] {
        try database.write { db in
            guard let captureDate = try Date.fetchOne(
                db, sql: "SELECT captureDate FROM asset WHERE id = ?", arguments: [assetID])
            else { throw CatalogError.notFound("asset \(assetID)") }
            let previousPeople = try Int64.fetchAll(db, sql: """
                SELECT DISTINCT personID FROM face WHERE assetID = ? AND personID IS NOT NULL
                """, arguments: [assetID])
            try db.execute(sql: "DELETE FROM face WHERE assetID = ?", arguments: [assetID])

            var stored: [StoredFace] = []
            for face in faces {
                var personID = face.personID
                if let id = personID, try !Self.personExists(db, id) { personID = nil }
                if personID == nil, face.startsPerson {
                    try db.execute(sql: "INSERT INTO person (name, createdAt) VALUES (NULL, ?)", arguments: [scannedAt])
                    personID = db.lastInsertedRowID
                }
                try db.execute(sql: """
                    INSERT INTO face (assetID, personID, x, y, w, h, quality, embedding, captureDate, createdAt)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [
                        assetID, personID, Double(face.rect.minX), Double(face.rect.minY), Double(face.rect.width),
                        Double(face.rect.height), Double(face.quality), Self.encode(face.embedding), captureDate, scannedAt,
                    ])
                let faceID = db.lastInsertedRowID
                try db.execute(sql: """
                    UPDATE person SET coverFaceID = :face
                    WHERE id = :person AND (coverFaceID IS NULL
                        OR COALESCE((SELECT quality FROM face WHERE id = person.coverFaceID), -1) < :quality)
                    """, arguments: ["face": faceID, "person": personID, "quality": Double(face.quality)])
                stored.append(StoredFace(
                    id: faceID, assetID: assetID, personID: personID, rect: face.rect, quality: face.quality,
                    embedding: face.embedding, captureDate: captureDate))
            }
            try db.execute(sql: "UPDATE asset SET facesScannedAt = ? WHERE id = ?", arguments: [scannedAt, assetID])
            // An unnamed person whose only faces were in this asset is gone with them.
            for id in previousPeople {
                try db.execute(sql: """
                    DELETE FROM person WHERE id = ? AND name IS NULL
                      AND NOT EXISTS (SELECT 1 FROM face WHERE personID = person.id)
                    """, arguments: [id])
            }
            try Self.syncAssetPeople(db, assetIDs: [assetID])
            return stored
        }
    }

    // MARK: - Reading faces

    public func faceCount() throws -> Int {
        try database.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM face") ?? 0 }
    }

    public func face(id: Int64) throws -> StoredFace? {
        try database.read { db in try Self.fetchFaces(db, where: "id = ?", [id]).first }
    }

    public func faces(assetID: Int64) throws -> [StoredFace] {
        try database.read { db in try Self.fetchFaces(db, where: "assetID = ?", [assetID]) }
    }

    public func faces(personID: Int64) throws -> [StoredFace] {
        try database.read { db in try Self.fetchFaces(db, where: "personID = ?", [personID]) }
    }

    /// The cover faces (`person.coverFaceID`) of these people.
    public func coverFaceIDs(personIDs: Set<Int64>) throws -> Set<Int64> {
        guard !personIDs.isEmpty else { return [] }
        let ids = personIDs.sorted()
        let marks = Array(repeating: "?", count: ids.count).joined(separator: ", ")
        return try database.read { db in
            Set(try Int64.fetchAll(db, sql: """
                SELECT coverFaceID FROM person WHERE id IN (\(marks)) AND coverFaceID IS NOT NULL
                """, arguments: StatementArguments(ids)))
        }
    }

    /// Every face that belongs to a person (hidden people too), for matching new faces.
    public func facesWithPeople() throws -> [StoredFace] {
        try database.read { db in try Self.fetchFaces(db, where: "personID IS NOT NULL", []) }
    }

    private static func fetchFaces(_ db: Database, where condition: String, _ arguments: StatementArguments) throws -> [StoredFace] {
        try Row.fetchAll(db, sql: """
            SELECT id, assetID, personID, x, y, w, h, quality, embedding, captureDate FROM face
            WHERE \(condition) ORDER BY captureDate, id
            """, arguments: arguments).map { row in
            StoredFace(
                id: row["id"], assetID: row["assetID"], personID: row["personID"],
                rect: CGRect(x: row["x"] as Double, y: row["y"] as Double, width: row["w"] as Double, height: row["h"] as Double),
                quality: Float(row["quality"] as Double), embedding: decode(row["embedding"]), captureDate: row["captureDate"])
        }
    }

    // MARK: - People

    /// Hides a person from the People tab, the photo details and the search suggestions, or shows them again.
    public func setPersonHidden(id: Int64, hidden: Bool) throws {
        try database.write { db in
            try db.execute(sql: "UPDATE person SET hidden = ? WHERE id = ?", arguments: [hidden, id])
            if db.changesCount == 0 { throw CatalogError.notFound("person \(id)") }
        }
    }

    /// Moves the faces and photos of `ids` to `target` and removes those people. The target keeps its
    /// name; without one it takes the first name among `ids`.
    public func mergePeople(_ ids: [Int64], into target: Int64) throws {
        try database.write { db in try Self.merge(db, ids, into: target) }
    }

    /// Names a person. When another person already has the name (ignoring case), this person merges
    /// into that one, which is shown again if it was hidden. An empty name clears the name. Returns the
    /// id of the person that has the name now.
    @discardableResult
    public func renameOrMergePerson(id: Int64, name: String) throws -> Int64 {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return try database.write { db in
            guard try Self.personExists(db, id) else { throw CatalogError.notFound("person \(id)") }
            if !trimmed.isEmpty {
                let named = try Row.fetchAll(
                    db, sql: "SELECT id, name FROM person WHERE id != ? AND name IS NOT NULL ORDER BY id", arguments: [id])
                if let existing = named.first(where: { ($0["name"] as String).caseInsensitiveCompare(trimmed) == .orderedSame }) {
                    let targetID: Int64 = existing["id"]
                    try Self.merge(db, [id], into: targetID)
                    try db.execute(sql: "UPDATE person SET hidden = 0 WHERE id = ?", arguments: [targetID])
                    return targetID
                }
            }
            try db.execute(sql: "UPDATE person SET name = ? WHERE id = ?", arguments: [trimmed.isEmpty ? nil : trimmed, id])
            let assetIDs = try Int64.fetchAll(db, sql: "SELECT assetID FROM assetPerson WHERE personID = ?", arguments: [id])
            try SearchIndex.reindex(db, assetIDs: assetIDs)
            return id
        }
    }

    private static func merge(_ db: Database, _ ids: [Int64], into target: Int64) throws {
        guard try personExists(db, target) else { throw CatalogError.notFound("person \(target)") }
        let sources = Array(Set(ids.filter { $0 != target })).sorted()
        guard !sources.isEmpty else { return }
        for id in sources {
            guard try personExists(db, id) else { throw CatalogError.notFound("person \(id)") }
        }
        let marks = Array(repeating: "?", count: sources.count).joined(separator: ", ")
        let args = StatementArguments(sources)
        let assetIDs = try Int64.fetchAll(db, sql: """
            SELECT assetID FROM face WHERE personID IN (\(marks))
            UNION SELECT assetID FROM assetPerson WHERE personID IN (\(marks))
            """, arguments: args + args)
        if try String.fetchOne(db, sql: "SELECT name FROM person WHERE id = ?", arguments: [target]) == nil,
           let name = try String.fetchOne(db, sql: """
               SELECT name FROM person WHERE id IN (\(marks)) AND name IS NOT NULL ORDER BY id LIMIT 1
               """, arguments: args) {
            try db.execute(sql: "UPDATE person SET name = ? WHERE id = ?", arguments: [name, target])
        }
        try db.execute(sql: "UPDATE face SET personID = ? WHERE personID IN (\(marks))", arguments: StatementArguments([target]) + args)
        // Photos linked without faces (people made before face recognition) move too.
        try db.execute(sql: """
            INSERT OR IGNORE INTO assetPerson (assetID, personID)
            SELECT assetID, ? FROM assetPerson WHERE personID IN (\(marks))
            """, arguments: StatementArguments([target]) + args)
        try db.execute(sql: "DELETE FROM person WHERE id IN (\(marks))", arguments: args)
        // The target's own photos too: its name may be new, and their search text holds it.
        let targetAssets = try Int64.fetchAll(db, sql: "SELECT assetID FROM assetPerson WHERE personID = ?", arguments: [target])
        try db.execute(sql: """
            UPDATE person SET coverFaceID = (
                SELECT id FROM face WHERE personID = person.id ORDER BY quality DESC, id LIMIT 1)
            WHERE id = ?
            """, arguments: [target])
        try syncAssetPeople(db, assetIDs: assetIDs + targetAssets)
    }

    private static func personExists(_ db: Database, _ id: Int64) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM person WHERE id = ?)", arguments: [id]) ?? false
    }

    /// Makes `assetPerson` match the `face` table for these assets (one row per asset and person),
    /// and updates their search text. Rows of people without any face (made before face
    /// recognition) are kept. An AI edit has no faces: it gets the people of its original.
    static func syncAssetPeople(_ db: Database, assetIDs: [Int64]) throws {
        let ids = Array(Set(assetIDs)).sorted()
        guard !ids.isEmpty else { return }
        let marks = Array(repeating: "?", count: ids.count).joined(separator: ", ")
        let args = StatementArguments(ids)
        try db.execute(sql: """
            DELETE FROM assetPerson WHERE assetID IN (\(marks))
              AND assetID NOT IN (SELECT id FROM asset WHERE aiPrompt IS NOT NULL)
              AND EXISTS (SELECT 1 FROM face f WHERE f.personID = assetPerson.personID)
              AND NOT EXISTS (
                  SELECT 1 FROM face f WHERE f.personID = assetPerson.personID AND f.assetID = assetPerson.assetID)
            """, arguments: args)
        try db.execute(sql: """
            INSERT OR IGNORE INTO assetPerson (assetID, personID)
            SELECT DISTINCT assetID, personID FROM face WHERE assetID IN (\(marks)) AND personID IS NOT NULL
            """, arguments: args)
        let edits = try copyPeopleToAIEdits(db, of: ids)
        try SearchIndex.reindex(db, assetIDs: ids + edits)
    }

    // MARK: - Purge

    /// The local original of a purged asset is gone (in the Trash, or it was not there): clears its local path
    /// and removes what Roll made from it, in one transaction: its faces, its links to people (covers move to the
    /// person's best other face; an unnamed person with nothing left goes), its edit and its stale-thumbnail
    /// mark, its location, its place in a group (a photo that stays alone there is no group) with what the engine
    /// knows about its likeness, and its search text. Only for an asset with `purgedAt`. Returns the removed face ids (for their
    /// pictures). Its AI edits stay, with their people; an unnamed person that only they have left goes.
    @discardableResult
    public func clearPurgedAsset(assetID: Int64) throws -> [Int64] {
        try database.write { db in
            guard try Bool.fetchOne(
                db, sql: "SELECT purgedAt IS NOT NULL FROM asset WHERE id = ?", arguments: [assetID]) == true
            else { return [] }
            try db.execute(
                sql: "UPDATE asset SET localPath = NULL, localVerified = 0, place = NULL WHERE id = ?", arguments: [assetID])
            let faceIDs = try Int64.fetchAll(db, sql: "SELECT id FROM face WHERE assetID = ?", arguments: [assetID])
            let people = try Int64.fetchAll(db, sql: """
                SELECT personID FROM face WHERE assetID = ? AND personID IS NOT NULL
                UNION SELECT personID FROM assetPerson WHERE assetID = ?
                """, arguments: [assetID, assetID])
            try db.execute(sql: "DELETE FROM face WHERE assetID = ?", arguments: [assetID])
            try db.execute(sql: "DELETE FROM assetPerson WHERE assetID = ?", arguments: [assetID])
            try db.execute(sql: "DELETE FROM edit WHERE assetID = ?", arguments: [assetID])
            try db.execute(sql: "DELETE FROM editThumbnailStale WHERE assetID = ?", arguments: [assetID])
            try db.execute(sql: "DELETE FROM assetLikeness WHERE assetID = ?", arguments: [assetID])
            try db.execute(sql: "DELETE FROM assetGroup WHERE assetID = ?", arguments: [assetID])
            for person in people {
                try db.execute(sql: """
                    UPDATE person SET coverFaceID = (
                        SELECT id FROM face WHERE personID = person.id ORDER BY quality DESC, id LIMIT 1)
                    WHERE id = ?
                    """, arguments: [person])
                try db.execute(sql: """
                    DELETE FROM person WHERE id = ? AND name IS NULL
                      AND NOT EXISTS (SELECT 1 FROM face WHERE personID = person.id)
                      AND NOT EXISTS (
                          SELECT 1 FROM assetPerson ap JOIN asset a ON a.id = ap.assetID
                          WHERE ap.personID = person.id AND a.aiPrompt IS NULL)
                    """, arguments: [person])
            }
            try SearchIndex.reindex(db, assetIDs: [assetID])
            return faceIDs
        }
    }

    // MARK: - Embeddings

    /// Float32 values, little-endian.
    static func encode(_ embedding: [Float]) -> Data {
        var data = Data(capacity: embedding.count * 4)
        for value in embedding {
            withUnsafeBytes(of: value.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    static func decode(_ data: Data) -> [Float] {
        let bytes = [UInt8](data)
        return stride(from: 0, to: bytes.count - 3, by: 4).map { i in
            Float(bitPattern: UInt32(bytes[i]) | UInt32(bytes[i + 1]) << 8 | UInt32(bytes[i + 2]) << 16 | UInt32(bytes[i + 3]) << 24)
        }
    }
}
