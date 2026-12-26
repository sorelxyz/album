import Darwin
import Foundation
import GRDB
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import Security
import Synchronization
import XCTest

// The rehearsal of an update on a copy of a library: what an update may do, the checks that nothing real is touched, the two
// places that only play a backup, and the clone that the engine gets. `UpgradeRehearsalTests` runs it, and
// `scripts/rehearse-update.sh` says how a person makes the copy.
//
// A library is private. So every message here has counts and the names of tables and columns, and never a value.

// MARK: - What an update may do

/// A change of an old row that is right. `when` is SQL about the old row `o` and the new row `n`.
struct AllowedChange: Sendable {
    let table: String
    let column: String
    let when: String
    let reason: String
}

/// A new row in an old table that is right. `when` is SQL about the new row `n`.
struct AllowedRow: Sendable {
    let table: String
    let when: String
    let reason: String
}

/// A table that an update makes. `most` is SQL for the number of rows that an update may give it. `columns` has SQL about the
/// value of each column in each of these rows (`n`): one that has no line is reported, so that nobody forgets to look at it.
struct NewTable: Sendable {
    let name: String
    var most = "0"
    var columns: [String: String] = [:]
    let reason: String
}

/// A column that an update adds to an old table, and SQL about what each row `n` may have in it.
struct NewColumn: Sendable {
    let table: String
    let column: String
    let when: String
    let reason: String
}

/// What happened since the update. The conditions of the rules read it as `facts`, a table with one row, next to both catalogs
/// (`old.asset`, `new.asset`).
struct UpdateFacts: Sendable {
    /// The days that have begun.
    var days = 1
    /// How often Album was killed.
    var kills = 0
    /// Small copies that can be half made: one for each kill, and one in a copy of the library data, which is made meanwhile.
    var halfMade = 0
    /// In a copy of the library data that was made while a half made small copy was made again: it says "interrupted" a second time.
    var madeAgain = false
    var since = Date.distantPast
    var until = Date.distantFuture
}

/// A new index is right on a new table. A new trigger or a new view has no rule, because there is none.
struct UpdateRules: Sendable {
    var changes: [AllowedChange] = []
    var rows: [AllowedRow] = []
    var tables: [NewTable] = []
    var columns: [NewColumn] = []
}

/// Everything that an update from Album 2 may do to a library, in one place. Whatever is not here is harm, also a new table or
/// a new column that nobody wrote a line for.
enum AllowedInAnUpdate {
    static let rules = UpdateRules(changes: changes, rows: newJobs + otherRows, tables: tables, columns: columns)

    /// The migrations alone: no row but their own.
    static let onlyMigrated = UpdateRules(
        rows: otherRows, tables: tables.map { NewTable(name: $0.name, reason: "Nothing worked with it yet.") }, columns: columns)

    private static let changes = [
        AllowedChange(
            table: "asset", column: "aiHeld", when: "o.aiHeld = 1 AND n.aiHeld = 0 AND o.deletedAt IS NULL",
            reason: "An AI edit waits for its first backup while the editor that made it is open. No editor outlives the app, so "
                + "each start ends the wait. Album 2 does the same."),
        AllowedChange(
            table: "sqlite_sequence", column: "seq",
            when: "o.name = 'uploadJob' AND n.seq > o.seq AND n.seq = (SELECT MAX(id) FROM new.uploadJob)",
            reason: "SQLite counts the rows of `uploadJob` here, and the new objects have rows. No row came and went."),
    ]

    private static let otherRows = [
        AllowedRow(
            table: "grdb_migrations", when: "n.identifier IN (\(Migrations.migrator.migrations.map { "'\($0)'" }.joined(separator: ", ")))",
            reason: "The steps that this version has in its code. What each of them may do: `CatalogComparison.problemsOfTheSteps`."),
        // No line for `sqlite_sequence`: SQLite writes one with the first row of a table that numbers its rows by itself. The
        // only new table that does so is `keyRemoval`, and it gets no row.
    ]

    /// How many rows like `n` a place has got since the update.
    private static let newOnesOfItsKind = """
        (SELECT COUNT(*) FROM new.uploadJob m WHERE m.role = n.role AND m.destinationID = n.destinationID
           AND m.id NOT IN (SELECT id FROM old.uploadJob))
        """
    /// `n` is the only row of its photo with this role at this place.
    private static let isOnlyOne = """
        (SELECT COUNT(*) FROM new.uploadJob m WHERE m.assetID = n.assetID AND m.role = n.role
           AND m.destinationID = n.destinationID) = 1
        """

    /// Four random characters in a name.
    private static let suffix = "[0-9a-z][0-9a-z][0-9a-z][0-9a-z]"
    private static let digits = String(repeating: "[0-9]", count: 6)

    /// The names of the original and the details file of photo `a`: the folder of its month, where it was taken, and its ID.
    private static func name(_ ending: String) -> String {
        """
        strftime('%Y/%m', a.captureDate, CASE WHEN a.timeZoneOffsetSeconds IS NULL THEN 'localtime'
                 ELSE a.timeZoneOffsetSeconds || ' seconds' END) || '/' || a.remoteID || '\(ending)'
        """
    }

    /// The objects that may be sent: `RehearsalPlace` counts each upload that has no such row as harm.
    static let newJobs = [
        AllowedRow(
            table: "uploadJob",
            when: """
                n.role = 'library' AND n.assetID IS NULL AND n.remoteKey GLOB 'library/000001-\(suffix).json.age'
                AND \(newOnesOfItsKind) = 1
                """,
            reason: "The library information says which library this is, and which Mac is active: one in each place."),
        AllowedRow(
            table: "uploadJob",
            when: """
                n.role = 'key' AND n.assetID IS NULL AND n.remoteKey GLOB 'keys/recovery-daily-\(suffix)\(suffix).age'
                AND \(newOnesOfItsKind) = 1
                """,
            reason: "The daily key for the paper key: the paper key alone then opens the backup. One in each place, and the first: "
                + "a number in the name says that another file had the name already."),
        AllowedRow(
            table: "uploadJob",
            when: """
                n.role = 'snapshot' AND n.assetID IS NULL AND n.remoteKey GLOB 'catalog/roll-\(digits)[0-9][0-9]-\(digits)-\(suffix).sqlite.age'
                AND \(newOnesOfItsKind) <= (SELECT days + kills FROM facts)
                """,
            reason: "The daily copy of the library data, as before the update: one for each day at most."),
        AllowedRow(
            table: "uploadJob",
            when: """
                n.role = 'editing' AND \(isOnlyOne)
                AND EXISTS (SELECT 1 FROM new.asset a WHERE a.id = n.assetID AND a.kind = 'photo' AND a.deletedAt IS NULL
                              AND a.purgedAt IS NULL AND a.aiHeld = 0)
                AND EXISTS (SELECT 1 FROM new.uploadJob p WHERE p.assetID = n.assetID AND p.destinationID = n.destinationID
                              AND p.role = 'original' AND n.remoteKey = replace(p.remoteKey, '.age', '.edit.age'))
                """,
            reason: "The editing copy of a photo, under the name of its original: one for each photo and place, once."),
        AllowedRow(
            table: "uploadJob",
            when: """
                n.role IN ('original', 'sidecar') AND \(isOnlyOne)
                AND EXISTS (SELECT 1 FROM old.asset a WHERE a.id = n.assetID AND a.aiHeld = 1 AND a.deletedAt IS NULL
                              AND n.remoteKey = CASE n.role WHEN 'original' THEN \(name(".age")) ELSE \(name(".json.age")) END)
                AND NOT EXISTS (SELECT 1 FROM old.uploadJob p WHERE p.assetID = n.assetID)
                """,
            reason: "The first backup of an AI edit whose wait ended (`aiHeld`): one original and one details file for each place, "
                + "in the folder of its month and with its ID."),
    ]

    /// Not before the update and not in the future.
    private static func isSince(_ column: String) -> String { "n.\(column) BETWEEN (SELECT since FROM facts) AND (SELECT until FROM facts)" }
    private static func isUUID(_ column: String) -> String {
        "length(n.\(column)) = 36 AND n.\(column) NOT GLOB '*[^0-9a-f-]*'"
    }

    /// The newest removal in a place that the backup of Album 2 knows. The rows are in the order of the purges, and a copy of the
    /// library data has its time in its name: `catalog/roll-20261224-213934-…`.
    private static let knownRemoval = """
        WITH newest(at) AS (
            SELECT substr(name, 1, 4) || '-' || substr(name, 5, 2) || '-' || substr(name, 7, 2) || ' ' || substr(name, 10, 2) || ':'
                   || substr(name, 12, 2) || ':' || substr(name, 14, 2)
            FROM (SELECT substr(MAX(remoteKey), 14) AS name FROM old.uploadJob WHERE role = 'snapshot' AND status = 'verified'))
        SELECT COALESCE(MAX(d.id), 0) FROM old.remoteDeletion d, newest
        WHERE NOT EXISTS (SELECT 1 FROM old.remoteDeletion e JOIN old.asset a ON a.id = e.assetID
                          WHERE e.id <= d.id AND a.purgedAt >= newest.at) AND newest.at IS NOT NULL
        """

    private static let tables = [
        // m6-recovery
        NewTable(
            name: "libraryInfo", most: "1",
            columns: [
                "id": "n.id = 1", "libraryID": isUUID("libraryID"), "macID": "\(isUUID("macID")) AND n.macID <> n.libraryID",
                "macName": "n.macName = '\(Rehearsal.nameOfThisMac)'",
                "hardware": "length(n.hardware) = 64 AND n.hardware NOT GLOB '*[^0-9a-f]*'",
                "createdAt": isSince("createdAt"),
                // Nobody recovered it, so it has no keys of a recovery, and it takes no other Mac's place.
                "recoveredAt": "n.recoveredAt IS NULL", "dailyRecipient": "n.dailyRecipient IS NULL",
                "recoveryRecipient": "n.recoveryRecipient IS NULL", "isLoaded": "n.isLoaded = 1", "mustClaim": "n.mustClaim = 0",
                // The first information ever: this Mac took the library from no other.
                "claimName": "n.claimName IS NULL OR n.claimName GLOB '000001-\(suffix)'",
                "informationName": """
                    n.informationName IS NULL OR (n.informationName GLOB '000001-\(suffix)' AND 'library/' || n.informationName || '.json.age'
                      IN (SELECT remoteKey FROM new.uploadJob WHERE role = 'library'))
                    """,
                // Up to this one a purge may delete in the places.
                "knownDeletionID": "n.knownDeletionID = (\(knownRemoval))",
                // What a recovery saw in the places, and how the library was then. Nobody recovered this one.
                "unknownFiles": "n.unknownFiles = 0", "seenCopy": "n.seenCopy IS NULL", "seenCopyTurn": "n.seenCopyTurn IS NULL",
                "seenInformation": "n.seenInformation IS NULL", "loadedDigest": "n.loadedDigest IS NULL",
            ],
            reason: "Which library this is, and which Mac works with it."),
        NewTable(
            name: "catalogCopy", most: "(SELECT days + kills FROM facts)",
            columns: [
                // Both are written at once, so a kill leaves no row that names no object.
                "remoteKey": "n.remoteKey IN (SELECT remoteKey FROM new.uploadJob WHERE role = 'snapshot')",
                // Up to this one a purge may delete in the places as soon as the copy is there. An update removes nothing, so it is
                // still the last one of Album 2.
                "lastDeletionID": "n.lastDeletionID = (SELECT COALESCE(MAX(id), 0) FROM old.remoteDeletion)",
                "takenAt": isSince("takenAt"),
            ],
            reason: "What each daily copy of the library data knows: one row for each copy."),
        NewTable(name: "recoveryItem", reason: "Only a recovery, or a photo that nobody knew, gives work here."),
        NewTable(name: "placeCheck", reason: "Only a place that is new must be looked through first."),
        NewTable(name: "keyRemoval", reason: "Only a new passphrase makes an old key object go."),
        // m6-shares
        NewTable(name: "share", reason: "Only the user makes a link. So `listMark` (m6-share-list) has no value either."),
        NewTable(name: "shareItem", reason: "Only a link has photos."),
        NewTable(name: "shareFile", reason: "Only a link has files."),
        // m6-share-encodes
        NewTable(name: "shareEncode", reason: "Only a link has videos to make."),
        // m6-space
        NewTable(
            name: "localCopy", most: "(SELECT COUNT(*) FROM new.asset WHERE kind = 'photo')",
            columns: [
                "assetID": """
                    EXISTS (SELECT 1 FROM new.asset a WHERE a.id = n.assetID AND a.kind = 'photo' AND a.localPath IS NOT NULL
                              AND a.deletedAt IS NULL AND a.aiHeld = 0)
                    """,
                "state": """
                    n.state = 'ready' OR (n.state = 'interrupted' AND
                      (SELECT COUNT(*) FROM new.localCopy c WHERE c.state = 'interrupted') <= (SELECT halfMade FROM facts))
                    """,
                "version": "n.version = \(EditingCopy.version)", "reason": "n.reason IS NULL",
                "build": "n.build = '\(RollBuild.current.replacingOccurrences(of: "'", with: "''"))'", "attempts": "n.attempts = 0",
                "nextAttemptAt": "(n.nextAttemptAt IS NULL) = (n.state = 'ready' OR n.interruptions >= \(LocalCopies.mostInterruptions))",
                "updatedAt": isSince("updatedAt"),
                // The thumbnails are still those of the original.
                "hasOwnLook": "n.hasOwnLook = 0",
                // m6-space-copies
                "interruptions": """
                    n.interruptions = (n.state = 'interrupted')
                      OR (n.state = 'interrupted' AND n.interruptions = 2 AND (SELECT madeAgain FROM facts))
                    """,
                "byteCount": "CASE n.state WHEN 'ready' THEN n.byteCount > 0 ELSE n.byteCount IS NULL END",
            ],
            reason: "The editing copy of each photo on this Mac. No video: a small video is made only for an original that leaves."),
        NewTable(name: "leavingOriginal", reason: "No original leaves."),
        NewTable(name: "damagedOriginal", reason: "The originals are what they were."),
        // m6-space-refusals, and `isSlowPlaces` of m6-space-slow-places
        NewTable(name: "refusedRemoval", reason: "Neither macOS nor a place stopped a removal, because there was none."),
        // m7-presets
        NewTable(name: "preset", reason: "Only the user saves or imports a preset."),
        // m7-groups
        NewTable(name: "assetLikeness", reason: "The rehearsal does not look for photos that are alike (`looksForGroups`)."),
        NewTable(name: "assetGroup", reason: "And nobody made a group."),
    ]

    private static let columns = [
        NewColumn(
            table: "asset", column: "lastUsedAt", when: "n.lastUsedAt IS NULL", reason: "Nobody opened a photo since the update."),
        NewColumn(
            table: "cardFile", column: "cleanedAt", when: "n.cleanedAt IS NULL",
            reason: "Album 2 did not write down which card files it deleted, and an update cannot know it."),
    ]
}

// MARK: - The rows

/// Compares two catalogs table by table and column by column, by primary key. SQLite does the work, so a large library is no
/// problem.
enum CatalogComparison {
    /// What is different in `new` and has no rule. Empty: each old row is there with each old value, and everything new is
    /// what an update may bring.
    static func differences(
        from old: URL, to new: URL, rules: UpdateRules = UpdateRules(), facts: UpdateFacts = UpdateFacts()
    ) throws -> [String] {
        try attached(old, new, facts: facts) { db in
            let before = try tables(db, of: "old")
            return try before.flatMap { try differences(db, table: $0, rules: rules) }
                + (try tables(db, of: "new").filter { !before.contains($0) }.flatMap { try newTable(db, $0, rules: rules) })
                + definitionDifferences(db, rules: rules)
        }
    }

    /// A table, an index, a trigger or a view as `sqlite_schema` has it.
    private struct Definition: Equatable {
        let type: String
        let table: String
        let sql: String?
    }

    private static func definitions(_ db: Database, of schema: String) throws -> [String: Definition] {
        try Dictionary(uniqueKeysWithValues: Row.fetchAll(db, sql: "SELECT name, type, tbl_name, sql FROM \(schema).sqlite_schema").map {
            ($0["name"], Definition(type: $0["type"], table: $0["tbl_name"], sql: $0["sql"]))
        })
    }

    /// The indexes, the triggers, the views and the inner tables of the search index: each old one is there as it was, and each
    /// new one has a rule. A table that has other columns now was reported with them, or has a rule for them.
    private static func definitionDifferences(_ db: Database, rules: UpdateRules) throws -> [String] {
        let (before, now) = (try definitions(db, of: "old"), try definitions(db, of: "new"))
        let compared = Set(try tables(db, of: "old") + tables(db, of: "new"))
        func columns(_ table: String, _ schema: String) throws -> [String] {
            try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info(?, ?) ORDER BY cid", arguments: [table, schema])
        }
        return try before.keys.sorted().compactMap { name in
            let old = before[name]!
            guard let new = now[name] else { return compared.contains(name) ? nil : "\(old.type) \(name): gone" }
            guard new != old, try old.type != "table" || columns(name, "old") == columns(name, "new") else { return nil }
            return "\(old.type) \(name): another definition"
        } + now.keys.sorted().compactMap { name in
            guard before[name] == nil, !compared.contains(name), let new = now[name] else { return nil }
            return new.type == "index" && before[new.table] == nil ? nil : "\(new.type) \(name): new, without a rule"
        }
    }

    /// Each step of an update alone (`Migrations`), one after the other, on copies of `catalog` in `folder`. A step makes empty
    /// tables and new columns, and it changes no old row. The steps come from the code, so a new one is checked too.
    static func problemsOfTheSteps(
        from catalog: URL, in folder: URL, migrator: DatabaseMigrator = Migrations.migrator
    ) throws -> (steps: [String], problems: [String]) {
        var files = [folder.appendingPathComponent("step-\(UUID().uuidString).sqlite")]
        defer { for file in files { try? FileManager.default.removeItem(at: file) } }
        try cloneItem(catalog, to: files[0])
        let applied = try DatabaseQueue(path: files[0].path).read { try migrator.appliedIdentifiers($0) }
        let steps = migrator.migrations.filter { !applied.contains($0) }
        var problems: [String] = []
        for step in steps {
            let (old, new) = (files[files.count - 1], folder.appendingPathComponent("step-\(UUID().uuidString).sqlite"))
            files.append(new)
            try cloneItem(old, to: new)
            let queue = try DatabaseQueue(path: new.path)
            try migrator.migrate(queue, upTo: step)
            try queue.close()
            let rules = try attached(old, new) { db in
                let before = try tables(db, of: "old")
                func columns(_ table: String, _ schema: String) throws -> [String] {
                    try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info(?, ?)", arguments: [table, schema])
                }
                return UpdateRules(
                    rows: [AllowedRow(table: "grdb_migrations", when: "n.identifier = '\(step)'", reason: "The step itself.")],
                    tables: try tables(db, of: "new").filter { !before.contains($0) }.map { NewTable(name: $0, reason: "It is empty.") },
                    columns: try before.flatMap { table in
                        let old = try columns(table, "old")
                        return try columns(table, "new").filter { !old.contains($0) }.map {
                            NewColumn(table: table, column: $0, when: "1", reason: "Its values have a rule in `AllowedInAnUpdate`.")
                        }
                    })
            }
            problems += try differences(from: old, to: new, rules: rules).map { "\(step): \($0)" }
        }
        return (steps, problems)
    }

    /// The migrations, tables, indexes, triggers and views of a new and empty catalog of this version: an updated one has the same.
    static func differencesToThisVersion(_ file: URL) throws -> [String] {
        func read(_ database: any DatabaseReader) throws -> ([String: Definition], [String]) {
            try database.read { db in
                (try definitions(db, of: "main"), try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier"))
            }
        }
        let empty = try Catalog.inMemory()
        defer { try? empty.close() }
        let queue = try DatabaseQueue(path: file.path)
        defer { try? queue.close() }
        let (expected, migrations) = try read(empty.database), (now, applied) = try read(queue)
        return Set(expected.keys).union(now.keys).filter { expected[$0] != now[$0] }.sorted().map {
            "\((expected[$0] ?? now[$0])!.type) \($0): not as in an empty catalog of this version"
        } + (migrations == applied ? [] : ["the migrations are not those of this version"])
    }

    /// Opens both, for a moment: nothing that somebody writes meanwhile is seen in one table and missed in the next.
    static func attached<T>(_ old: URL, _ new: URL, facts: UpdateFacts = UpdateFacts(), _ body: (Database) throws -> T) throws -> T {
        var configuration = Configuration()
        // An engine can be writing.
        configuration.busyMode = .timeout(Catalog.busyTimeout)
        let queue = try DatabaseQueue(configuration: configuration)
        defer { try? queue.close() }
        return try queue.inDatabase { db in
            try db.execute(sql: "ATTACH DATABASE ? AS old", arguments: [old.path])
            try db.execute(sql: "ATTACH DATABASE ? AS new", arguments: [new.path])
            try db.execute(sql: "CREATE TEMP TABLE facts (days, kills, halfMade, madeAgain, since, until)")
            try db.execute(
                sql: "INSERT INTO facts VALUES (?, ?, ?, ?, ?, ?)",
                arguments: [facts.days, facts.kills, facts.halfMade, facts.madeAgain, facts.since, facts.until])
            var result: T?
            try db.inTransaction(.deferred) {
                result = try body(db)
                return .commit
            }
            return result!
        }
    }

    /// Without the inner tables of the search index (`assetSearch_data` and others): SQLite packs them as it likes. What the
    /// index says is compared through `assetSearch`.
    static func tables(_ db: Database, of schema: String) throws -> [String] {
        try String.fetchAll(db, sql: """
            SELECT name FROM pragma_table_list
            WHERE schema = ? AND type IN ('table', 'virtual') AND name NOT IN ('sqlite_schema', 'sqlite_temp_schema') ORDER BY name
            """, arguments: [schema])
    }

    private static func count(_ db: Database, _ sql: String) throws -> Int { try Int.fetchOne(db, sql: "SELECT \(sql)") ?? 0 }

    /// SQL that is true when one of the conditions is. Nothing (NULL) is no permission.
    static func any(_ conditions: [String]) -> String {
        (["0"] + conditions.map { "COALESCE((\($0)), 0)" }).joined(separator: " OR ")
    }

    private static func newTable(_ db: Database, _ table: String, rules: UpdateRules) throws -> [String] {
        let rows = try count(db, "COUNT(*) FROM new.\(quoted(table))")
        guard let rule = rules.tables.first(where: { $0.name == table }) else {
            return ["\(table): a new table without a rule, \(rows) rows"]
        }
        let most = try count(db, rule.most)
        guard !rule.columns.isEmpty else { return rows > most ? ["\(table): \(rows) rows, \(most) is the most"] : [] }
        let columns = try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info(?, 'new') ORDER BY cid", arguments: [table])
        return try (rows > most ? ["\(table): \(rows) rows, \(most) is the most"] : []) + columns.compactMap { column in
            guard let condition = rule.columns[column] else { return "\(table).\(column): a new column without a rule" }
            let wrong = try count(db, "COUNT(*) FROM new.\(quoted(table)) n WHERE NOT (\(any([condition])))")
            return wrong > 0 ? "\(table).\(column): \(wrong) rows with a value that is not right" : nil
        }
    }

    private static func differences(_ db: Database, table: String, rules: UpdateRules) throws -> [String] {
        func columns(_ schema: String, onlyKey: Bool = false) throws -> [String] {
            try String.fetchAll(
                db, sql: "SELECT name FROM pragma_table_info(?, ?) \(onlyKey ? "WHERE pk > 0 ORDER BY pk" : "ORDER BY cid")",
                arguments: [table, schema])
        }
        let (before, now) = (try columns("old"), try columns("new"))
        guard !now.isEmpty else { return ["\(table): the table is gone"] }
        let compared = before.filter(now.contains)
        var found = before.filter { !now.contains($0) }.map { "\(table).\($0): the column is gone" }
        for column in now where !before.contains(column) {
            guard let rule = rules.columns.first(where: { $0.table == table && $0.column == column }) else {
                found.append("\(table).\(column): a new column without a rule")
                continue
            }
            let wrong = try count(db, "COUNT(*) FROM new.\(quoted(table)) n WHERE NOT (\(any([rule.when])))")
            if wrong > 0 { found.append("\(table).\(column): \(wrong) rows with a value that is not right") }
        }
        var key = try columns("old", onlyKey: true)
        if key.isEmpty { key = [table == "sqlite_sequence" ? "name" : "rowid"] }
        guard key.allSatisfy({ $0 == "rowid" || now.contains($0) }) else { return found + ["\(table): the primary key is gone"] }

        let sameRow = key.map { "n.\(quoted($0)) = o.\(quoted($0))" }.joined(separator: " AND ")
        let isGone = "n.\(quoted(key[0])) IS NULL"
        // One number for each column: how many rows have another value now that no rule allows.
        let changes = compared.map { column in
            let (o, n) = ("o.\(quoted(column))", "n.\(quoted(column))")
            let allowed = any(rules.changes.filter { $0.table == table && $0.column == column }.map(\.when))
            return "COALESCE(SUM(NOT \(isGone) AND NOT ((\(o) IS \(n) COLLATE BINARY AND typeof(\(o)) = typeof(\(n))) OR \(allowed))), 0)"
        }
        let row = try Row.fetchOne(db, sql: """
            SELECT COALESCE(SUM(\(isGone)), 0), \(changes.joined(separator: ", "))
            FROM old.\(quoted(table)) o LEFT JOIN new.\(quoted(table)) n ON \(sameRow)
            """)
        guard let row else { return found }
        if row[0] as Int > 0 { found.append("\(table): \(row[0] as Int) rows gone") }
        for (index, column) in compared.enumerated() where row[index + 1] as Int > 0 {
            found.append("\(table).\(column): \(row[index + 1] as Int) rows changed")
        }
        let added = try count(db, """
            COUNT(*) FROM new.\(quoted(table)) n WHERE NOT EXISTS (SELECT 1 FROM old.\(quoted(table)) o WHERE \(sameRow))
            AND NOT (\(any(rules.rows.filter { $0.table == table }.map(\.when))))
            """)
        if added > 0 { found.append("\(table): \(added) new rows") }
        return found
    }

    private static func quoted(_ name: String) -> String { "\"\(name.replacingOccurrences(of: "\"", with: "\"\""))\"" }
}

// MARK: - Nothing real

/// The rehearsal does not go on.
struct RehearsalRefused: Error, CustomStringConvertible {
    let description: String
    init(_ reason: String) { description = "The rehearsal was refused: \(reason)" }
}

/// The engine of a rehearsal starts only when nothing leads out of the clone. These are lists of what is right: anything
/// else is refused.
enum NothingReal {
    static let server = "place.rehearsal.test"  // `.test` is never a real name on the internet.
    static let bucket = "rehearsal"
    static let keychainPrefix = "app.roll.keys.rehearsal."

    /// The folder of the rehearsal is not the library or the app folder of the installed Album, not in one of them and not
    /// around one of them. Only the names are compared: nothing there is opened.
    static func check(folder: URL) throws {
        let path = folder.resolvingSymlinksInPath().standardizedFileURL.path
        for real in [EngineConfig.defaultAppSupport, EngineConfig.defaultLibraryRoot] {
            let real = real.standardizedFileURL.path
            if path == real || path.hasPrefix(real + "/") || real.hasPrefix(path == "/" ? path : path + "/") {
                throw RehearsalRefused("this is a folder of the installed Album. Make a copy first.")
            }
        }
    }

    /// Each path in the catalog, in any text of any table, is inside the clone.
    static func check(catalog: URL, root: URL) throws {
        let queue = try DatabaseQueue(path: catalog.path)
        defer { try? queue.close() }
        try queue.read { db in
            for table in try CatalogComparison.tables(db, of: "main") {
                for column in try String.fetchAll(db, sql: "SELECT name FROM pragma_table_info(?)", arguments: [table]) {
                    let text = "\"\(column)\""
                    let outside = try Int.fetchOne(db, sql: """
                        SELECT COUNT(*) FROM "\(table)" WHERE typeof(\(text)) = 'text'
                          AND (substr(\(text), 1, 1) = '/' OR \(text) LIKE 'file:%' OR instr(\(text), :home) > 0
                               OR instr(\(text), '/Application Support/Roll/') > 0 OR instr(\(text), '/Roll Library/') > 0)
                          AND NOT (substr(\(text), 1, length(:root)) = :root AND instr(\(text) || '/', '/../') = 0)
                        """, arguments: ["home": NSHomeDirectory() + "/", "root": root.path + "/"]) ?? 0
                    if outside > 0 { throw RehearsalRefused("\(outside) paths in \(table).\(column) are not in the clone.") }
                }
            }
        }
    }

    /// The places are the two that only play a backup, the folders are in the clone, and the keychain is one of a test.
    static func check(config: EngineConfig, keychain: String, root: URL) throws {
        guard keychain.hasPrefix(keychainPrefix) else { throw RehearsalRefused("the keychain service is not one of a rehearsal.") }
        for folder in [config.appSupport, config.libraryRoot] where !folder.standardizedFileURL.path.hasPrefix(root.standardizedFileURL.path + "/") {
            throw RehearsalRefused("a folder in the settings is not in the clone.")
        }
        guard config.shareStorage == nil else { throw RehearsalRefused("the settings name a storage for shared albums.") }
        for place in config.destinations {
            let isPlayed = switch place.kind {
            case .sftp: place.host == server
            case .s3: place.endpoint.flatMap(URL.init(string:))?.host() == server && place.bucket == bucket
            case .local: false
            }
            guard isPlayed else { throw RehearsalRefused("the settings name a place that is not one of a rehearsal.") }
        }
    }
}

// MARK: - The folder that somebody made

/// A copy of a library from before the update: `library/` (the originals), `catalog.sqlite` (the library data) and
/// `originals.sha256` (`<sha256>  <path in library/>`), and with it `engine-state.json` when somebody copied that too. The
/// rehearsal only reads it.
struct RehearsalFolder {
    let root: URL
    var library: URL { root.appendingPathComponent("library", isDirectory: true) }
    var catalog: URL { root.appendingPathComponent("catalog.sqlite", isDirectory: false) }
    var checksums: URL { root.appendingPathComponent("originals.sha256", isDirectory: false) }
    var state: URL { root.appendingPathComponent("engine-state.json", isDirectory: false) }

    /// SQLite keeps the last changes next to the file until it writes them into it. A clone of the file alone has not all of
    /// the library.
    func checkIsWhole() throws {
        for ending in ["-wal", "-journal"] {
            let size = try? FileManager.default.attributesOfItem(atPath: catalog.path + ending)[.size] as? Int
            if size ?? 0 > 0 {
                throw RehearsalRefused("catalog.sqlite\(ending) has changes that are not in catalog.sqlite. Make the copy with .backup.")
            }
        }
    }

    /// The one that `ROLL_REHEARSAL` names.
    static func given() throws -> RehearsalFolder {
        guard let path = ProcessInfo.processInfo.environment["ROLL_REHEARSAL"], !path.isEmpty else {
            throw XCTSkip("ROLL_REHEARSAL names no copy of a library; see scripts/rehearse-update.sh")
        }
        return RehearsalFolder(root: URL(fileURLWithPath: path, isDirectory: true))
    }

    /// `Tests/OldCatalogs/m5-library` as such a folder, with an AI edit whose editor is still open. Without that edit it is what
    /// Album 2 left there, and nothing changed since its last copy of the library data.
    static func small(_ test: XCTestCase, hasWaitingEdit: Bool = true) throws -> RehearsalFolder {
        let files = FileManager.default
        let name = "rehearsal-folder-\(UUID().uuidString)"
        let folder = RehearsalFolder(root: files.temporaryDirectory.appendingPathComponent(name, isDirectory: true))
        try files.createDirectory(at: folder.root, withIntermediateDirectories: true)
        test.addTeardownBlock { try? FileManager.default.removeItem(at: folder.root) }
        try files.copyItem(at: OldLibrary.source.appendingPathComponent("Library"), to: folder.library)
        for file in [folder.catalog, folder.state] {
            try files.copyItem(at: OldLibrary.source.appendingPathComponent(file.lastPathComponent), to: file)
        }
        if hasWaitingEdit {
            let queue = try DatabaseQueue(path: folder.catalog.path)
            try queue.write { db in
                try db.execute(sql: "UPDATE asset SET aiHeld = 1 WHERE aiPrompt IS NOT NULL")
                try db.execute(sql: "DELETE FROM uploadJob WHERE assetID IN (SELECT id FROM asset WHERE aiHeld = 1)")
            }
            try queue.close()
        }
        let lines = try regularFiles(under: folder.library).map {
            "\(try sha256Hex(of: folder.library.appendingPathComponent($0)))  \($0)\n"
        }
        try lines.joined().write(to: folder.checksums, atomically: true, encoding: .utf8)
        return folder
    }

    /// The name, size and date of each file, to see that the rehearsal changed none.
    func files() throws -> [String] {
        try regularFiles(under: root).map { name in
            let facts = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(name).path)
            return "\(name)|\(facts[.size] ?? "")|\((facts[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        }
    }
}

/// The SHA-256 of each original, as `shasum` writes them.
struct ChecksumList {
    var digests: [String: String] = [:]

    init(_ file: URL) throws {
        for line in try String(contentsOf: file, encoding: .utf8).split(whereSeparator: \.isNewline) {
            guard let match = line.wholeMatch(of: /([0-9a-f]{64}) [ *](?:\.\/)?(.+)/) else {
                throw RehearsalRefused("a line in originals.sha256 is not a checksum and a name.")
            }
            digests[String(match.2)] = String(match.1)
        }
    }

    /// What happened to the files since there were the ones in `before`. It reads each original, three at a time.
    func problems(in library: URL, before: [String]) async throws -> [String] {
        let (old, now) = (Set(before), Set(regularFiles(under: library)))
        let changed = try await withThrowingTaskGroup(of: Bool.self) { group in
            var waiting = digests.filter { now.contains($0.key) }.makeIterator()
            func startNext() {
                guard let (name, digest) = waiting.next() else { return }
                group.addTask { try sha256Uncached(of: library.appendingPathComponent(name)).0 != digest }
            }
            for _ in 0..<3 { startNext() }
            var changed = 0
            while let isChanged = try await group.next() {
                if isChanged { changed += 1 }
                startNext()
            }
            return changed
        }
        return [("added", now.subtracting(old).count), ("removed", old.subtracting(now).count), ("changed", changed)]
            .filter { $0.1 > 0 }.map { "files: \($0.1) \($0.0)" }
    }
}

// MARK: - The places

/// A backup place that is played: it has the names and sizes of the objects, not the bytes of the photos, and it writes down
/// each request. Nothing leaves this Mac. A `Destination` has no request to rename, so that cannot happen at all.
final class RehearsalPlace: Sendable {
    struct Object: Hashable, Sendable {
        var size: Int64
        var sha256: String
    }

    enum Request: Hashable, Sendable {
        case list(String), upload(String), verify(String), download(String), delete(String), connect
        /// An upload under a name that is taken: of the same bytes, or of other ones.
        case again(String), replace(String)
        /// The place did not answer, or refused an upload.
        case noAnswer, refused(String)
    }

    /// How the place behaves.
    enum Manner: Sendable {
        case answers
        /// The network, the server or the whole place is away.
        case isAway
        /// The first upload of each object fails before a byte is there.
        case refusesOnce
        /// The first upload of each object arrives, and the answer gets lost.
        case losesAnswerOnce
    }

    private struct State {
        /// What was there before the update.
        var old: [String: Object]
        var objects: [String: Object]
        var requests: [Request] = []
        var manner = Manner.answers
        /// Names that had their failure.
        var failed: Set<String> = []
        /// Called before each request reaches the place, and after each upload before its answer goes back.
        var atMoment: (@Sendable (_ key: String, _ moment: String) -> Void)?
    }

    let settings: DestinationSettings
    /// The bytes of the objects that have some: what the engine sent, and what `put` got.
    private let folder: URL
    private let state: Mutex<State>

    init(settings: DestinationSettings, old: [String: Object], folder: URL) throws {
        self.settings = settings
        self.folder = folder.appendingPathComponent("place-\(settings.id)-\(UUID().uuidString)", isDirectory: true)
        state = Mutex(State(old: old, objects: old))
        try FileManager.default.createDirectory(at: self.folder, withIntermediateDirectories: true)
    }

    /// The same place at another time: what happens to one does not happen to the other.
    init(copyOf place: RehearsalPlace) throws {
        settings = place.settings
        folder = place.folder.deletingLastPathComponent()
            .appendingPathComponent("place-\(place.settings.id)-\(UUID().uuidString)", isDirectory: true)
        let folder = self.folder
        state = Mutex(try place.state.withLock { state in
            try cloneItem(place.folder, to: folder)
            var copy = state
            copy.atMoment = nil
            return copy
        })
    }

    var old: [String: Object] { state.withLock { $0.old } }
    var requests: [Request] { state.withLock { $0.requests } }
    var objects: [String: Object] { state.withLock { $0.objects } }
    var uploads: [String] { requests.compactMap { if case .upload(let key) = $0 { key } else { nil } } }
    var lostAnAnswer: Bool { state.withLock { $0.manner == .losesAnswerOnce && !$0.failed.isEmpty } }
    var sentAgain: Int { count { if case .again = $0 { true } else { false } } }
    func file(_ key: String) -> URL { folder.appendingPathComponent(key, isDirectory: false) }
    func names(_ prefix: String) -> [String] { objects.keys.filter { $0.hasPrefix(prefix) }.sorted() }
    func behave(_ manner: Manner) { state.withLock { $0.manner = manner } }
    func atMoment(_ action: (@Sendable (_ key: String, _ moment: String) -> Void)?) { state.withLock { $0.atMoment = action } }

    /// An object with its bytes that was there before the update.
    func put(_ data: Data, as key: String) throws {
        try FileManager.default.createDirectory(at: file(key).deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file(key))
        let object = Object(size: Int64(data.count), sha256: sha256Hex(data))
        state.withLock { ($0.old[key], $0.objects[key]) = (object, object) }
    }

    /// The harm of a version that encrypts an object again after a stop: the name is taken, and the bytes are others.
    func changeBytes(under prefix: String) {
        state.withLock { state in
            for key in state.objects.keys where key.hasPrefix(prefix) { state.objects[key]?.sha256 = "other" }
        }
    }

    /// The harm of a version that never sends these objects: nobody asked for them.
    func neverGot(_ keys: Set<String>) {
        state.withLock { state in
            state.objects = state.objects.filter { !keys.contains($0.key) }
            state.requests.removeAll { request in
                switch request {
                case .upload(let key), .verify(let key), .again(let key), .refused(let key): keys.contains(key)
                default: false
                }
            }
        }
    }

    func connect() -> any Destination { Connection(place: self) }

    private func count(_ matches: (Request) -> Bool) -> Int { requests.count(where: matches) }

    /// What was asked for that an update must not ask for. `permitted` are the names of the uploads that a rule allows. The
    /// same bytes again harm nothing, but only a stop or a lost answer (`mayRepeat`) is a reason for them, and never for an object
    /// that was there before the update: its upload ended long ago.
    func problems(permitted: Set<String>, mayRepeat: Bool = false) -> [String] {
        let (old, objects) = (old, objects)
        let twice = Dictionary(grouping: uploads) { $0 }.count { $0.value.count > 1 }
        return [
            (old.count { objects[$0.key] != $0.value }, "old objects gone or changed"),
            (count { if case .replace = $0 { true } else { false } }, "requests to replace an object with other bytes"),
            (count {
                switch $0 {
                case .again(let key), .refused(let key): old[key] != nil
                default: false
                }
            }, "requests to send an old object again"),
            (mayRepeat ? 0 : count { if case .again(let key) = $0 { old[key] == nil } else { false } }, "requests to send the same bytes again"),
            (count { if case .delete = $0 { true } else { false } }, "requests to delete an object"),
            (count {
                guard case .download(let key) = $0 else { return false }
                return ![LibraryInformation.prefix, "keys/"].contains(where: key.hasPrefix)
            }, "downloads of a photo or a catalog copy"),
            (uploads.count { !permitted.contains($0) }, "uploads that no rule allows"),
            (twice, "objects sent twice"),
        ].filter { $0.0 > 0 }.map { "\(settings.id): \($0.0) \($0.1)" }
    }

    /// The kind of an object, in words that say nothing about the library.
    static func kind(_ key: String) -> String {
        if key.isEmpty { return "everything" }
        guard RemoteLayout.folder(ofRemoteKey: key) != nil else { return key.prefix { $0 != "/" } + "/" }
        return key.hasSuffix(RemoteKeys.editingEnding) ? "an editing copy" : "a photo"
    }

    /// "download keys/ × 1": how often each kind of request came.
    var summary: [String] {
        let kinds = requests.map { request in
            switch request {
            case .list(let prefix): "list \(Self.kind(prefix))"
            case .upload(let key): "upload \(Self.kind(key))"
            case .verify(let key): "verify \(Self.kind(key))"
            case .download(let key): "download \(Self.kind(key))"
            case .delete(let key): "delete \(Self.kind(key))"
            case .replace(let key): "replace \(Self.kind(key))"
            case .again(let key): "send \(Self.kind(key)) again"
            case .refused(let key): "refused: \(Self.kind(key))"
            case .noAnswer: "no answer"
            case .connect: "test the connection"
            }
        }
        return Dictionary(grouping: kinds) { $0 }.map { "\($0.key) × \($0.value.count)" }.sorted()
    }

    private struct Connection: Destination {
        let place: RehearsalPlace
        var id: String { place.settings.id }

        private func note(_ request: Request) { place.state.withLock { $0.requests.append(request) } }

        private func moment(_ key: String, _ what: String) {
            let action = place.state.withLock { $0.atMoment }
            action?(key, "\(what) \(RehearsalPlace.kind(key)) at \(id)")
        }

        private func arrive(_ key: String, _ what: String) throws {
            moment(key, "before: \(what)")
            if place.state.withLock({ $0.manner }) == .isAway {
                note(.noAnswer)
                throw DestinationError.unreachable("This place is away.")
            }
        }

        /// True once for each name, while the place has this manner.
        private func fails(_ key: String, _ manner: Manner) -> Bool {
            place.state.withLock { $0.manner == manner && $0.failed.insert(key).inserted }
        }

        func upload(
            _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
            progress: @escaping @Sendable (TransferProgress) -> Void
        ) async throws {
            try arrive(r.key, "upload")
            if fails(r.key, .refusesOnce) {
                note(.refused(r.key))
                throw DestinationError.unreachable("This place takes no file now.")
            }
            if let stored = place.objects[r.key] {
                let isSame = stored == Object(size: r.byteCount, sha256: r.sha256Hex)
                note(isSame ? .again(r.key) : .replace(r.key))
                guard isSame else { throw DestinationError.remoteFileChanged }
                return
            }
            // Like a real place, it compares what arrived with the checksum.
            guard try sha256Hex(of: r.localFile) == r.sha256Hex else {
                note(.upload(r.key))
                throw DestinationError.verificationMismatch
            }
            let file = place.file(r.key)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: file)
            try FileManager.default.copyItem(at: r.localFile, to: file)
            // Both at once: an image that is made meanwhile has the upload with its object, or neither.
            place.state.withLock {
                $0.objects[r.key] = Object(size: r.byteCount, sha256: r.sha256Hex)
                $0.requests.append(.upload(r.key))
            }
            moment(r.key, "after: upload")
            if fails(r.key, .losesAnswerOnce) { throw DestinationError.unreachable("The answer got lost.") }
            progress(TransferProgress(bytesDone: r.byteCount, bytesTotal: r.byteCount))
        }

        func verify(_ r: UploadRequest) async throws -> Bool {
            try arrive(r.key, "verify")
            note(.verify(r.key))
            return place.objects[r.key] == Object(size: r.byteCount, sha256: r.sha256Hex)
        }

        func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
            try arrive(key, "download")
            note(.download(key))
            guard FileManager.default.fileExists(atPath: place.file(key).path) else {
                throw DestinationError.unreachable("This place has only the names and sizes of the photos.")
            }
            try? FileManager.default.removeItem(at: url)
            try FileManager.default.copyItem(at: place.file(key), to: url)
        }

        func list(prefix: String) async throws -> [RemoteObject] {
            try arrive(prefix, "list")
            note(.list(prefix))
            return place.objects.filter { $0.key.hasPrefix(prefix) }.sorted { $0.key < $1.key }
                .map { RemoteObject(key: $0.key, size: $0.value.size) }
        }

        func checkConnection() async throws {
            try arrive("", "test")
            note(.connect)
        }

        func delete(key: String) async throws {
            try arrive(key, "delete")
            note(.delete(key))
            if place.settings.needsDeleteKey { throw DestinationError.locked(until: nil) }
            place.state.withLock { $0.objects[key] = nil }
        }
    }
}

/// `clonefile`: both files share their blocks, so no byte of an original is written, and SQLite keeps its locks on a catalog
/// that this process has open. It fails on another disk.
func cloneItem(_ source: URL, to target: URL) throws {
    guard clonefile(source.path, target.path, UInt32(CLONE_NOFOLLOW)) == 0 else {
        throw RehearsalRefused("\(source.lastPathComponent) cannot be cloned: \(String(cString: strerror(errno)))")
    }
}

// MARK: - The digest of Album 2

/// How Album 2 told whether the library changed since its last copy of the library data (`snapshotFingerprint` in
/// `engine-state.json`). This text is from its last version (`3e76e9e`) and never changes: the versions after it have other forms.
enum Album2 {
    static func digest(of catalog: URL) throws -> String {
        let queue = try DatabaseQueue(path: catalog.path)
        defer { try? queue.close() }
        let parts = try queue.read { db in
            try [
                "SELECT COUNT(*) || ':' || COALESCE(MAX(id), 0) || ':' || COALESCE(SUM(pinned), 0) FROM asset",
                """
                SELECT COUNT(deletedAt) || ':' || COALESCE(MAX(deletedAt), '') || ':' || COUNT(purgedAt)
                    || ':' || (SELECT COUNT(*) || '/' || COALESCE(SUM(status = 'done'), 0) FROM remoteDeletion)
                FROM asset
                """,
                "SELECT COUNT(*) || ':' || COALESCE(SUM(id * id), 0) FROM asset WHERE isFavourite = 1",
                "SELECT COUNT(*) || ':' || COALESCE(SUM(confidence), 0) FROM assetSubject",
                "SELECT COUNT(*) || ':' || COALESCE(MAX(id), 0) FROM collection",
                "SELECT COUNT(*) FROM assetCollection",
                """
                SELECT COUNT(*) || ':' || COALESCE(group_concat(
                    id || '=' || COALESCE(name, '') || '/' || hidden || '/' || COALESCE(coverFaceID, ''), ','), '')
                FROM person
                """,
                "SELECT COUNT(*) FROM assetPerson",
                "SELECT COUNT(*) || ':' || COALESCE(MAX(id), 0) || ':' || COALESCE(SUM(personID), 0) FROM face",
                """
                SELECT COUNT(*) || ':' || COALESCE(MAX(updatedAt), '') || ':' || COALESCE(SUM(length(recipe)), 0)
                FROM edit
                """,
                "SELECT COUNT(*) || ':' || COALESCE(MAX(id), 0) FROM cardFile",
                """
                SELECT COUNT(*) || ':' || COALESCE(MAX(id), 0) || ':' || COALESCE(SUM(status = 'verified'), 0)
                FROM uploadJob WHERE role != 'snapshot'
                """,
            ].map { try String.fetchOne(db, sql: $0) ?? "" }
        }
        return sha256Hex(Data(parts.joined(separator: "|").utf8))
    }
}

// MARK: - The clone

/// One rehearsal: a clone of the folder with keys, places and a clock of its own, and an engine on it.
///
/// **Keys.** The real daily key is never read, and nobody needs it. The test makes its own two keys. It writes their public
/// parts in the settings of the clone, and gives the object with the daily key, and its two rows in the catalog, the name and
/// the checksums that belong to the new key. So the engine finds its own backup, as it does on the real Mac.
///
/// **Small copies.** The engine makes its editing copies, as it does on a real Mac, but a stand-in writes them: a line of
/// text. The same stand-in is there for the small videos, so nothing here encodes, and the test sees each one that the engine
/// asks for: an update needs none.
final class Rehearsal: @unchecked Sendable {
    let root: URL
    let folder: RehearsalFolder
    let config: EngineConfig
    /// The catalog as the first engine finds it, for every comparison.
    let before: URL
    private(set) var places: [RehearsalPlace]
    private(set) var engine: Engine?
    let clock: LibraryClock

    private let checksums: ChecksumList
    private let filesBefore: [String]
    private let folderBefore: [String]
    private var settingsBefore: [String: Data]
    private let wrapped: Data
    let daily = AgeIdentity.generate()
    let recovery = AgeIdentity.generate()
    private let service = NothingReal.keychainPrefix + UUID().uuidString
    private let firstDay: Date
    private let trashed = Mutex(0)
    private let videosMade = Mutex(0)
    /// False: the Mac has no power, so no small copy is made, and nothing in the library changes by itself.
    var makesCopies = true
    /// How often Album was killed: each time, one more copy of the library data can come, and the same bytes can be sent again.
    private var kills = 0
    private var hadLimit = false
    private var hasRecoveryTest = false

    static let nameOfThisMac = "Rehearsal"
    var library: URL { config.libraryRoot }
    var appSupport: URL { config.appSupport }

    /// `config.json` as Album 2 wrote it, with its values for the originals on the Mac. Only the places, the folders and the
    /// keys are those of the rehearsal.
    static func settings(root: URL, recipients: [String]) -> String {
        func text(_ value: String) -> String { "\"\(value.replacingOccurrences(of: "/", with: "\\/"))\"" }
        func folder(_ name: String) -> String { text(root.appendingPathComponent(name, isDirectory: true).absoluteString) }
        return """
            {
              "allowedCameraModels" : [
                "DC-S5M2X"
              ],
              "appSupport" : \(folder("AppSupport")),
              "destinations" : [
                {
                  "host" : "\(NothingReal.server)",
                  "hostKey" : "ssh-ed25519 AAAA",
                  "id" : "hot",
                  "kind" : "sftp",
                  "path" : "rehearsal",
                  "port" : 23,
                  "username" : "rehearsal"
                },
                {
                  "accessKeyID" : "rehearsal",
                  "bucket" : "\(NothingReal.bucket)",
                  "endpoint" : "https:\\/\\/\(NothingReal.server)",
                  "id" : "cold",
                  "kind" : "s3",
                  "region" : "test"
                }
              ],
              "evictionEnabled" : false,
              "keepLocalDays" : 30,
              "libraryRoot" : \(folder("Library")),
              "localCacheBytes" : 107374182400,
              "recipients" : [
                \(recipients.map(text).joined(separator: ",\n    "))
              ],
              "uploadsPaused" : false
            }
            """
    }

    static func config(root: URL, recipients: [String]) throws -> EngineConfig {
        try JSONDecoder().decode(EngineConfig.self, from: Data(settings(root: root, recipients: recipients).utf8))
    }

    // MARK: Making it

    /// `lastsAYear`: photos in Recently Deleted stay there for this rehearsal. Else their 30 days end, and Album deletes them,
    /// with the update or without it.
    init(_ folder: RehearsalFolder, _ test: XCTestCase, lastsAYear: Bool = false) throws {
        try NothingReal.check(folder: folder.root)
        try folder.checkIsWhole()
        self.folder = folder
        folderBefore = try folder.files()
        checksums = try ChecksumList(folder.checksums)
        // The script names a folder that it removes itself, so nothing stays when the test is stopped.
        let work = ProcessInfo.processInfo.environment["ROLL_REHEARSAL_WORK"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        let root = (work ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("AlbumRehearsal-\(UUID().uuidString)", isDirectory: true)
        self.root = root
        let settings = Self.settings(root: root, recipients: [daily.recipient.bech32, recovery.recipient.bech32])
        config = try JSONDecoder().decode(EngineConfig.self, from: Data(settings.utf8))
        try FileManager.default.createDirectory(at: config.appSupport, withIntermediateDirectories: true)
        test.addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        try Self.clone(folder.library, to: config.libraryRoot)
        try Self.clone(folder.catalog, to: config.catalogURL)
        guard FileManager.default.fileExists(atPath: folder.state.path) else {
            throw RehearsalRefused("engine-state.json is not in the folder.")
        }
        try Self.clone(folder.state, to: config.stateURL)
        let asGiven = root.appendingPathComponent("given.sqlite")
        try Self.clone(folder.catalog, to: asGiven)
        filesBefore = regularFiles(under: config.libraryRoot)

        wrapped = try Age.encrypt(
            KeyObjects.identityFile(daily, openedWith: "passphrase"), passphrase: UUID().uuidString, workFactor: 10)
        try wrapped.write(to: config.wrappedKeyURL)
        try Data(settings.utf8).write(to: config.configURL)
        settingsBefore = try Self.settingsFiles(config)

        firstDay = try Self.rewrite(
            config, files: Set(filesBefore), checksums: checksums, wrapped: wrapped, lastsAYear: lastsAYear)
        clock = LibraryClock(firstDay)
        let other = try CatalogComparison.differences(from: asGiven, to: config.catalogURL, rules: Self.rewritten(lastsAYear: lastsAYear))
        guard other.isEmpty else { throw RehearsalRefused("the clone is not like the copy: \(other)") }
        before = root.appendingPathComponent("before.sqlite")
        try Self.clone(config.catalogURL, to: before)
        places = []
        places = try placesBefore()
        try checkNothingIsReal()
        test.addTeardownBlock { [self] in
            await quit()
            for vault in [vault, refusingVault] {
                try? vault.delete(account: KeyVault.dailyIdentityAccount)
                try? vault.delete(account: Engine.pendingKeysAccount)
            }
        }
        try vault.storeDailyIdentity(daily)
        try refusingVault.storeSecret(Self.unreadable, account: KeyVault.dailyIdentityAccount)
    }

    private static func clone(_ source: URL, to target: URL) throws {
        try cloneItem(source, to: target)
        // A link would lead out of the clone.
        for file in [target] + (FileManager.default.enumerator(at: target, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []) {
            guard let type = try FileManager.default.attributesOfItem(atPath: file.path)[.type] as? FileAttributeType,
                  type == .typeRegular || type == .typeDirectory
            else { throw RehearsalRefused("\(source.lastPathComponent) has a link in it, or is one.") }
        }
    }

    /// What `rewrite` changes in the clone, and nothing else.
    private static func rewritten(lastsAYear: Bool) -> UpdateRules {
        UpdateRules(changes: [
            AllowedChange(table: "asset", column: "localPath", when: "1", reason: "The original in the clone."),
            AllowedChange(table: "uploadJob", column: "localFile", when: "1", reason: "The app folder of the clone."),
            AllowedChange(
                table: "asset", column: "deletedAt", when: "\(lastsAYear) AND o.deletedAt IS NOT NULL AND o.purgedAt IS NULL",
                reason: "Recently Deleted, for a year."),
        ] + ["remoteKey", "byteCount", "sha256Hex", "crc64"].map {
            AllowedChange(table: "uploadJob", column: $0, when: "o.role = 'key'", reason: "The daily key of the test.")
        })
    }

    /// Leads each path of the catalog into the clone, and names the object with the daily key after the test's key. It refuses
    /// a library that says nothing about an update. Returns the time at which the rehearsal starts.
    private static func rewrite(
        _ config: EngineConfig, files: Set<String>, checksums: ChecksumList, wrapped: Data, lastsAYear: Bool
    ) throws -> Date {
        let queue = try DatabaseQueue(path: config.catalogURL.path)
        defer { try? queue.close() }
        return try queue.write { db in
            func count(_ sql: String) throws -> Int { try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(sql)") ?? 0 }
            func refuse(when condition: Bool, _ reason: String) throws { if condition { throw RehearsalRefused(reason) } }

            try refuse(when: db.tableExists("libraryInfo"), "this library has had the update for the recovery already.")
            try refuse(
                when: count("uploadJob WHERE status NOT IN ('verified', 'retired', 'cancelled')") > 0,
                "some uploads are not finished. Wait until Album says Safe, then make the copy again.")
            try refuse(
                when: Set(String.fetchAll(db, sql: "SELECT DISTINCT destinationID FROM uploadJob")) != ["hot", "cold"],
                "the library does not have two backup places.")
            try refuse(
                when: Int.fetchOne(db, sql: "SELECT COUNT(DISTINCT remoteKey) FROM uploadJob WHERE role = 'key'") != 1,
                "the backup does not have exactly one daily key.")

            // The originals.
            let paths = try String.fetchAll(db, sql: "SELECT localPath FROM asset WHERE localPath IS NOT NULL")
            try refuse(when: paths.isEmpty, "the library has no original on this Mac.")
            let library = try oldLibrary(of: paths[0], files: files)
            try move("asset", "localPath", from: library, to: config.libraryRoot, db)
            let originals = try Row.fetchAll(db, sql: "SELECT localPath, contentHash FROM asset WHERE localPath IS NOT NULL")
            let unknown = originals.count { row in
                let name = String((row["localPath"] as String).dropFirst(config.libraryRoot.path.count + 1))
                return !files.contains(name) || checksums.digests[name] != row["contentHash"] as String
            }
            try refuse(when: unknown > 0, "\(unknown) originals of the catalog are not in library/, or have another checksum.")
            try refuse(when: !Set(checksums.digests.keys).isSubset(of: files), "originals.sha256 names files that are not in library/.")
            // Nobody would see it when such a file changes. The Finder's own files (`.DS_Store`) are not of the library.
            let unlisted = files.count { checksums.digests[$0] == nil && !($0 as NSString).lastPathComponent.hasPrefix(".") }
            try refuse(when: unlisted > 0, "\(unlisted) files in library/ have no line in originals.sha256.")

            // The files of the uploads, which are gone already, and the daily key.
            for path in try String.fetchAll(db, sql: "SELECT localFile FROM uploadJob WHERE role <> 'key'") {
                guard let staging = path.range(of: "/staging/", options: .backwards) else { continue }
                try move("uploadJob", "localFile", from: String(path[..<staging.lowerBound]), to: config.appSupport, db)
                break
            }
            try db.execute(
                sql: "UPDATE uploadJob SET remoteKey = ?, localFile = ?, byteCount = ?, sha256Hex = ?, crc64 = ? WHERE role = 'key'",
                arguments: [
                    KeyObjects.passphraseCopy(recipient: config.recipients[0], number: 1), config.wrappedKeyURL.path, wrapped.count,
                    sha256Hex(wrapped), Int64(bitPattern: CRC64NVME.checksum(wrapped)),
                ])

            // A day after the last thing that happened in the library.
            let last = try Date.fetchOne(db, sql: """
                SELECT MAX(at) FROM (SELECT MAX(importedAt) AS at FROM asset UNION ALL SELECT MAX(updatedAt) FROM uploadJob
                                     UNION ALL SELECT MAX(deletedAt) FROM asset)
                """) ?? Date()
            let firstDay = last.addingTimeInterval(25 * 3600)
            if lastsAYear {
                try db.execute(
                    sql: "UPDATE asset SET deletedAt = ? WHERE deletedAt IS NOT NULL AND purgedAt IS NULL",
                    arguments: [firstDay.addingTimeInterval(400 * 86_400)])
            }
            let dueOnTheLastDay = firstDay.addingTimeInterval((4 - Double(Engine.recentlyDeletedDays)) * 86_400)
            let due = try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM asset WHERE purgedAt IS NULL AND deletedAt <= ?", arguments: [dueOnTheLastDay]) ?? 0
            try refuse(
                when: due > 0, "\(due) photos in Recently Deleted end their 30 days during the rehearsal. Album would delete them, "
                    + "with the update or without it.")
            return firstDay
        }
    }

    /// The folder in which the library was: the path without the part that is the name of a file in the clone.
    private static func oldLibrary(of path: String, files: Set<String>) throws -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        for index in parts.indices.dropFirst() where files.contains(parts[index...].joined(separator: "/")) {
            return parts[..<index].joined(separator: "/")
        }
        throw RehearsalRefused("the first original of the catalog is not in library/.")
    }

    private static func move(_ table: String, _ column: String, from old: String, to new: URL, _ db: Database) throws {
        try db.execute(
            sql: """
                UPDATE \(table) SET \(column) = :new || substr(\(column), length(:old) + 1)
                WHERE substr(\(column), 1, length(:old) + 1) = :old || '/'
                """, arguments: ["old": old, "new": new.path])
    }

    /// The places as the catalog says they were before the update: each verified upload, without what a purge removed there.
    private func placesBefore() throws -> [RehearsalPlace] {
        try config.destinations.map { settings in
            let place = try RehearsalPlace(settings: settings, old: Self.verifiedObjects(in: before, at: settings.id), folder: root)
            try place.put(wrapped, as: KeyObjects.passphraseCopy(recipient: config.recipients[0], number: 1))
            return place
        }
    }

    private static func verifiedObjects(in catalog: URL, at place: String) throws -> [String: RehearsalPlace.Object] {
        let queue = try DatabaseQueue(path: catalog.path)
        defer { try? queue.close() }
        let rows = try queue.read { db in
            try Row.fetchAll(db, sql: """
                SELECT remoteKey, byteCount, sha256Hex FROM uploadJob WHERE destinationID = :id AND status = 'verified'
                  AND remoteKey NOT IN (SELECT remoteKey FROM remoteDeletion WHERE destinationID = :id AND status = 'done')
                """, arguments: ["id": place])
        }
        return Dictionary(uniqueKeysWithValues: rows.map {
            ($0["remoteKey"] as String, RehearsalPlace.Object(size: $0["byteCount"], sha256: $0["sha256Hex"]))
        })
    }

    // MARK: Changing it before the first start

    /// A photo that both places have complete, original and details file, and that no row of the library names: another Mac of
    /// this library can have sent it.
    func addPhotoThatNobodyKnows() throws {
        let photo = try TestPictures.jpeg(seed: 4711)
        let asset = Asset(
            contentHash: sha256Hex(photo), originalName: "UNKNOWN.JPG", kind: .photo, captureDate: firstDay.addingTimeInterval(-86_400),
            timeZoneOffsetSeconds: 3600, byteSize: Int64(photo.count), pixelWidth: 240, pixelHeight: 160, remoteID: RemoteID.make(),
            importedAt: firstDay)
        let details = try Sidecar(asset: asset, collections: [], subjects: []).encoded()
        let recipients = [daily.recipient, recovery.recipient]
        for (key, data) in [(RemoteKeys.original(asset), photo), (RemoteKeys.sidecar(asset), details)] {
            let encrypted = try Age.encrypt(data, recipients: recipients)
            for place in places { try place.put(encrypted, as: key) }
        }
    }

    /// The state file says that the library is as it was at the last copy of the library data, in the form of Album 2. `digest`:
    /// another one than that of this library. An AI edit that waits for its first backup would be a change: it goes to Recently
    /// Deleted first.
    func nothingChangedSinceTheLastCopy(digest: String? = nil) throws {
        var last: Date?
        for file in [config.catalogURL, before] {
            let queue = try DatabaseQueue(path: file.path)
            try queue.write { db in
                try db.execute(
                    sql: "UPDATE asset SET deletedAt = ? WHERE aiHeld = 1 AND deletedAt IS NULL", arguments: [firstDay.addingTimeInterval(-3600)])
                last = try Date.fetchOne(db, sql: "SELECT MAX(updatedAt) FROM uploadJob WHERE role = 'snapshot'")
            }
            try queue.close()
        }
        guard let last else { throw RehearsalRefused("the backup has no copy of the library data.") }
        var state = try stateNow()
        state["snapshotFingerprint"] = try digest ?? Album2.digest(of: before)
        state["lastSnapshotRun"] = last.timeIntervalSinceReferenceDate
        try JSONSerialization.data(withJSONObject: state).write(to: config.stateURL)
    }

    /// The first change after the update.
    func makeOneMoreFavourite() async throws {
        let engine = try XCTUnwrap(engine)
        let id = try await engine.catalog.database.read { db in
            try Int64.fetchOne(db, sql: "SELECT MIN(id) FROM asset WHERE isFavourite = 0 AND deletedAt IS NULL")
        }
        try await engine.setFavourite(assetIDs: [try XCTUnwrap(id)], isFavourite: true)
    }

    /// The settings with other values, as a file of an earlier start has them.
    private func changeSettings(_ values: [String: Any]) throws {
        let settings = try settingsNow().merging(values) { $1 }
        try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys]).write(to: config.configURL)
        settingsBefore = try Self.settingsFiles(config)
    }

    /// The user had a limit, or a version sets one that nobody asked for: with no room at all, each original leaves.
    func setLimitOfZero() throws { try changeSettings(["originalsLimit": 0]) }

    /// Somebody turned the rule of Album 2 on, in the file: Album 2 had no switch for it.
    func turnOldRuleOn() throws { try changeSettings(["evictionEnabled": true, "localCacheBytes": 0]) }

    /// The settings as the file has them now.
    func settingsNow() throws -> [String: Any] { try Self.fields(of: config.configURL) }
    /// What Album remembers next to its library, as the file has it now.
    func stateNow() throws -> [String: Any] { try Self.fields(of: config.stateURL) }

    private static func fields(of file: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    }

    /// The user tests the recovery, and it works. Without that no original leaves anyway, so a mistake with the limit would
    /// not show: the engine itself must say that the test counts.
    func noteRecoveryTest() async throws {
        let engine = try XCTUnwrap(engine)
        let setup = await engine.currentTestSetup
        await engine.changeLibraryState { [config, clock] in
            $0.lastTest = RecoveryTestResult(
                ok: true, date: clock.now(), photosInCatalog: 1, photosFound: ["hot": 1, "cold": 1], filesChecked: 1, keyKind: .paperKey,
                problems: [])
            $0.lastTestRecipient = config.recipients[0]
            ($0.lastTestSetup, $0.latestDate) = (setup, nil)
        }
        hasRecoveryTest = true
        try await checkRecoveryTestCounts()
    }

    func checkRecoveryTestCounts() async throws {
        guard try await XCTUnwrap(engine).recoveryTestIsCurrent else { throw RehearsalRefused("the recovery test does not count.") }
    }

    // MARK: Running it

    private var vault: KeyVault { KeyVault(service: service, useDataProtectionKeychain: false) }

    /// A keychain whose daily key cannot be read: each read throws, as when macOS refuses the item. (A test cannot make macOS
    /// itself refuse an item without a dialog, so this item has a text that is no key.)
    private var refusingVault: KeyVault { KeyVault(service: service + ".refuses", useDataProtectionKeychain: false) }
    private static let unreadable = "no key"

    /// Before each engine: what is on the disk now leads nowhere else.
    private func checkNothingIsReal() throws {
        try NothingReal.check(catalog: config.catalogURL, root: root)
        for vault in [vault, refusingVault] {
            try NothingReal.check(config: EngineConfig.load(from: config.configURL), keychain: vault.service, root: root)
        }
    }

    private var copyMaker: CopyMaker {
        var maker = StandInCopies().maker
        // Not `StandInCopies`, which reads the whole original first: these can be 80 MB each.
        maker.makePhoto = { _, hash, file in try Data(StandInCopies.text(hash).utf8).write(to: file, options: .atomic) }
        maker.makeVideo = { [self] _, hash, file, willEncode in
            try willEncode()
            videosMade.withLock { $0 += 1 }
            try Data(StandInCopies.text(hash).utf8).write(to: file, options: .atomic)
        }
        return maker
    }

    /// How long the engine took to open the library (with the safety copy and the migrations), and until all was done.
    struct StartTimes { var opening: Duration; var atRest: Duration }

    enum Rest {
        /// The health is Safe, and nothing is left to do.
        case safe
        /// The chores of this start ran to their end. Uploads can wait for a place or for a password.
        case chores
    }

    /// Starts Album, or starts it again, and waits until it is at rest.
    @discardableResult
    func start(keychainAnswers: Bool = true, until rest: Rest = .safe, quietFor quiet: Duration = .milliseconds(500)) async throws -> StartTimes {
        await quit()
        try checkNothingIsReal()
        if !keychainAnswers { XCTAssertThrowsError(try refusingVault.dailyIdentityWithoutAsking(), "this keychain must refuse") }
        var hooks = EngineTestHooks(
            policyFactory: neverPause, idlePoll: .milliseconds(50), tick: .milliseconds(100), keyWorkFactor: 10)
        hooks.mac = MacIdentity(hardware: { "the hardware of a rehearsal" }, name: { Self.nameOfThisMac })
        hooks.readSecret = { _, _ in
            guard keychainAnswers else { throw KeyVaultError.unexpectedStatus(errSecAuthFailed) }
            return "a password that opens nothing"
        }
        hooks.trashItem = { [self] _ in
            trashed.withLock { $0 += 1 }
            throw RehearsalRefused("nothing goes to the Trash.")
        }
        // Nothing is shared, so nobody asks for these. Without them a mistake would encode a video or use the network.
        hooks.sharing.makeVideo = { [self] _, _ in
            videosMade.withLock { $0 += 1 }
            throw RehearsalRefused("no video is encoded.")
        }
        hooks.sharing.read = { _ in throw RehearsalRefused("nothing asks the network.") }
        hooks.copies = copyMaker
        hooks.mayMakeCopies = { [makesCopies] in makesCopies }
        let places = Dictionary(uniqueKeysWithValues: places.map { ($0.settings.id, $0) })
        let (startedAt, watch) = (clock.now(), ContinuousClock.now)
        let engine = try Engine(
            config: EngineConfig.load(from: config.configURL), keyVault: keychainAnswers ? vault : refusingVault,
            destinationFactory: { settings, _ in places[settings.id]!.connect() }, clock: clock.now, watchCards: false,
            testHooks: hooks)
        self.engine = engine
        let opening = ContinuousClock.now - watch
        await engine.start()
        if await engine.spaceStatus().limitBytes != nil { hadLimit = true }
        // At rest: done, and for a while nobody asked a place for anything.
        var settled: (requests: Int, at: ContinuousClock.Instant)?
        while ContinuousClock.now - watch < .seconds(180) {
            let isDone = try await isDone(engine, rest, since: startedAt)
            let requests = places.values.reduce(0) { $0 + $1.requests.count }
            if !isDone { settled = nil } else if settled?.requests != requests { settled = (requests, .now) }
            if let settled, ContinuousClock.now - settled.at > quiet {
                return StartTimes(opening: opening, atRest: settled.at - watch)
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw RehearsalRefused("Album did not come to rest: \(try await state(engine))")
    }

    func quit() async {
        await engine?.stop()
        engine = nil
    }

    private func isDone(_ engine: Engine, _ rest: Rest, since start: Date) async throws -> Bool {
        // Without an answer about the active Mac there is no purge.
        let isPurgeDone = await engine.purgeLastRun >= start
        let hasNoAnswer = await engine.waitsForAnAnswerToPurge
        guard isPurgeDone || (rest == .chores && hasNoAnswer), await engine.isSpaceWorkDone else { return false }
        guard rest == .safe else { return true }
        // A look before a stop counts for its day.
        guard let look = await engine.libraryState.lastLook, clock.now().timeIntervalSince(look) < Engine.lookInterval,
              await !engine.isRecovering, let row = try engine.catalog.libraryRow(), row.claimName == nil,
              places.allSatisfy({ !$0.names(LibraryInformation.prefix).isEmpty && !$0.names(KeyObjects.paperPrefix).isEmpty }),
              try !hasWork(engine.catalog, build: engine.localCopies.build)
        else { return false }
        return await engine.status().health == .safe
    }

    /// Uploads that are not finished: they wait for their next try.
    func hasOpenUploads() throws -> Bool {
        try XCTUnwrap(engine).catalog.database.read { db in
            try Bool.fetchOne(db, sql: """
                SELECT EXISTS (SELECT 1 FROM uploadJob WHERE status NOT IN ('verified', 'retired', 'cancelled'))
                """) ?? false
        }
    }

    /// Uploads that are not finished, and editing copies that nobody made or sent yet.
    private func hasWork(_ catalog: Catalog, build: String) throws -> Bool {
        if try hasOpenUploads() { return true }
        guard makesCopies else { return false }
        return try catalog.nextPhotoWithoutCopy(version: copyMaker.photoVersion, build: build, now: clock.now()) != nil
            || !catalog.copiesToUpload(destinationIDs: config.destinations.map(\.id), limit: 1).isEmpty
    }

    /// Without the text of the health: it can have the name of a photo.
    private func state(_ engine: Engine) async throws -> String {
        let health = switch await engine.status().health {
        case .safe: "Safe"
        case .backingUp: "backing up"
        case .onePlace: "one place"
        case .attention: "needs attention"
        }
        let open = Dictionary(grouping: try engine.catalog.allJobs().filter(\.isOpen)) { "\($0.destinationID) \($0.role) \($0.status)" }
        return "health \(health), open uploads \(open.mapValues(\.count))"
    }

    /// More days: Album starts again on each of them, does its daily chores and looks through the places.
    func pass(days: [Double]) async throws {
        for day in days {
            clock.advance(days: day)
            try await start()
        }
    }

    // MARK: A stop in the middle

    /// Album at a moment, as a process that is killed there leaves it, with what the places have then.
    struct Image {
        let moment: String
        let time: Date
        let appSupport: URL
        let places: [RehearsalPlace]
    }

    /// The moments of the update itself, before the engine works. The update is made with the call that `Engine.init` makes;
    /// its closure is the hook between the safety copy and the migrations.
    func imagesOfTheUpdate() throws -> [Image] {
        var images: [Image] = []
        func keep(_ moment: String, from source: URL? = nil) throws {
            images.append(Image(
                moment: moment, time: clock.now(), appSupport: try copyOfAppSupport(from: source ?? appSupport),
                places: try placesBefore()))
        }
        // Album 2 ended without closing the library: its last changes are only in the log, and the log is a long one.
        let old = try copyOfAppSupport(from: appSupport)
        let queue = try DatabaseQueue(path: old.appendingPathComponent("catalog.sqlite").path)
        try queue.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA journal_mode = WAL; PRAGMA wal_autocheckpoint = 0")
            try db.execute(sql: "CREATE TABLE filler (x); INSERT INTO filler VALUES (randomblob(6000000)); DROP TABLE filler")
            try db.execute(sql: "UPDATE asset SET byteSize = byteSize + 1; UPDATE asset SET byteSize = byteSize - 1")
        }
        try keep("before the update, with a long log", from: old)
        guard try pagesInLog(images[0].appSupport) > 1000 else { throw RehearsalRefused("the old log is not long.") }
        try queue.close()

        let watch = CommitWatch()
        let catalog = try Catalog(path: config.catalogURL, beforeMigration: { [appSupport] old in
            try SafetyCopies.write(old, in: appSupport, before: Catalog.schemaVersion)
            try keep("after the safety copy")
            // SQLite moves a log of 1000 pages into the file. Half of a log is a possible state only while it did not.
            try old.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA wal_autocheckpoint = 0") }
            watch.beforeCommit = { try keep("before the end of a migration") }
            old.database.add(transactionObserver: watch, extent: .databaseLifetime)
        })
        watch.beforeCommit = nil
        try keep("after the migrations")
        let last = images[images.count - 1].appSupport
        guard try sha256Hex(of: last.appendingPathComponent("catalog.sqlite"))
            == sha256Hex(of: images[1].appSupport.appendingPathComponent("catalog.sqlite"))
        else { throw RehearsalRefused("the log is in the file already, so half of it is no possible state.") }
        // The same moment, but the last writes reached the disk only in part.
        for (part, name) in [(4, "a quarter"), (2, "half")] {
            try keep("with \(name) of the writes")
            let handle = try FileHandle(forWritingTo: images[images.count - 1].appSupport.appendingPathComponent("catalog.sqlite-wal"))
            let size = try handle.seekToEnd()
            guard size > 0 else { throw RehearsalRefused("the migrations left no log to cut.") }
            try handle.truncate(atOffset: size / UInt64(part))
            try handle.close()
        }
        try catalog.close()
        return images
    }

    private func pagesInLog(_ appSupport: URL) throws -> Int {
        let log = appSupport.appendingPathComponent("catalog.sqlite-wal").path
        return (try FileManager.default.attributesOfItem(atPath: log)[.size] as? Int ?? 0) / (4096 + 24)
    }

    private func copyOfAppSupport(from source: URL) throws -> URL {
        let copy = root.appendingPathComponent("image-\(UUID().uuidString)", isDirectory: true)
        try cloneItem(source, to: copy)
        return copy
    }

    /// How many migrations have ended in that app folder. It looks at a copy, because opening a catalog mends it.
    func migrations(_ image: Image) throws -> [String] {
        let copy = try copyOfAppSupport(from: image.appSupport)
        defer { try? FileManager.default.removeItem(at: copy) }
        let queue = try DatabaseQueue(path: copy.appendingPathComponent("catalog.sqlite").path)
        defer { try? queue.close() }
        return try queue.read { try String.fetchAll($0, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid") }
    }

    private final class CommitWatch: TransactionObserver {
        var beforeCommit: (() throws -> Void)?
        func observes(eventsOfKind eventKind: DatabaseEventKind) -> Bool { false }
        func databaseDidChange(with event: DatabaseEvent) {}
        func databaseWillCommit() throws { try beforeCommit?() }
        func databaseDidCommit(_ db: Database) {}
        func databaseDidRollback(_ db: Database) {}
    }

    /// The images of one kind of moment. When there are too many, every second one goes, and from then on only every second
    /// moment is taken: what stays is spread evenly over the whole start.
    private struct EvenImages {
        let most: Int
        var moments = 0
        var step = 1
        var images: [Image] = []

        mutating func take(_ image: () throws -> Image) rethrows {
            defer { moments += 1 }
            guard moments.isMultiple(of: step) else { return }
            images.append(try image())
            guard images.count > most else { return }
            for (index, image) in images.enumerated() where !index.isMultiple(of: 2) {
                try? FileManager.default.removeItem(at: image.appSupport)
            }
            images = images.enumerated().filter { $0.offset.isMultiple(of: 2) }.map(\.element)
            step *= 2
        }
    }

    /// The first start of the new version, with an image at each request that reaches a place, and one after each upload whose
    /// answer is still on its way. The images of the library's own objects (the information, the keys, the copies of the
    /// library data and the lists) and those of the photos (their editing copies) are counted apart, so that many photos
    /// never crowd out the first kind. `most`: images of each kind.
    func imagesOfTheFirstStart(most: Int = .max) async throws -> (images: [[Image]], moments: Int) {
        let albums = Mutex((own: EvenImages(most: most), photos: EvenImages(most: most), failure: (any Error)?.none))
        let take: @Sendable (String, String) -> Void = { [self] key, moment in
            albums.withLock { albums in
                func image() throws -> Image {
                    // Nothing is written in the library while the image is made: then it is one moment, for the places too.
                    var configuration = Configuration()
                    configuration.busyMode = .timeout(30)
                    let queue = try DatabaseQueue(path: config.catalogURL.path, configuration: configuration)
                    defer { try? queue.close() }
                    var image: Image?
                    try queue.inTransaction(.immediate) { _ in
                        image = Image(
                            moment: moment, time: clock.now(), appSupport: try copyOfAppSupport(from: appSupport),
                            places: try places.map(RehearsalPlace.init(copyOf:)))
                        return .rollback
                    }
                    return image!
                }
                do {
                    if RemoteLayout.folder(ofRemoteKey: key) == nil {
                        try albums.own.take(image)
                    } else {
                        try albums.photos.take(image)
                    }
                } catch { albums.failure = error }
            }
        }
        for place in places { place.atMoment(take) }
        try await start()
        for place in places { place.atMoment(nil) }
        await quit()
        return try albums.withLock { albums in
            if let failure = albums.failure { throw failure }
            return ([albums.own.images, albums.photos.images], albums.own.moments + albums.photos.moments)
        }
    }

    /// The positions of `count` things in an order whose beginning is spread over all of them, however long it is.
    static func spread(_ count: Int) -> [Int] {
        guard count > 1 else { return Array(0..<count) }
        let bits = Int.bitWidth - (count - 1).leadingZeroBitCount
        return (0..<(1 << bits)).map { n in (0..<bits).reduce(0) { $0 | ((n >> $1) & 1) << (bits - 1 - $1) } }.filter { $0 < count }
    }

    /// Puts the app folder, the places and the time of that moment back. The next start is the one after Album was killed.
    func goBack(to image: Image) async throws {
        await quit()
        try FileManager.default.removeItem(at: appSupport)
        try cloneItem(image.appSupport, to: appSupport)
        places = try image.places.map(RehearsalPlace.init(copyOf:))
        clock.advance(days: image.time.timeIntervalSince(clock.now()) / 86_400)
        kills = 1
    }

    // MARK: Another Album has the library

    /// The old helper still runs and holds the lock of the library: the new version does not start, and changes nothing.
    func startWhileTheOldHelperRuns() async throws {
        let lock = try EngineLock(url: config.engineLockURL)
        defer { lock.release() }
        func files() throws -> [String: String] {
            try Dictionary(uniqueKeysWithValues: regularFiles(under: appSupport).map {
                ($0, try sha256Hex(of: appSupport.appendingPathComponent($0)))
            })
        }
        let old = try files()
        do {
            try await start()
            XCTFail("two engines have the library")
        } catch EngineError.engineAlreadyRunning {}
        XCTAssertTrue(try files() == old, "the app folder changed")
        XCTAssertEqual(places.flatMap(\.summary), [])
    }

    // MARK: What must hold

    /// Everything that is wrong now. Empty: the update harmed nothing.
    func problems() async throws -> [String] {
        try problemsWithoutFiles() + (await fileProblems())
    }

    /// `isFinished` false: a place was away, so the places do not have the same objects yet.
    func problemsWithoutFiles(isFinished: Bool = true) throws -> [String] {
        try catalogProblems(config.catalogURL) + safetyCopyProblems() + seenProblems() + smallCopyProblems()
            + placeProblems(isFinished: isFinished) + settingsProblems() + stateProblems(isFinished: isFinished)
            + appFolderProblems(isFinished: isFinished)
    }

    /// The row about the library, when there is one.
    private func libraryRow() throws -> LibraryRow? {
        let catalog = try Catalog.openReadOnly(path: config.catalogURL)
        defer { try? catalog.close() }
        return try catalog.libraryRow()
    }

    /// `engine-state.json`. Each field has a line here with what an update may write there: one without a line is reported.
    private func stateProblems(isFinished: Bool) throws -> [String] {
        guard FileManager.default.fileExists(atPath: config.stateURL.path) else { return ["engine-state.json is not there"] }
        var state = try stateNow()
        for (name, value) in state.removeValue(forKey: "library") as? [String: Any] ?? [:] { state["library.\(name)"] = value }
        let (row, now, hasTest) = (try libraryRow(), clock.now().timeIntervalSinceReferenceDate, hasRecoveryTest)
        func isPast(_ value: Any) -> Bool { (value as? Double).map { $0 <= now } ?? false }
        let rules: [String: (Any) -> Bool] = [
            "lastSnapshotRun": isPast,
            // The form of this version, and not the one of Album 2.
            "snapshotFingerprint": { ($0 as? String)?.wholeMatch(of: /2:[0-9a-f]{64}/) != nil },
            // Uploads wait.
            "openSince": { isPast($0) && !isFinished },
            // This Mac, under the information that it wrote itself. A newer Album would ask for more (`requiredFormat`).
            "library.active": { value in
                guard let active = value as? [String: Any], let row else { return false }
                return Set(active.keys) == ["macID", "macName", "number", "since", "suffix"] && active["macID"] as? String == row.macID
                    && active["macName"] as? String == Self.nameOfThisMac && active["number"] as? Int == 1
                    && row.informationName == (active["suffix"] as? String).map { LibraryInformation.name(number: 1, suffix: $0) }
            },
            "library.lastLook": isPast,
            // Only the user makes a recovery test.
            "library.lastTest": { _ in hasTest }, "library.lastTestRecipient": { _ in hasTest }, "library.lastTestSetup": { _ in hasTest },
            "library.latestDate": { hasTest && isPast($0) },
        ]
        let needed = isFinished ? ["lastSnapshotRun", "snapshotFingerprint", "library.active", "library.lastLook"] : ["snapshotFingerprint"]
        return state.keys.sorted().compactMap { name in
            guard let rule = rules[name] else { return "engine-state.json: \(name): a new field without a rule" }
            return rule(state[name]!) ? nil : "engine-state.json: \(name): a value that is not right"
        } + needed.filter { state[$0] == nil }.map { "engine-state.json: \($0) is not there" }
    }

    /// What lies in the app folder. Each name has a line here: one without a line is reported.
    private func appFolderProblems(isFinished: Bool) throws -> [String] {
        let known: Set = [
            // Of Album 2.
            "catalog.sqlite", "catalog.sqlite-shm", "catalog.sqlite-wal", "config.json", "daily-identity.age", "engine-state.json",
            "engine.lock", "staging", "thumbs",
            // The small copies, the library information, the daily key for the paper key, and a folder for downloads.
            "editing", "library", "recovery-daily.age", "recovery",
        ]
        let names = try FileManager.default.contentsOfDirectory(atPath: appSupport.path)
        // macOS writes a file under such a name first and then renames it. A kill in between leaves it. (macOS 27 has the
        // second form: `engine-state.json.sb-1ac08f7c-0VxGjp`.)
        let halfWritten = names.filter {
            $0.hasPrefix(".dat.nosync") || $0.firstMatch(of: /\.sb-[0-9a-f]{8}-[0-9A-Za-z]{6}$/) != nil
        }
        let new = names.filter { !known.contains($0) && !$0.hasPrefix(SafetyCopies.prefix) && !halfWritten.contains($0) }
        let files = regularFiles(under: appSupport)
        let row = try libraryRow()
        let information = files.filter { $0.hasPrefix("library/") }
        var found = new.sorted().map { "app folder: \($0): a new name without a rule" }
        if halfWritten.count > kills { found.append("app folder: \(halfWritten.count) half written files after \(kills) kills") }
        guard isFinished else { return found }
        for folder in ["staging", "recovery"] {
            let left = files.count { $0.hasPrefix(folder + "/") }
            if left > 0 { found.append("app folder: \(left) files are left in \(folder)") }
        }
        // Album writes the file before the row that names it. A kill in between leaves one that goes nowhere.
        let isCurrentThere = row?.informationName.map { information.contains("library/\($0).json.age") } ?? false
        if !isCurrentThere || information.count > 1 + kills {
            found.append("app folder: \(information.count) files with library information")
        }
        return found
    }

    /// Small copies that Album worked on when it was killed.
    func halfMadeCopies() throws -> Int {
        let queue = try DatabaseQueue(path: config.catalogURL.path)
        defer { try? queue.close() }
        return try queue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM localCopy WHERE state = 'interrupted'") ?? 0 }
    }

    /// Each small copy that the catalog calls ready is there, and it is the one of its photo.
    private func smallCopyProblems() throws -> [String] {
        let queue = try DatabaseQueue(path: config.catalogURL.path)
        defer { try? queue.close() }
        let hashes = try queue.read {
            try String.fetchAll($0, sql: "SELECT contentHash FROM asset WHERE id IN (SELECT assetID FROM localCopy WHERE state = 'ready')")
        }
        let missing = hashes.count {
            !StandInCopies.isCopy(LocalCopies.url(appSupport: appSupport, contentHash: $0, kind: .photo), $0)
        }
        return missing > 0 ? ["\(missing) small copies are not there"] : []
    }

    private var facts: UpdateFacts {
        let now = clock.now()
        return UpdateFacts(
            days: 1 + Int(now.timeIntervalSince(firstDay) / 86_400), kills: kills, halfMade: kills, since: firstDay, until: now)
    }

    /// The steps of this version, one after the other, on copies of the old catalog.
    func problemsOfTheSteps() throws -> (steps: [String], problems: [String]) {
        try CatalogComparison.problemsOfTheSteps(from: before, in: root)
    }

    /// Every difference to the old rows, with those that are allowed.
    func changes() throws -> [String] { try CatalogComparison.differences(from: before, to: config.catalogURL) }

    /// `isCopy`: it is a copy of the library data, made while the engine worked.
    func catalogProblems(_ file: URL, isCopy: Bool = false) throws -> [String] {
        var facts = facts
        if isCopy { (facts.halfMade, facts.madeAgain) = (facts.halfMade + 1, kills > 0) }
        var found = try CatalogComparison.differences(from: before, to: file, rules: AllowedInAnUpdate.rules, facts: facts)
            + CatalogComparison.differencesToThisVersion(file)
        let queue = try DatabaseQueue(path: file.path)
        defer { try? queue.close() }
        try queue.read { db in
            if try String.fetchOne(db, sql: "PRAGMA integrity_check") != "ok" { found.append("the catalog is damaged") }
            if try !Row.fetchAll(db, sql: "PRAGMA foreign_key_check").isEmpty { found.append("rows name rows that are not there") }
        }
        return found
    }

    /// The old catalog lies next to the new one, whole. After a stop there can be a second copy, with the migrations that had
    /// ended.
    func safetyCopyProblems(isFirstStart: Bool = false) throws -> [String] {
        let names = try FileManager.default.contentsOfDirectory(atPath: appSupport.path).filter { $0.hasPrefix(SafetyCopies.prefix) }
        guard !names.isEmpty, !isFirstStart || names == ["\(SafetyCopies.prefix)\(Catalog.schemaVersion).sqlite"] else {
            return ["safety copies: \(names.count)"]
        }
        return try names.flatMap { name in
            let copy = appSupport.appendingPathComponent(name)
            let lost = try CatalogComparison.differences(
                from: before, to: copy, rules: isFirstStart ? UpdateRules() : AllowedInAnUpdate.onlyMigrated)
            return (lost + (isFirstStart ? try CatalogComparison.differences(from: copy, to: before) : [])).map { "safety copy: \($0)" }
        }
    }

    /// The counts that the app shows, asked as the app asks, against what the old tables say.
    func seenProblems() throws -> [String] {
        let (old, new) = (try seenBefore(), try seenNow())
        return old.keys.sorted().filter { old[$0] != new[$0] }.map { "\($0): \(old[$0] ?? 0) before, \(new[$0] ?? 0) now" }
    }

    func seenBefore() throws -> [String: Int] {
        let catalog = try Catalog.openReadOnly(path: before)
        defer { try? catalog.close() }
        return try catalog.database.read { db in
            try [
                "photos and videos": "asset WHERE deletedAt IS NULL",
                "in Recently Deleted": "asset WHERE deletedAt IS NOT NULL AND purgedAt IS NULL",
                "favourites": "asset WHERE deletedAt IS NULL AND isFavourite = 1",
                "originals on this Mac": "asset WHERE localPath IS NOT NULL",
                "edits": "edit", "albums": "collection", "faces": "face",
                "photos in albums": "assetCollection JOIN asset ON asset.id = assetID WHERE deletedAt IS NULL",
            ].mapValues { try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \($0)") ?? 0 }
        }.merging(["people": catalog.people().count + catalog.hiddenPeople().count]) { $1 }
    }

    private func seenNow() throws -> [String: Int] {
        let catalog = try Catalog.openReadOnly(path: config.catalogURL)
        defer { try? catalog.close() }
        let (assets, albums) = (try catalog.allAssets(), try catalog.collections())
        return try [
            "photos and videos": catalog.count(SearchQuery()),
            "in Recently Deleted": catalog.recentlyDeletedCount(),
            "favourites": catalog.count(SearchQuery(tokens: [.favourites])),
            "originals on this Mac": assets.count { $0.localPath.map(FileManager.default.fileExists(atPath:)) ?? false },
            "edits": assets.count { try $0.id.flatMap(catalog.edit(assetID:)) != nil },
            "albums": albums.count, "photos in albums": albums.reduce(0) { $0 + $1.count },
            "faces": catalog.faceCount(), "people": catalog.people().count + catalog.hiddenPeople().count,
        ]
    }

    private func placeProblems(isFinished: Bool) throws -> [String] {
        var found: [String] = []
        for place in places {
            let id = place.settings.id
            found += place.problems(permitted: try permittedUploads(at: id), mayRepeat: kills > 0 || place.lostAnAnswer)
            // What the catalog believes to be there is there.
            let objects = place.objects
            let missing = try Self.verifiedObjects(in: config.catalogURL, at: id).count { objects[$0.key] != $0.value }
            if missing > 0 { found.append("\(id): \(missing) objects that the catalog calls verified are not there") }
            found += try (newObjectProblems(place) + newPhotoObjectProblems(place)).map { "\(id): \($0)" }
            let unsafe = isFinished ? try photosWithoutBackup(at: id) : 0
            if unsafe > 0 { found.append("\(id): \(unsafe) photos have no complete backup") }
            // The newest copy of the library data opens with the daily key, and has the library.
            guard let newest = place.uploads.filter({ $0.hasPrefix("catalog/") }).max() else { continue }
            let copy = root.appendingPathComponent("copy-\(UUID().uuidString).sqlite")
            defer { try? FileManager.default.removeItem(at: copy) }
            try Age.decrypt(file: place.file(newest), to: copy, identities: [daily])
            found += try catalogProblems(copy, isCopy: true).map { "\(id), catalog copy: \($0)" }
        }
        let new = places.map { Set($0.objects.keys).subtracting($0.old.keys) }
        if isFinished, Set(new).count > 1 { found.append("the places did not get the same objects") }
        if trashed.withLock({ $0 }) > 0 { found.append("something had to go to the Trash") }
        let videos = videosMade.withLock { $0 }
        if videos > 0 { found.append("\(videos) small videos were made") }
        return found
    }

    /// The two objects that Album 2 did not have: each says what it must, and only the keys of this library open it.
    private func newObjectProblems(_ place: RehearsalPlace) throws -> [String] {
        let (row, uploads) = (try libraryRow(), place.uploads)
        let information = uploads.filter { $0.hasPrefix(LibraryInformation.prefix) }.count { name in
            guard let row, let read = try? LibraryInformation.open(Data(contentsOf: place.file(name)), remoteKey: name, daily: daily)
            else { return true }
            return (read.format, read.requiredFormat, read.number) != (1, 1, 1) || read.libraryID != row.libraryID
                || read.activeMac != .init(id: row.macID, name: Self.nameOfThisMac)
                || [read.dailyRecipient, read.recoveryRecipient] != config.recipients
        }
        let keys = uploads.filter { $0.hasPrefix(KeyObjects.paperPrefix) }.count { name in
            let file = try? Age.decrypt(Data(contentsOf: place.file(name)), identities: [recovery])
            return file.flatMap(KeyObjects.identity)?.bech32 != daily.bech32
        }
        return (information > 0 ? ["library information that is not right"] : [])
            + (keys > 0 ? ["the paper key does not open the daily key"] : [])
    }

    /// The new objects of the photos. The daily key opens each of them and so does the paper key, each one alone, and it is what the
    /// catalog calls it: the small copy of its photo, its original, or the details file about it.
    private func newPhotoObjectProblems(_ place: RehearsalPlace) throws -> [String] {
        let names = Set(place.uploads.filter { RemoteLayout.folder(ofRemoteKey: $0) != nil })
        guard !names.isEmpty else { return [] }
        let catalog = try Catalog.openReadOnly(path: config.catalogURL)
        defer { try? catalog.close() }
        let jobs = Dictionary(
            try catalog.allJobs().filter { $0.destinationID == place.settings.id }.map { ($0.remoteKey, $0) }, uniquingKeysWith: { $1 })
        var closed = [0, 0], wrong: Set<String> = []
        for name in names {
            for (index, key) in [daily, recovery].enumerated() {
                let plain = root.appendingPathComponent("plain-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: plain) }
                do { try Self.open(place.file(name), with: key, to: plain) } catch {
                    closed[index] += 1
                    continue
                }
                if try !isRight(plain, for: jobs[name], in: catalog) { wrong.insert(name) }
            }
        }
        return [
            (closed[0], "new objects of photos that the daily key does not open"),
            (closed[1], "new objects of photos that the paper key does not open"),
            (wrong.count, "new objects of photos that have something else in them"),
        ].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }
    }

    /// Small files in memory: `Age.decrypt(file:)` waits for the disk each time, and these are some hundred.
    private static func open(_ file: URL, with key: AgeIdentity, to plain: URL) throws {
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size < 1 << 20 else { return try Age.decrypt(file: file, to: plain, identities: [key]) }
        try Age.decrypt(Data(contentsOf: file), identities: [key]).write(to: plain)
    }

    private func isRight(_ plain: URL, for job: UploadJob?, in catalog: Catalog) throws -> Bool {
        guard let job, let id = job.assetID, let asset = try catalog.asset(id: id) else { return false }
        switch job.role {
        case .original: return try sha256Hex(of: plain) == asset.contentHash
        case .editing: return try Data(contentsOf: plain) == Data(StandInCopies.text(asset.contentHash).utf8)
        case .sidecar: return try isRight(details: Data(contentsOf: plain), of: asset, id: id, in: catalog)
        default: return false
        }
    }

    /// Field by field, and not against a `Sidecar` that the product makes from the same row.
    private func isRight(details: Data, of asset: Asset, id: Int64, in catalog: Catalog) throws -> Bool {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let read = try? decoder.decode(Sidecar.self, from: details) else { return false }
        let source = try asset.aiSourceID.flatMap { try catalog.asset(id: $0)?.remoteID }
        let (albums, subjects) = (try catalog.collections(assetID: id), try catalog.subjects(assetID: id))
        // The file has whole seconds.
        let isSameSecond = abs(read.captureDate.timeIntervalSince(asset.captureDate)) < 1
        let settings = read.settings
        let texts: [(String?, String?)] = [
            (read.contentHash, asset.contentHash), (read.originalName, asset.originalName), (read.camera.model, asset.cameraModel),
            (read.camera.serial, asset.cameraSerial), (read.lens, asset.lensModel), (read.aiPrompt, asset.aiPrompt), (read.aiSource, source),
        ]
        let numbers: [(Int?, Int?)] = [
            (read.schema, 1), (Int(read.byteSize), Int(asset.byteSize)), (read.timeZoneOffsetSeconds, asset.timeZoneOffsetSeconds),
            (settings.iso, asset.iso), (settings.pixelWidth, asset.pixelWidth), (settings.pixelHeight, asset.pixelHeight),
        ]
        let fractions: [(Double?, Double?)] = [
            (settings.focalLength, asset.focalLength), (settings.aperture, asset.aperture), (settings.shutterSeconds, asset.shutterSeconds),
            (settings.durationSeconds, asset.durationSeconds),
        ]
        return isSameSecond && read.kind == asset.kind && (read.isFavourite ?? false) == asset.isFavourite
            && texts.allSatisfy { $0 == $1 } && numbers.allSatisfy { $0 == $1 } && fractions.allSatisfy { $0 == $1 }
            && Set(read.collections) == Set(albums) && Set(read.subjects) == Set(subjects)
    }

    /// Photos and videos without a verified original and the details file next to it in this place. One in Recently Deleted needs
    /// none. An AI edit that waits for its editor is not left out: each start ends that wait.
    private func photosWithoutBackup(at place: String) throws -> Int {
        let queue = try DatabaseQueue(path: config.catalogURL.path)
        defer { try? queue.close() }
        return try queue.read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM asset a WHERE a.deletedAt IS NULL AND a.purgedAt IS NULL AND NOT EXISTS (
                  SELECT 1 FROM uploadJob o JOIN uploadJob d ON d.assetID = o.assetID AND d.destinationID = o.destinationID
                  WHERE o.assetID = a.id AND o.destinationID = ? AND o.role = 'original' AND o.status = 'verified'
                    AND d.role = 'sidecar' AND d.status = 'verified' AND d.remoteKey = replace(o.remoteKey, '.age', '.json.age'))
                """, arguments: [place]) ?? 0
        }
    }

    /// The names of the new rows in `uploadJob` that a rule allows.
    private func permittedUploads(at place: String) throws -> Set<String> {
        try CatalogComparison.attached(before, config.catalogURL, facts: facts) { db in
            Set(try String.fetchAll(db, sql: """
                SELECT n.remoteKey FROM new.uploadJob n WHERE n.destinationID = ? AND n.id NOT IN (SELECT id FROM old.uploadJob)
                  AND (\(CatalogComparison.any(AllowedInAnUpdate.newJobs.map(\.when))))
                """, arguments: [place]))
        }
    }

    /// How many rows each new table has, for the report.
    func newRows() throws -> [String: Int] {
        try CatalogComparison.attached(before, config.catalogURL) { db in
            let old = try CatalogComparison.tables(db, of: "old")
            return try Dictionary(uniqueKeysWithValues: CatalogComparison.tables(db, of: "new").filter { !old.contains($0) }.map {
                ($0, try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM new.\"\($0)\"") ?? 0)
            })
        }
    }

    private static func settingsFiles(_ config: EngineConfig) throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: [config.configURL, config.wrappedKeyURL].map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
    }

    /// The same settings, places and keys on this Mac, no limit for the originals, and the folder that somebody made is as it
    /// was.
    private func settingsProblems() throws -> [String] {
        let keys = [daily.bech32, Self.unreadable]
        let keysNow = try [vault, refusingVault].map { try $0.secret(account: KeyVault.dailyIdentityAccount) }
        return (keysNow == keys ? [] : ["a key in the keychain changed"])
            + (try Self.settingsFiles(config) == settingsBefore ? [] : ["the settings or the key file changed"])
            + (hadLimit ? ["the originals on this Mac have a limit"] : [])
            + (try folder.files() == folderBefore ? [] : ["the given folder changed"])
    }

    func fileProblems() async throws -> [String] { try await checksums.problems(in: library, before: filesBefore) }
    var originals: Int { checksums.digests.count }
}

extension Engine {
    /// The chores of this hour are done but for the purge, which waits until a place says who is active.
    var waitsForAnAnswerToPurge: Bool { recovery.removalsWait && !knowsWhoIsActive }
}

extension Rehearsal {
    /// The most memory that this process ever had, in megabytes.
    static func peakMemory() -> Int {
        var info = rusage_info_v4()
        let answer = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0) }
        }
        return answer == 0 ? Int(info.ri_lifetime_max_phys_footprint >> 20) : 0
    }
}
