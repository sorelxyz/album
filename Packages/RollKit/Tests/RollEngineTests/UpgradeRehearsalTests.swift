import Foundation
import GRDB
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import XCTest

/// An update does not harm an existing library. The rehearsal takes a copy of a real one, starts the engine of this version on
/// it with two places that only play a backup, and compares everything: rows, files, objects and what the app shows.
///
/// It is skipped unless `ROLL_REHEARSAL` names such a copy; `scripts/rehearse-update.sh` says how to make one and runs this.
/// `SmallUpgradeRehearsalTests` runs the same scenes on a small library in the normal suite.
final class UpgradeRehearsalTests: XCTestCase {
    func testTheUpdateHarmsNothing() async throws { try await RehearsalScenes.update(.given(), self) }
    func testAStopOfTheUpdateEndsInTheSameLibrary() async throws { try await RehearsalScenes.stopsOfTheUpdate(.given(), self) }
    /// As many stops as fit into two minutes, spread evenly, and never fewer than `leastStops`.
    func testAStopOfTheFirstStartEndsInTheSameLibrary() async throws {
        try await RehearsalScenes.stopsOfTheFirstStart(.given(), self, most: 32, time: .seconds(120))
    }
    func testAKeychainThatRefusesChangesNothing() async throws { try await RehearsalScenes.refusingKeychain(.given(), self) }
    func testNoOriginalLeavesInAYear() async throws { try await RehearsalScenes.year(.given(), self) }
    func testAPlaceThatIsAwayGetsItsObjectsLater() async throws { try await RehearsalScenes.placeAway(.given(), self) }
    func testAnUploadThatFailsOnceComesOnce() async throws { try await RehearsalScenes.failingUploads(.given(), self) }
    func testAPhotoThatNobodyKnowsIsAdded() async throws { try await RehearsalScenes.unknownPhoto(.given(), self) }
    func testTheOldHelperKeepsTheLibraryAsItIs() async throws { try await RehearsalScenes.oldHelper(.given(), self) }
    func testTheNewDigestSendsNoCatalogCopy() async throws { try await RehearsalScenes.digest(.given(), self) }
}

final class SmallUpgradeRehearsalTests: XCTestCase {
    func testTheUpdateHarmsNothing() async throws { try await RehearsalScenes.update(.small(self), self) }
    func testAStopOfTheUpdateEndsInTheSameLibrary() async throws { try await RehearsalScenes.stopsOfTheUpdate(.small(self), self) }
    /// Every moment.
    func testAStopOfTheFirstStartEndsInTheSameLibrary() async throws {
        try await RehearsalScenes.stopsOfTheFirstStart(.small(self), self)
    }
    func testAKeychainThatRefusesChangesNothing() async throws { try await RehearsalScenes.refusingKeychain(.small(self), self) }
    func testNoOriginalLeavesInAYear() async throws { try await RehearsalScenes.year(.small(self), self) }
    func testAPlaceThatIsAwayGetsItsObjectsLater() async throws { try await RehearsalScenes.placeAway(.small(self), self) }
    func testAnUploadThatFailsOnceComesOnce() async throws { try await RehearsalScenes.failingUploads(.small(self), self) }
    func testAPhotoThatNobodyKnowsIsAdded() async throws { try await RehearsalScenes.unknownPhoto(.small(self), self) }
    func testTheOldHelperKeepsTheLibraryAsItIs() async throws { try await RehearsalScenes.oldHelper(.small(self), self) }
    func testTheNewDigestSendsNoCatalogCopy() async throws { try await RehearsalScenes.digest(.small(self), self) }
}

/// The scenes. Their messages have counts only, also when they fail.
enum RehearsalScenes {
    /// The first start of the new version and two more days.
    static func update(_ folder: RehearsalFolder, _ test: XCTestCase) async throws {
        let rehearsal = try Rehearsal(folder, test)
        let (steps, problems) = try rehearsal.problemsOfTheSteps()
        XCTAssertEqual(problems, [])
        XCTAssertFalse(steps.isEmpty)
        let memoryBefore = Rehearsal.peakMemory()
        let times = try await rehearsal.start()
        let memory = Rehearsal.peakMemory()
        XCTAssertEqual(try rehearsal.safetyCopyProblems(isFirstStart: true), [])
        try await rehearsal.pass(days: [1.1, 1.1])
        XCTAssertEqual(try rehearsal.problemsWithoutFiles(), [])
        let watch = ContinuousClock.now
        let files = try await rehearsal.fileProblems()
        XCTAssertEqual(files, [])
        let reading = ContinuousClock.now - watch
        for place in rehearsal.places {
            for prefix in [LibraryInformation.prefix, KeyObjects.paperPrefix] {
                XCTAssertEqual(place.uploads.count { $0.hasPrefix(prefix) }, 1, "\(place.settings.id) \(prefix)")
            }
            XCTAssertGreaterThan(place.uploads.count { $0.hasPrefix("catalog/") }, 0, "\(place.settings.id): a copy of the library data")
        }

        // The script reads this line, so it goes out in one piece: nothing of the other output stream comes in between.
        fflush(nil)
        print("Rehearsal of the update to \(Catalog.schemaVersion): \(rehearsal.originals) originals")
        fflush(nil)
        print("  the steps, each one alone: \(steps.joined(separator: ", "))")
        print("  first start: the library was open after \(times.opening), everything was done after \(times.atRest)")
        print("  peak memory of this process: \(memoryBefore) MB before, \(memory) MB after the first start")
        print("  the app shows: \(list(try rehearsal.seenBefore()))")
        print("  all originals were read again in \(reading)")
        print("  changed old tables: \(try rehearsal.changes().filter { !$0.contains("without a rule") }.joined(separator: ", "))")
        print("  new tables: \(list(try rehearsal.newRows()))")
        for place in rehearsal.places {
            print("  \(place.settings.id) (\(place.settings.kind.rawValue)), \(place.old.count) old objects: \(place.summary.joined(separator: ", "))")
        }
    }

    private static func list(_ counts: [String: Int]) -> String {
        counts.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", ")
    }

    /// Album ends before, in the middle of and after the migrations.
    static func stopsOfTheUpdate(_ folder: RehearsalFolder, _ test: XCTestCase) async throws {
        let rehearsal = try Rehearsal(folder, test)
        let images = try rehearsal.imagesOfTheUpdate()
        let migrations = try images.map(rehearsal.migrations)
        let (old, all) = (migrations[0].count, Migrations.migrator.migrations.count)
        XCTAssertEqual(
            images.map(\.moment),
            ["before the update, with a long log", "after the safety copy"] + Array(repeating: "before the end of a migration", count: all - old)
                + ["after the migrations", "with a quarter of the writes", "with half of the writes"])
        XCTAssertEqual(migrations.dropLast(2).map(\.count), [old, old] + Array(old...all))
        XCTAssertTrue(migrations.suffix(2).allSatisfy { $0.count < all }, "the cut writes are not all there")
        for image in images { try await startAgain(rehearsal, from: image) }
        let files = try await rehearsal.fileProblems()
        XCTAssertEqual(files, [])
        print("Rehearsal of a stop of the update: \(images.count) moments, with \(migrations.map { $0.count - old }) of \(all - old) migrations")
    }

    /// A rehearsal of the stops that tried fewer says nothing.
    static let leastStops = 8

    /// One of each kind in turn, until `time` is over. The first `least` are tried also when that takes longer. How many of each
    /// kind were tried?
    static func tryInTurn<Stop>(
        _ kinds: [[Stop]], least: Int = leastStops, time: Duration, _ attempt: (Stop) async throws -> Void
    ) async rethrows -> [Int] {
        let watch = ContinuousClock.now
        var tried = kinds.map { _ in 0 }
        for turn in 0..<(kinds.map(\.count).max() ?? 0) {
            for (index, kind) in kinds.enumerated() where turn < kind.count {
                guard !areEnough(tried, least: least) || ContinuousClock.now - watch < time else { return tried }
                try await attempt(kind[turn])
                tried[index] += 1
            }
        }
        return tried
    }

    static func areEnough(_ tried: [Int], least: Int = leastStops) -> Bool { tried.reduce(0, +) >= least && !tried.contains(0) }

    /// Album ends at a request to a place, while the first start does its work. `most` images of each kind are made, and as
    /// many are tried as `time` allows, but at least `leastStops`.
    static func stopsOfTheFirstStart(
        _ folder: RehearsalFolder, _ test: XCTestCase, most: Int = .max, time: Duration = .seconds(3600)
    ) async throws {
        let rehearsal = try Rehearsal(folder, test)
        let (images, moments) = try await rehearsal.imagesOfTheFirstStart(most: most)
        XCTAssertGreaterThan(images[0].count, 10)
        XCTAssertGreaterThan(images[1].count, 10)
        var tried: [String] = []
        var sentAgain = 0
        let orders = images.map { kind in Rehearsal.spread(kind.count).map { kind[$0] } }
        let counts = try await tryInTurn(orders, time: time) { image in
            try await startAgain(rehearsal, from: image)
            tried.append(image.moment)
            if rehearsal.places.contains(where: { $0.sentAgain > 0 }) { sentAgain += 1 }
        }
        XCTAssertTrue(areEnough(counts), "not enough stops: \(counts), and \(leastStops) are the least")
        let files = try await rehearsal.fileProblems()
        XCTAssertEqual(files, [])
        if most == .max { XCTAssertEqual(tried.count, moments, "every moment") }
        print("Rehearsal of a stop of the first start: \(tried.count) of \(moments) moments, \(sentAgain) times the same bytes came again")
        for (moment, times) in Dictionary(grouping: tried, by: { $0 }).mapValues(\.count).sorted(by: { $0.key < $1.key }) {
            print("  \(moment): \(times)")
        }
    }

    /// The next start after a stop ends in the same library, with one of each new object. The files are read once, at the end.
    private static func startAgain(_ rehearsal: Rehearsal, from image: Rehearsal.Image) async throws {
        try await rehearsal.goBack(to: image)
        try await rehearsal.start(quietFor: .milliseconds(200))
        let problems = try rehearsal.problemsWithoutFiles()
        XCTAssertEqual(problems, [], image.moment)
        for place in rehearsal.places {
            for prefix in [LibraryInformation.prefix, KeyObjects.paperPrefix] {
                XCTAssertEqual(place.names(prefix).count, 1, "\(image.moment), \(place.settings.id) \(prefix)")
            }
        }
        // A small copy that was half made waits for a day, and then it is made.
        guard try rehearsal.halfMadeCopies() > 0 else { return }
        try await rehearsal.pass(days: [1.1])
        XCTAssertEqual(try rehearsal.halfMadeCopies(), 0, image.moment)
        let later = try rehearsal.problemsWithoutFiles()
        XCTAssertEqual(later, [], "\(image.moment), a day later")
    }

    /// macOS gives neither the passwords of the places nor the daily key: nothing is sent or asked, and no old row or file
    /// changes. (Album writes down what waits for the places.) When macOS gives them again, the update ends as always.
    static func refusingKeychain(_ folder: RehearsalFolder, _ test: XCTestCase) async throws {
        let rehearsal = try Rehearsal(folder, test)
        for _ in 0..<2 {
            try await rehearsal.start(keychainAnswers: false, until: .chores)
            XCTAssertEqual(rehearsal.places.flatMap(\.summary), [], "no place was asked for anything")
            rehearsal.clock.advance(days: 1.1)
        }
        XCTAssertEqual(try rehearsal.problemsWithoutFiles(isFinished: false), [])
        let waiting = try rehearsal.newRows()
        try await rehearsal.start()
        let problems = try await rehearsal.problems()
        XCTAssertEqual(problems, [])
        print("Rehearsal of a keychain that refuses: 2 starts, no request to a place; new rows: \(list(waiting))")
    }

    /// "Keep all originals" stays on, whatever the old settings say about days and gigabytes, also when everything else
    /// would let an original go: a recovery test that passed, small copies, and months without a use.
    static func year(_ folder: RehearsalFolder, _ test: XCTestCase) async throws {
        let problems = try await problemsAfterAYear(folder, test)
        XCTAssertEqual(problems, [])
        print("Rehearsal of a year: no original left")
    }

    static func problemsAfterAYear(
        _ folder: RehearsalFolder, _ test: XCTestCase, change: (Rehearsal) throws -> Void = { _ in }
    ) async throws -> [String] {
        let rehearsal = try Rehearsal(folder, test, lastsAYear: true)
        try change(rehearsal)
        try await rehearsal.start()
        try await rehearsal.noteRecoveryTest()
        for days in [1.1, 30, 100, 120, 115] {
            try await rehearsal.pass(days: [days])
            // A test counts for 180 days, so the user makes a new one on the way.
            try await rehearsal.checkRecoveryTestCounts()
            try await rehearsal.noteRecoveryTest()
        }
        return try await rehearsal.problems()
    }

    /// One place does not answer during the first start and a day later. The other one gets no photo twice for it, and the
    /// first one gets everything when it is back.
    static func placeAway(_ folder: RehearsalFolder, _ test: XCTestCase) async throws {
        for away in 0..<2 {
            let rehearsal = try Rehearsal(folder, test)
            rehearsal.places[away].behave(.isAway)
            for _ in 0..<2 {
                try await rehearsal.start(until: .chores)
                XCTAssertEqual(try rehearsal.problemsWithoutFiles(isFinished: false), [], "while a place is away")
                rehearsal.clock.advance(days: 1.1)
            }
            let place = rehearsal.places[away]
            XCTAssertEqual(place.uploads, [])
            XCTAssertTrue(place.requests.contains(.noAnswer))
            let other = rehearsal.places[1 - away].summary.filter { $0.hasPrefix("upload") }
            place.behave(.answers)
            try await rehearsal.start()
            let problems = try await rehearsal.problems()
            XCTAssertEqual(problems, [])
            print("Rehearsal without \(place.settings.id): the other place got \(other.joined(separator: ", ")); all is there when it is back")
        }
    }

    /// Each upload fails once: before a byte arrives, or after all of them. It is tried again, and each object is there once.
    static func failingUploads(_ folder: RehearsalFolder, _ test: XCTestCase) async throws {
        for manner in [RehearsalPlace.Manner.refusesOnce, .losesAnswerOnce] {
            let rehearsal = try Rehearsal(folder, test)
            for place in rehearsal.places { place.behave(manner) }
            try await rehearsal.start(until: .chores)
            var starts = 1
            while try rehearsal.hasOpenUploads(), starts < 12 {
                rehearsal.clock.advance(days: 0.1)
                try await rehearsal.start(until: .chores)
                starts += 1
            }
            rehearsal.clock.advance(days: 0.1)
            try await rehearsal.start()
            let problems = try await rehearsal.problems()
            XCTAssertEqual(problems, [])
            print("Rehearsal of uploads that fail once (\(manner)): \(starts + 1) starts")
            for place in rehearsal.places { print("  \(place.settings.id): \(place.summary.joined(separator: ", "))") }
        }
    }

    /// Both places have a complete photo that the library does not know. Album takes it for a photo of another Mac: it reads
    /// the details file, adds the photo and brings its original. No old photo is touched.
    static func unknownPhoto(_ folder: RehearsalFolder, _ test: XCTestCase) async throws {
        let rehearsal = try Rehearsal(folder, test)
        try rehearsal.addPhotoThatNobodyKnows()
        try await rehearsal.start()
        let problems = try await rehearsal.problems()
        let old = try rehearsal.seenBefore()
        let (originals, photos) = (old["originals on this Mac"] ?? 0, old["photos and videos"] ?? 0)
        XCTAssertEqual(problems, [
            "asset: 1 new rows", "assetSearch: 1 new rows", "sqlite_sequence.seq: 1 rows changed", "uploadJob: 4 new rows",
            "originals on this Mac: \(originals) before, \(originals + 1) now", "photos and videos: \(photos) before, \(photos + 1) now",
            "hot: 2 downloads of a photo or a catalog copy", "files: 1 added",
        ])
        print("Rehearsal of a photo that nobody knows: it is in the library now, and nothing else changed")
    }

    /// The library is as it was at the last copy of Album 2, and the state file says so in the form of Album 2. The first start
    /// stores the form of this version, and no copy of the library data goes to a place because of it. The first change sends one.
    static func digest(_ folder: RehearsalFolder, _ test: XCTestCase) async throws {
        let rehearsal = try Rehearsal(folder, test)
        try rehearsal.nothingChangedSinceTheLastCopy()
        let problems = try await daysWithoutAChange(rehearsal)
        XCTAssertEqual(problems, [])
        try await rehearsal.makeOneMoreFavourite()
        try await rehearsal.pass(days: [1.1])
        XCTAssertEqual(rehearsal.places.map { $0.uploads.count { $0.hasPrefix("catalog/") } }, [1, 1], "the first change")
        // The copy in each place has that change, and nothing else is another than before.
        let (later, favourites) = (try await rehearsal.problems(), try rehearsal.seenBefore()["favourites"] ?? 0)
        let changed = "asset.isFavourite: 1 rows changed"
        XCTAssertEqual(
            later, [changed, "favourites: \(favourites) before, \(favourites + 1) now"]
                + rehearsal.places.map { "\($0.settings.id), catalog copy: \(changed)" })
        print("Rehearsal of the new digest: no catalog copy in 3 days without a change, and one after the first change")
    }

    /// Without small copies: their uploads would be a change of the library.
    static func daysWithoutAChange(_ rehearsal: Rehearsal) async throws -> [String] {
        rehearsal.makesCopies = false
        try await rehearsal.start()
        let first = try rehearsal.problemsWithoutFiles()
        try await rehearsal.pass(days: [1.1, 1.1])
        return try first + rehearsal.problemsWithoutFiles() + rehearsal.places.compactMap { place in
            let copies = place.uploads.count { $0.hasPrefix("catalog/") }
            return copies > 0 ? "\(place.settings.id): \(copies) catalog copies, and nothing changed" : nil
        }
    }

    /// The old helper still has the library when the new version starts.
    static func oldHelper(_ folder: RehearsalFolder, _ test: XCTestCase) async throws {
        let rehearsal = try Rehearsal(folder, test)
        try await rehearsal.startWhileTheOldHelperRuns()
        try await rehearsal.start()
        let problems = try await rehearsal.problems()
        XCTAssertEqual(problems, [])
    }
}

/// The checks of the rehearsal see each kind of harm. Without this, a rehearsal that finds nothing would say nothing.
final class RehearsalCheckTests: XCTestCase {
    // MARK: - Rows

    func testACatalogThatOnlyGainedAMigrationIsTheSame() throws {
        let (old, new) = try twoCatalogs()
        _ = try Catalog(path: new)
        XCTAssertEqual(try CatalogComparison.differences(from: old, to: new, rules: AllowedInAnUpdate.rules), [])
        XCTAssertEqual(try CatalogComparison.differences(from: old, to: new, rules: AllowedInAnUpdate.onlyMigrated), [])
    }

    func testEveryChangeOfAnOldRowIsFound() throws {
        for (sql, found) in [
            ("UPDATE asset SET iso = COALESCE(iso, 0) + 1 WHERE id = 1", "asset.iso: 1 rows changed"),
            // The same number, but another kind of value.
            ("UPDATE edit SET recipe = CAST(recipe AS BLOB)", "edit.recipe: 1 rows changed"),
            // SQLite compares the names of albums without upper and lower case.
            ("UPDATE collection SET name = upper(name) WHERE id = 1", "collection.name: 1 rows changed"),
            ("UPDATE asset SET deletedAt = NULL WHERE purgedAt IS NULL", "asset.deletedAt: 1 rows changed"),
            ("DELETE FROM assetPerson WHERE rowid = (SELECT MIN(rowid) FROM assetPerson)", "assetPerson: 1 rows gone"),
            ("DELETE FROM assetSearch WHERE rowid = 1", "assetSearch: 1 rows gone"),
            ("INSERT INTO assetCollection VALUES (9, 1, '2026-12-25')", "assetCollection: 1 new rows"),
            ("DROP TABLE edit", "edit: the table is gone"),
            ("ALTER TABLE face DROP COLUMN quality", "face.quality: the column is gone"),
        ] {
            let (old, new) = try twoCatalogs()
            try change(new, sql)
            let differences = try CatalogComparison.differences(from: old, to: new, rules: AllowedInAnUpdate.rules)
            XCTAssertEqual(differences, [found], sql)
        }
    }

    /// `before` was so in the old catalog too. The new one has everything from the migrations, and then `sql` runs on it.
    private func differencesAfter(_ sql: String, before: String = "", facts: UpdateFacts = UpdateFacts()) throws -> [String] {
        let (old, new) = try twoCatalogs()
        for file in [old, new] { try change(file, before) }
        try Catalog(path: new).close()
        try change(new, sql)
        return try CatalogComparison.differences(from: old, to: new, rules: AllowedInAnUpdate.rules, facts: facts)
    }

    /// Nobody looks at a new table or a new column that has no line in the rules.
    func testEverythingNewNeedsALine() throws {
        for (sql, found) in [
            ("CREATE TABLE later (id INTEGER PRIMARY KEY)", ["later: a new table without a rule, 0 rows"]),
            ("ALTER TABLE asset ADD COLUMN later TEXT", ["asset.later: a new column without a rule"]),
            ("UPDATE asset SET lastUsedAt = '2026-12-26' WHERE id = 1", ["asset.lastUsedAt: 1 rows with a value that is not right"]),
            ("INSERT INTO leavingOriginal VALUES (1, '/x', '2026-12-26')", ["leavingOriginal: 1 rows, 0 is the most"]),
            ("INSERT INTO damagedOriginal VALUES (1, '2026-12-26')", ["damagedOriginal: 1 rows, 0 is the most"]),
            ("INSERT INTO placeCheck VALUES ('hot', '2026-12-26')", ["placeCheck: 1 rows, 0 is the most"]),
            ("INSERT INTO recoveryItem (assetID, state) VALUES (1, 'fill')", ["recoveryItem: 1 rows, 0 is the most"]),
            ("INSERT INTO shareItem VALUES ('a', 1, 1, 'x', NULL)", ["shareItem: 1 rows, 0 is the most"]),
            ("INSERT INTO grdb_migrations VALUES ('later')", ["grdb_migrations: 1 new rows"]),
            ("ALTER TABLE localCopy ADD COLUMN later TEXT", ["localCopy.later: a new column without a rule"]),
            ("INSERT INTO refusedRemoval VALUES (1, '2026-12-26', 1)", ["refusedRemoval: 1 rows, 0 is the most"]),
            ("INSERT INTO shareEncode VALUES (1, 1)", ["shareEncode: 1 rows, 0 is the most"]),
        ] { XCTAssertEqual(try differencesAfter(sql), found, sql) }
    }

    /// A row in a new table is right only when each of its values is.
    func testEachValueInANewTableIsLookedAt() throws {
        let (library, mac) = (UUID().uuidString.lowercased(), UUID().uuidString.lowercased())
        let day = "2026-12-26 10:00:00.000"
        let facts = UpdateFacts(since: try XCTUnwrap(date("2026-12-26 09:00:00")), until: try XCTUnwrap(date("2026-12-26 11:00:00")))
        // What this version of Album writes, with one value that is another.
        let rows: [(table: String, right: [String: String], wrong: [(String, String)])] = [
            ("libraryInfo", [
                "id": "1", "libraryID": "'\(library)'", "macID": "'\(mac)'", "macName": "'Rehearsal'",
                "hardware": "'\(sha256Hex(Data()))'", "createdAt": "'\(day)'", "knownDeletionID": "0",
            ], [
                ("libraryID", "'a'"), ("macID", "'\(library)'"), ("macName", "NULL"), ("hardware", "NULL"), ("createdAt", "'2026-12-25'"),
                ("recoveredAt", "'\(day)'"), ("dailyRecipient", "'age1a'"), ("recoveryRecipient", "'age1b'"), ("isLoaded", "0"),
                ("mustClaim", "1"), ("claimName", "'000002-aaaa'"), ("informationName", "'000002-aaaa'"), ("informationName", "'000001-aaaa'"),
                ("knownDeletionID", "1"), ("knownDeletionID", "4"), ("unknownFiles", "1"), ("seenCopy", "'catalog/a'"),
                ("seenCopyTurn", "'000001-aaaa'"), ("seenInformation", "'000001-aaaa'"), ("loadedDigest", "'2:a'"),
            ]),
            ("catalogCopy", ["remoteKey": "(SELECT MAX(remoteKey) FROM uploadJob WHERE role = 'snapshot')", "lastDeletionID": "4", "takenAt": "'\(day)'"], [
                ("remoteKey", "'catalog/roll-1'"), ("lastDeletionID", "0"), ("lastDeletionID", "5"), ("takenAt", "'2026-12-27'"),
            ]),
            ("localCopy", [
                "assetID": "1", "state": "'ready'", "version": "\(EditingCopy.version)", "build": "'\(RollBuild.current)'", "updatedAt": "'\(day)'",
                "byteCount": "30", "interruptions": "0",
            ], [
                // A video, and a photo in Recently Deleted.
                ("assetID", "9"), ("assetID", "4"), ("version", "\(EditingCopy.version + 1)"), ("reason", "'x'"), ("build", "NULL"),
                ("attempts", "1"), ("nextAttemptAt", "'\(day)'"), ("updatedAt", "'2026-12-25'"), ("hasOwnLook", "1"),
                ("byteCount", "NULL"), ("byteCount", "0"), ("interruptions", "1"),
            ]),
        ]
        for (table, right, wrong) in rows {
            func insert(_ values: [String: String]) -> String {
                let names = values.keys.sorted()
                return "INSERT INTO \(table) (\(names.joined(separator: ", "))) VALUES (\(names.map { values[$0]! }.joined(separator: ", ")))"
            }
            XCTAssertEqual(try differencesAfter(insert(right), facts: facts), [], table)
            for (column, value) in wrong {
                XCTAssertEqual(
                    try differencesAfter(insert(right.merging([column: value]) { $1 }), facts: facts),
                    ["\(table).\(column): 1 rows with a value that is not right"], "\(column) = \(value)")
            }
        }
    }

    /// A purge may delete in the places only what a copy of the library data there knows as deleted. The newest copy of Album 2 is
    /// from 21:39:34, and it is not known if the purge in the same second was before it.
    func testTheKnownRemovalIsTheOneOfTheNewestCopy() throws {
        for (purge, known) in [("21:39:33.900", 4), ("21:39:34.000", 0), ("21:39:35.000", 0)] {
            for id in [0, 3, 4, 5] {
                let found = try differencesAfter(
                    "INSERT INTO libraryInfo (id, libraryID, macID, createdAt, knownDeletionID) VALUES (1, 'a', 'b', '2026-12-26', \(id))",
                    before: "UPDATE asset SET purgedAt = '2026-12-24 \(purge)' WHERE purgedAt IS NOT NULL")
                XCTAssertEqual(found.contains { $0.hasPrefix("libraryInfo.knownDeletionID") }, id != known, "\(id) after a purge at \(purge)")
            }
        }
    }

    private func date(_ text: String) throws -> Date? {
        try DatabaseQueue().read { try Date.fetchOne($0, sql: "SELECT ?", arguments: [text]) }
    }


    /// A trigger can change rows later, and without its index a rule for unique values is gone.
    func testEveryChangeOfADefinitionIsFound() throws {
        for (sql, found) in [
            ("CREATE TRIGGER later AFTER INSERT ON asset BEGIN DELETE FROM edit; END", ["trigger later: new, without a rule"]),
            ("CREATE VIEW later AS SELECT 1", ["view later: new, without a rule"]),
            ("CREATE INDEX later ON asset (iso)", ["index later: new, without a rule"]),
            ("CREATE TRIGGER later AFTER INSERT ON share BEGIN DELETE FROM edit; END", ["trigger later: new, without a rule"]),
            ("DROP INDEX asset_on_captureDate", ["index asset_on_captureDate: gone"]),
            ("DROP INDEX asset_on_captureDate; CREATE INDEX asset_on_captureDate ON asset (iso)", ["index asset_on_captureDate: another definition"]),
            ("""
                CREATE TABLE kept AS SELECT rowid AS number, * FROM assetSearch; DROP TABLE assetSearch;
                CREATE VIRTUAL TABLE assetSearch USING fts5(originalName, place, lens, camera, subjects, collections, people);
                INSERT INTO assetSearch (rowid, originalName, place, lens, camera, subjects, collections, people) SELECT * FROM kept;
                DROP TABLE kept
                """, ["table assetSearch: another definition"]),
        ] { XCTAssertEqual(try differencesAfter(sql), found, sql) }
    }

    /// The steps of the update come from the code. So a step that somebody adds later is checked like the others.
    func testEachStepOfTheUpdateIsChecked() throws {
        let (old, _) = try twoCatalogs()
        let known = try CatalogComparison.problemsOfTheSteps(from: old, in: old.deletingLastPathComponent())
        XCTAssertEqual(known.problems, [])
        XCTAssertEqual(known.steps.first, "m6-recovery")
        XCTAssertEqual(known.steps.last, Catalog.schemaVersion)
        for (sql, found) in [
            ("CREATE TABLE more (id INTEGER PRIMARY KEY, x); CREATE INDEX more_on_x ON more (x)", []),
            ("ALTER TABLE asset ADD COLUMN more INTEGER NOT NULL DEFAULT 0; ALTER TABLE share ADD COLUMN more TEXT", []),
            ("CREATE TABLE more (id INTEGER PRIMARY KEY); INSERT INTO more VALUES (1)", ["later: more: 1 rows, 0 is the most"]),
            ("UPDATE asset SET isFavourite = 0", ["later: asset.isFavourite: 1 rows changed"]),
            ("DELETE FROM edit", ["later: edit: 1 rows gone"]),
            ("INSERT INTO placeCheck VALUES ('hot', '2026-12-26')", ["later: placeCheck: 1 new rows"]),
            ("ALTER TABLE face DROP COLUMN quality", ["later: face.quality: the column is gone"]),
            ("CREATE INDEX more ON asset (iso)", ["later: index more: new, without a rule"]),
            ("CREATE TRIGGER more AFTER INSERT ON share BEGIN DELETE FROM edit; END", ["later: trigger more: new, without a rule"]),
        ] {
            var migrator = Migrations.migrator
            migrator.registerMigration("later") { try $0.execute(sql: sql) }
            let (steps, problems) = try CatalogComparison.problemsOfTheSteps(
                from: old, in: old.deletingLastPathComponent(), migrator: migrator)
            XCTAssertEqual(steps, known.steps + ["later"])
            XCTAssertEqual(problems, found, sql)
        }
    }

    /// An update gives the same tables, indexes and migrations as a new library.
    func testACatalogOfThisVersionIsKnown() throws {
        let (_, new) = try twoCatalogs()
        XCTAssertTrue(try CatalogComparison.differencesToThisVersion(new).contains("the migrations are not those of this version"))
        try Catalog(path: new).close()
        XCTAssertEqual(try CatalogComparison.differencesToThisVersion(new), [])
        // The comparison with the old catalog cannot know that this one is missing.
        try change(new, "DROP INDEX localCopy_on_state; CREATE TRIGGER later AFTER INSERT ON asset BEGIN DELETE FROM edit; END")
        XCTAssertEqual(try CatalogComparison.differencesToThisVersion(new), [
            "trigger later: not as in an empty catalog of this version", "index localCopy_on_state: not as in an empty catalog of this version",
        ].sorted { $0.split(separator: " ")[1] < $1.split(separator: " ")[1] })
    }

    /// Of a small copy that was half made when Album was killed, the catalog says "interrupted".
    func testAHalfMadeCopyNeedsAKill() throws {
        let row = """
            INSERT INTO localCopy (assetID, state, version, build, updatedAt, nextAttemptAt, interruptions)
            VALUES (1, 'interrupted', \(EditingCopy.version), '\(RollBuild.current)', '2026-12-26', '2026-12-27', 1)
            """
        XCTAssertEqual(try differencesAfter(row), ["localCopy.state: 1 rows with a value that is not right"])
        XCTAssertEqual(try differencesAfter(row, facts: UpdateFacts(halfMade: 1)), [])
        // It is made again a day later, and says so until it is there. Only a copy of the library data from that moment has this.
        let again = row.replacingOccurrences(of: "'2026-12-27', 1)", with: "NULL, 2)")
        XCTAssertEqual(try differencesAfter(again, facts: UpdateFacts(halfMade: 1, madeAgain: true)), [])
        XCTAssertEqual(
            try differencesAfter(again, facts: UpdateFacts(halfMade: 1)), ["localCopy.interruptions: 1 rows with a value that is not right"])
    }

    /// Each new upload has the name, the role and the number of an object that an update may send.
    func testANewUploadNeedsALineToo() throws {
        func job(_ asset: String, _ role: String, _ key: String) -> String {
            """
            INSERT INTO uploadJob (assetID, role, destinationID, remoteKey, localFile, byteCount, sha256Hex, crc64, status, attempts, updatedAt)
            VALUES (\(asset), '\(role)', 'hot', \(key), '', 1, '', 0, 'verified', 0, '2026-12-26');
            """
        }
        func copy(_ asset: Int, _ ending: String = ".edit.age") -> String {
            job("\(asset)", "editing", """
                (SELECT replace(remoteKey, '.age', '\(ending)') FROM uploadJob
                 WHERE assetID = \(asset) AND role = 'original' AND destinationID = 'hot')
                """)
        }
        let held = "UPDATE asset SET aiHeld = 1 WHERE id = 10; DELETE FROM uploadJob WHERE assetID = 10;"
        let id = "cfw4y821fm8envgksde1fvnvk8", name = "2025/06/\(id)"
        func pair(_ name: String) -> String { job("10", "original", "'\(name).age'") + job("10", "sidecar", "'\(name).json.age'") }
        let first = pair(name)
        for (before, after, found) in [
            ("", job("NULL", "library", "'library/000001-aaaa.json.age'") + job("NULL", "key", "'keys/recovery-daily-a1b2c3d4.age'")
                + job("NULL", "snapshot", "'catalog/roll-20261226-100000-aaaa.sqlite.age'"), 0),
            // The second information says that another Mac had the library.
            ("", job("NULL", "library", "'library/000002-aaaa.json.age'"), 1),
            ("", job("NULL", "snapshot", "'catalog/roll-1.sqlite.age'"), 1),
            ("", job("NULL", "library", "'library/1'") + job("NULL", "library", "'library/2'"), 2),
            ("", job("NULL", "snapshot", "'catalog/roll-1'") + job("NULL", "snapshot", "'catalog/roll-2'"), 2),
            ("", job("NULL", "key", "'keys/daily-identity-a.age'"), 1),
            // Another file had the name.
            ("", job("NULL", "key", "'keys/recovery-daily-a1b2c3d4-2.age'"), 1),
            ("", job("NULL", "library", "'2026/12/x.age'"), 1),
            // A photo that has its backup is never sent again.
            ("", job("1", "original", "'2026/12/x.age'"), 1),
            // The first backup of an AI edit whose editor was open, but not one of a deleted edit, and not two of them.
            (held, first, 0),
            (held + "UPDATE asset SET deletedAt = '2026-12-24' WHERE id = 10", first, 2),
            ("DELETE FROM uploadJob WHERE assetID = 10", first, 2),
            (held, first + job("10", "original", "'2026/12/y.age'"), 2),
            // In the folder of the month in which it was taken, there: this one is from the evening of May 31, or the first of June.
            (held, pair("2025/07/\(id)"), 2),
            (held, pair("2025/06/aaaaaaaaaaaaaaaaaaaaaaaaaa"), 2),
            (held, job("10", "original", "'\(name).json.age'") + job("10", "sidecar", "'\(name).age'"), 2),
            (held + "UPDATE asset SET captureDate = '2025-05-31 23:30:00.000', timeZoneOffsetSeconds = 3600 WHERE id = 10", first, 0),
            (held + "UPDATE asset SET captureDate = '2025-06-01 00:30:00.000', timeZoneOffsetSeconds = -3600 WHERE id = 10", first, 2),
            // One editing copy of each photo, under the name of its original.
            ("", copy(1) + copy(2), 0),
            ("", copy(1) + job("1", "editing", "'2026/12/x.edit.age'"), 2),
            ("", copy(1, ".other.age"), 1),
            ("", copy(4), 1),
            ("", copy(9), 1),
        ] {
            XCTAssertEqual(
                try differencesAfter(after, before: before), found == 0 ? [] : ["uploadJob: \(found) new rows"], before + after)
        }
    }

    /// SQLite writes down the last number of each table that numbers its rows by itself. A number that moved without a row is a
    /// row that came and went.
    func testTheNumbersOfOtherTablesStay() throws {
        for (sql, found) in [
            // A row that came and went.
            ("UPDATE sqlite_sequence SET seq = seq + 1 WHERE name = 'uploadJob'", ["sqlite_sequence.seq: 1 rows changed"]),
            ("UPDATE sqlite_sequence SET seq = seq - 1 WHERE name = 'uploadJob'", ["sqlite_sequence.seq: 1 rows changed"]),
            ("UPDATE sqlite_sequence SET seq = seq + 1 WHERE name IN ('asset', 'face')", ["sqlite_sequence.seq: 2 rows changed"]),
            ("DELETE FROM sqlite_sequence WHERE name = 'asset'", ["sqlite_sequence: 1 rows gone"]),
            ("INSERT INTO sqlite_sequence (name, seq) VALUES ('cardFile', 7)", ["sqlite_sequence: 1 new rows"]),
            ("INSERT INTO sqlite_sequence (name, seq) VALUES ('keyRemoval', 7)", ["sqlite_sequence: 1 new rows"]),
        ] { XCTAssertEqual(try differencesAfter(sql), found, sql) }
    }

    /// Another process can have the catalog for a moment.
    func testTheComparisonWaitsForAWriter() throws {
        let (old, new) = try twoCatalogs()
        var configuration = Configuration()
        configuration.allowsUnsafeTransactions = true
        let writer = try DatabaseQueue(path: new.path, configuration: configuration)
        try writer.writeWithoutTransaction { try $0.execute(sql: "PRAGMA journal_mode = DELETE; BEGIN EXCLUSIVE") }
        let done = expectation(description: "the writer is done")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
            try? writer.writeWithoutTransaction { try $0.execute(sql: "COMMIT") }
            done.fulfill()
        }
        XCTAssertEqual(try CatalogComparison.differences(from: old, to: new), [])
        wait(for: [done], timeout: 5)
        try writer.close()
    }

    func testAnAllowedChangeIsOnlyTheOneThatIsNamed() throws {
        let rules = UpdateRules(changes: [
            AllowedChange(table: "asset", column: "iso", when: "o.iso = 100 AND n.iso = 200", reason: "a test"),
        ])
        let (old, new) = try twoCatalogs()
        for file in [old, new] { try change(file, "UPDATE asset SET iso = CASE id WHEN 1 THEN 100 WHEN 2 THEN NULL ELSE 50 END") }
        try change(new, "UPDATE asset SET iso = 200 WHERE id = 1")
        XCTAssertEqual(try CatalogComparison.differences(from: old, to: new, rules: rules), [])
        XCTAssertEqual(try CatalogComparison.differences(from: old, to: new), ["asset.iso: 1 rows changed"])
        // Nothing (NULL) is no permission.
        try change(new, "UPDATE asset SET iso = 200 WHERE id IN (2, 3)")
        XCTAssertEqual(try CatalogComparison.differences(from: old, to: new, rules: rules), ["asset.iso: 2 rows changed"])
    }

    // MARK: - Nothing real

    func testAPathOutsideTheCloneIsRefused() throws {
        let root = URL(fileURLWithPath: "/tmp/rehearsal-root")
        let (_, file) = try twoCatalogs()
        XCTAssertThrowsError(try NothingReal.check(catalog: file, root: root))
        try change(file, "UPDATE asset SET localPath = replace(localPath, '/OLDROOT', '\(root.path)')")
        XCTAssertThrowsError(try NothingReal.check(catalog: file, root: root), "the files of the uploads")
        try change(file, "UPDATE uploadJob SET localFile = replace(localFile, '/OLDROOT', '\(root.path)')")
        XCTAssertNoThrow(try NothingReal.check(catalog: file, root: root))
        for path in [
            "/Users/somebody/Pictures/Roll Library/2026/12/a.jpg", "\(root.path)-other/a.jpg", "\(root.path)/../a.jpg",
            "file:///Users/somebody/a.jpg",
        ] {
            let (_, bad) = try twoCatalogs()
            try change(bad, "UPDATE asset SET localPath = NULL; UPDATE uploadJob SET localFile = '\(root.path)/x'")
            XCTAssertNoThrow(try NothingReal.check(catalog: bad, root: root))
            try change(bad, "UPDATE asset SET localPath = '\(path)' WHERE id = 3")
            XCTAssertThrowsError(try NothingReal.check(catalog: bad, root: root), path)
            // In any column of any table: a later version can keep a path somewhere else.
            try change(bad, "UPDATE asset SET localPath = NULL, aiPrompt = '\(path)'")
            XCTAssertThrowsError(try NothingReal.check(catalog: bad, root: root), "\(path) in another column")
        }
    }

    func testARealPlaceOrKeychainIsRefused() throws {
        let root = URL(fileURLWithPath: "/tmp/rehearsal-root")
        let good = try Rehearsal.config(root: root, recipients: [])
        let service = NothingReal.keychainPrefix + "x"
        XCTAssertNoThrow(try NothingReal.check(config: good, keychain: service, root: root))
        XCTAssertThrowsError(try NothingReal.check(config: good, keychain: "app.roll.keys", root: root))
        XCTAssertThrowsError(try NothingReal.check(config: good, keychain: "app.roll", root: root))
        func refuses(_ what: String, _ change: (inout EngineConfig) -> Void) {
            var bad = good
            change(&bad)
            XCTAssertThrowsError(try NothingReal.check(config: bad, keychain: service, root: root), what)
        }
        refuses("a server") { $0.destinations[0].host = "backup.example.com" }
        refuses("no server") { $0.destinations[0].host = nil }
        refuses("another endpoint") { $0.destinations[1].endpoint = "https://s3.eu-west-par.io.cloud.ovh.net" }
        refuses("another bucket") { $0.destinations[1].bucket = "album" }
        refuses("a folder on this Mac") { $0.destinations[0] = DestinationSettings(id: "hot", kind: .local, path: "/Volumes/Disk") }
        refuses("a storage for shared albums") {
            $0.shareStorage = ShareStorageSettings(
                endpoint: "https://\(NothingReal.server)", region: "test", bucket: "links", accessKeyID: "x", publicAddress: "")
        }
        refuses("another library") { $0.libraryRoot = EngineConfig.defaultLibraryRoot }
        refuses("another app folder") { $0.appSupport = EngineConfig.defaultAppSupport }
    }

    func testTheFolderOfTheInstalledAlbumIsRefused() throws {
        for folder in [
            EngineConfig.defaultAppSupport, EngineConfig.defaultLibraryRoot, EngineConfig.defaultLibraryRoot.deletingLastPathComponent(),
            EngineConfig.defaultAppSupport.appendingPathComponent("rehearsal"), URL(fileURLWithPath: NSHomeDirectory()),
        ] {
            XCTAssertThrowsError(try NothingReal.check(folder: folder), folder.lastPathComponent)
        }
        XCTAssertNoThrow(try NothingReal.check(folder: URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Rehearsal")))
    }

    /// A folder whose library is a link would lead the engine to the real files.
    func testALinkInTheLibraryIsRefused() throws {
        let folder = try RehearsalFolder.small(self)
        let file = folder.library.appendingPathComponent("2025/06/P1011.JPG")
        let moved = folder.root.appendingPathComponent("elsewhere.jpg")
        try FileManager.default.moveItem(at: file, to: moved)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: moved)
        XCTAssertThrowsError(try Rehearsal(folder, self))
        try FileManager.default.removeItem(at: folder.library)
        try FileManager.default.createSymbolicLink(at: folder.library, withDestinationURL: OldLibrary.source.appendingPathComponent("Library"))
        XCTAssertThrowsError(try Rehearsal(folder, self))
    }

    func testAFolderThatIsNotCompleteIsRefused() throws {
        for (reason, harm) in [
            ("1 originals of the catalog are not in library/", { folder in
                try FileManager.default.removeItem(at: folder.library.appendingPathComponent("2025/06/P1011.JPG"))
            }),
            ("or have another checksum", { folder in
                let lines = try String(contentsOf: folder.checksums, encoding: .utf8).split(separator: "\n").dropFirst()
                try lines.joined(separator: "\n").write(to: folder.checksums, atomically: true, encoding: .utf8)
            }),
            ("1 files in library/ have no line in originals.sha256", { folder in
                try Data("x".utf8).write(to: folder.library.appendingPathComponent("2025/06/new.jpg"))
            }),
            ("catalog.sqlite-wal has changes", { folder in
                try Data("x".utf8).write(to: URL(fileURLWithPath: folder.catalog.path + "-wal"))
            }),
            ("catalog.sqlite-journal has changes", { folder in
                try Data("x".utf8).write(to: URL(fileURLWithPath: folder.catalog.path + "-journal"))
            }),
            ("engine-state.json is not in the folder", { folder in try FileManager.default.removeItem(at: folder.state) }),
            ("some uploads are not finished", { folder in
                try self.change(folder.catalog, "UPDATE uploadJob SET status = 'pending' WHERE id = 3")
            }),
            ("1 photos in Recently Deleted end their 30 days", { folder in
                try self.change(folder.catalog, """
                    UPDATE asset SET deletedAt = '2026-11-01 10:00:00.000' WHERE deletedAt IS NOT NULL AND purgedAt IS NULL
                    """)
            }),
        ] as [(String, (RehearsalFolder) throws -> Void)] {
            let folder = try RehearsalFolder.small(self)
            try harm(folder)
            XCTAssertThrowsError(try Rehearsal(folder, self), reason) { error in
                XCTAssertTrue((error as? RehearsalRefused)?.description.contains(reason) == true, "\(reason): \(error)")
            }
        }
    }

    // MARK: - The places and the files

    func testAPlaceRecordsWhatIsAskedOfIt() async throws {
        let folder = try temporaryFolder()
        let old = RehearsalPlace.Object(size: 5, sha256: sha256Hex(Data("photo".utf8)))
        let place = try RehearsalPlace(
            settings: Rehearsal.config(root: folder, recipients: []).destinations[1], old: ["2026/12/a.age": old], folder: folder)
        let file = folder.appendingPathComponent("new")
        try Data("other".utf8).write(to: file)
        func request(_ key: String) -> UploadRequest {
            UploadRequest(localFile: file, key: key, byteCount: 5, sha256Hex: sha256Hex(Data("other".utf8)), crc64: 0)
        }
        let connection = place.connect()
        do {
            try await connection.upload(request("2026/12/a.age"), resume: nil, saveResume: { _ in }, progress: { _ in })
            XCTFail("an object is never replaced")
        } catch { XCTAssertEqual(error as? DestinationError, .remoteFileChanged) }
        try await connection.upload(request("library/b"), resume: nil, saveResume: { _ in }, progress: { _ in })
        let isThere = try await connection.verify(request("library/b"))
        XCTAssertTrue(isThere)
        let isOther = try await connection.verify(request("2026/12/a.age"))
        XCTAssertFalse(isOther)
        let copy = folder.appendingPathComponent("copy")
        try await connection.download(key: "library/b", to: copy, progress: { _ in })
        XCTAssertEqual(try Data(contentsOf: copy), Data("other".utf8))
        do {
            try await connection.download(key: "2026/12/a.age", to: copy, progress: { _ in })
            XCTFail("a photo has no bytes here")
        } catch {}
        do {
            try await connection.delete(key: "2026/12/a.age")
            XCTFail("the place has a lock")
        } catch { XCTAssertEqual(error as? DestinationError, .locked(until: nil)) }
        let names = try await connection.list(prefix: "").map(\.key)
        XCTAssertEqual(names, ["2026/12/a.age", "library/b"])

        XCTAssertEqual(place.requests, [
            .replace("2026/12/a.age"), .upload("library/b"), .verify("library/b"), .verify("2026/12/a.age"), .download("library/b"),
            .download("2026/12/a.age"), .delete("2026/12/a.age"), .list(""),
        ])
        XCTAssertEqual(place.problems(permitted: ["library/b"]), [
            "cold: 1 requests to replace an object with other bytes", "cold: 1 requests to delete an object",
            "cold: 1 downloads of a photo or a catalog copy",
        ])
    }

    /// The same bytes again harm nothing, other bytes do. Only after a stop is there a reason for the first.
    func testAPlaceTellsTheSameBytesFromOtherBytes() async throws {
        let (place, send) = try placeAndUpload()
        try await send("library/1", "one")
        try await send("library/1", "one")
        XCTAssertEqual(place.problems(permitted: ["library/1"]), ["hot: 1 requests to send the same bytes again"])
        XCTAssertEqual(place.problems(permitted: ["library/1"], mayRepeat: true), [])
        do {
            try await send("library/1", "two")
            XCTFail("an object is never replaced")
        } catch { XCTAssertEqual(error as? DestinationError, .remoteFileChanged) }
        XCTAssertEqual(
            place.problems(permitted: ["library/1"], mayRepeat: true), ["hot: 1 requests to replace an object with other bytes"])
        try await send("2026/12/a.age", "one")
        XCTAssertEqual(place.problems(permitted: ["library/1"], mayRepeat: true).last, "hot: 1 uploads that no rule allows")
    }

    /// A kill or a lost answer is a reason to send a new object again, but never one that was there before the update.
    func testAnOldObjectIsNeverSentAgain() async throws {
        let (place, send) = try placeAndUpload()
        try place.put(Data("one".utf8), as: "2026/12/a.age")
        try await send("2026/12/a.age", "one")
        XCTAssertEqual(place.problems(permitted: [], mayRepeat: true), ["hot: 1 requests to send an old object again"])
        // Also when the place did not take it.
        place.behave(.refusesOnce)
        do { try await send("2026/12/a.age", "one") } catch {}
        XCTAssertEqual(place.problems(permitted: [], mayRepeat: true), ["hot: 2 requests to send an old object again"])
    }

    /// A real place is away at times, refuses an upload, or its answer gets lost.
    func testAPlaceCanFail() async throws {
        let (place, send) = try placeAndUpload()
        func fails(_ key: String) async -> Bool {
            do { try await send(key, "one") } catch { return true }
            return false
        }
        place.behave(.isAway)
        var failed = await fails("library/1")
        XCTAssertTrue(failed)
        do {
            _ = try await place.connect().list(prefix: "")
            XCTFail("the place is away")
        } catch {}
        XCTAssertEqual(place.requests, [.noAnswer, .noAnswer])
        place.behave(.refusesOnce)
        failed = await fails("library/1")
        XCTAssertTrue(failed && place.names("").isEmpty)
        failed = await fails("library/1")
        XCTAssertFalse(failed)
        place.behave(.losesAnswerOnce)
        failed = await fails("library/2")
        XCTAssertTrue(failed && place.names("") == ["library/1", "library/2"])
        failed = await fails("library/2")
        XCTAssertFalse(failed)
        XCTAssertEqual(place.sentAgain, 1)
    }

    /// An upload that a kill cut off comes again, and that is right: only what arrived counts. Wrong bytes count too.
    func testAnUploadThatDidNotArriveDoesNotCount() async throws {
        let (place, send) = try placeAndUpload()
        let missing = UploadRequest(
            localFile: place.file("gone"), key: "library/1", byteCount: 3, sha256Hex: sha256Hex(Data("one".utf8)),
            crc64: 0)
        do {
            try await place.connect().upload(missing, resume: nil, saveResume: { _ in }, progress: { _ in })
            XCTFail("there is no such file")
        } catch {}
        try await send("library/1", "one")
        XCTAssertEqual(place.problems(permitted: ["library/1"]), [])
        XCTAssertEqual(place.uploads, ["library/1"])

        let wrong = place.file("wrong")
        try Data("two".utf8).write(to: wrong)
        for _ in 0..<2 {
            do {
                try await place.connect().upload(
                    UploadRequest(localFile: wrong, key: "library/2", byteCount: 3, sha256Hex: missing.sha256Hex, crc64: 0),
                    resume: nil, saveResume: { _ in }, progress: { _ in })
                XCTFail("the bytes are wrong")
            } catch { XCTAssertEqual(error as? DestinationError, .verificationMismatch) }
        }
        XCTAssertEqual(place.problems(permitted: ["library/1", "library/2"]), ["hot: 1 objects sent twice"])
    }

    private func placeAndUpload() throws -> (RehearsalPlace, (_ key: String, _ text: String) async throws -> Void) {
        let folder = try temporaryFolder()
        let place = try RehearsalPlace(settings: Rehearsal.config(root: folder, recipients: []).destinations[0], old: [:], folder: folder)
        let file = folder.appendingPathComponent("new")
        return (place, { key, text in
            try Data(text.utf8).write(to: file)
            let request = UploadRequest(
                localFile: file, key: key, byteCount: Int64(text.utf8.count), sha256Hex: sha256Hex(Data(text.utf8)), crc64: 0)
            try await place.connect().upload(request, resume: nil, saveResume: { _ in }, progress: { _ in })
        })
    }

    func testTheChecksumsTellEveryChangeOfAFile() async throws {
        let folder = try RehearsalFolder.small(self)
        let list = try ChecksumList(folder.checksums)
        let before = regularFiles(under: folder.library)
        XCTAssertEqual(list.digests.count, 9)
        var problems = try await list.problems(in: folder.library, before: before)
        XCTAssertEqual(problems, [])
        let june = folder.library.appendingPathComponent("2025/06")
        try Data("x".utf8).write(to: june.appendingPathComponent("P1011.JPG"))
        try Data("x".utf8).write(to: june.appendingPathComponent("new"))
        try FileManager.default.removeItem(at: june.appendingPathComponent("P1012.JPG"))
        problems = try await list.problems(in: folder.library, before: before)
        XCTAssertEqual(problems, ["files: 1 added", "files: 1 removed", "files: 1 changed"])
    }

    /// An empty log says nothing, and the Finder's own files are not of the library.
    func testAFolderWithHarmlessFilesIsTaken() throws {
        let folder = try RehearsalFolder.small(self)
        try Data().write(to: URL(fileURLWithPath: folder.catalog.path + "-wal"))
        try Data("x".utf8).write(to: folder.library.appendingPathComponent(".DS_Store"))
        XCTAssertNoThrow(try Rehearsal(folder, self))
    }

    /// The settings are a file of Album 2, with nothing that came later.
    func testTheSettingsAreThoseOfAlbum2() throws {
        let text = Rehearsal.settings(root: URL(fileURLWithPath: "/tmp/rehearsal-root"), recipients: ["age1a", "age1b"])
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(keys.keys.sorted(), [
            "allowedCameraModels", "appSupport", "destinations", "evictionEnabled", "keepLocalDays", "libraryRoot", "localCacheBytes",
            "recipients", "uploadsPaused",
        ])
        let config = try JSONDecoder().decode(EngineConfig.self, from: Data(text.utf8))
        XCTAssertEqual(config.recipients, ["age1a", "age1b"])
        XCTAssertEqual([Int64(config.keepLocalDays), config.localCacheBytes], [30, 107_374_182_400])
        XCTAssertNil(config.originalsLimit)
        XCTAssertEqual(config.destinations.map(\.deleteLock), [nil, nil])
        XCTAssertEqual(config.destinations.map(\.needsDeleteKey), [false, true])
    }

    // MARK: - All of it

    /// A version that takes the old numbers for a limit: the originals leave, and the rehearsal of a year says so.
    func testALimitForTheOriginalsIsReported() async throws {
        let problems = try await RehearsalScenes.problemsAfterAYear(.small(self), self) { try $0.setLimitOfZero() }
        for harm in [
            "the originals on this Mac have a limit", "asset.localPath: 8 rows changed", "originals on this Mac: 9 before, 1 now",
            "files: 8 removed", "1 small videos were made",
        ] { XCTAssertTrue(problems.contains(harm), "\(harm) is not in \(problems)") }
    }

    /// Album 2 itself wrote the state file of the small library: its digest is the one that the rehearsal makes.
    func testTheDigestOfAlbum2IsTheOneInItsFile() throws {
        let folder = try RehearsalFolder.small(self, hasWaitingEdit: false)
        let written = try XCTUnwrap(EngineState.load(from: folder.state)?.snapshotFingerprint)
        XCTAssertEqual(try Album2.digest(of: folder.catalog), written)
        try change(folder.catalog, "UPDATE asset SET isFavourite = 1 WHERE id = 1")
        XCTAssertNotEqual(try Album2.digest(of: folder.catalog), written)
    }

    /// A version that does not know the digest of Album 2 takes the library for a changed one. The rehearsal says so.
    func testACatalogCopyBecauseOfTheDigestIsReported() async throws {
        let rehearsal = try Rehearsal(.small(self), self)
        try rehearsal.nothingChangedSinceTheLastCopy(digest: String(repeating: "0", count: 64))
        let problems = try await RehearsalScenes.daysWithoutAChange(rehearsal)
        XCTAssertEqual(problems, ["hot", "cold"].map { "\($0): 1 catalog copies, and nothing changed" })
    }

    /// The state file, the app folder and the new objects: everything has a rule.
    func testEverythingNextToTheLibraryNeedsALine() async throws {
        let rehearsal = try Rehearsal(.small(self), self)
        try await rehearsal.start()
        await rehearsal.quit()
        XCTAssertEqual(try rehearsal.problemsWithoutFiles(), [])

        let state = try rehearsal.stateNow()
        let library = try XCTUnwrap(state["library"] as? [String: Any]), active = try XCTUnwrap(library["active"] as? [String: Any])
        func with(_ values: [String: Any], in part: [String: Any]) -> [String: Any] { part.merging(values) { $1 } }
        for (field, value, isNew) in [
            ("snapshotFingerprint", with(["snapshotFingerprint": try Album2.digest(of: rehearsal.before)], in: state), false),
            ("lastSnapshotRun", with(["lastSnapshotRun": 9e9], in: state), false),
            ("openSince", with(["openSince": 1], in: state), false),
            ("later", with(["later": 1], in: state), true),
            ("shareSnapshotDue", with(["shareSnapshotDue": true], in: state), true),
            ("uncheckedDrives", with(["uncheckedDrives": ["hot"]], in: state), true),
            ("library.active", with(["library": with(["active": with(["macID": "a"], in: active)], in: library)], in: state), false),
            ("library.active", with(["library": with(["active": with(["requiredFormat": 2], in: active)], in: library)], in: state), false),
            ("library.lastTest", with(["library": with(["lastTest": 1], in: library)], in: state), false),
            ("library.message", with(["library": with(["message": "a"], in: library)], in: state), true),
            ("library.newPassphraseAt", with(["library": with(["newPassphraseAt": 1], in: library)], in: state), true),
            ("library.unheard", with(["library": with(["unheard": [["place": "hot"]]], in: library)], in: state), true),
        ] as [(String, [String: Any], Bool)] {
            try JSONSerialization.data(withJSONObject: value).write(to: rehearsal.config.stateURL)
            XCTAssertEqual(
                try rehearsal.problemsWithoutFiles(),
                ["engine-state.json: \(field): " + (isNew ? "a new field without a rule" : "a value that is not right")])
        }
        try JSONSerialization.data(withJSONObject: [String: Any]()).write(to: rehearsal.config.stateURL)
        XCTAssertEqual(try rehearsal.problemsWithoutFiles().count, 4)
        try JSONSerialization.data(withJSONObject: state).write(to: rehearsal.config.stateURL)

        for (name, found) in [
            ("later", "app folder: later: a new name without a rule"),
            (".dat.nosync1.a", "app folder: 1 half written files after 0 kills"), ("staging/a", "app folder: 1 files are left in staging"),
            ("recovery/a", "app folder: 1 files are left in recovery"), ("library/a", "app folder: 2 files with library information"),
        ] {
            let file = rehearsal.appSupport.appendingPathComponent(name)
            try Data("a".utf8).write(to: file)
            XCTAssertEqual(try rehearsal.problemsWithoutFiles(), [found])
            try FileManager.default.removeItem(at: file)
        }

        let place = rehearsal.places[0]
        for (prefix, found) in [
            (LibraryInformation.prefix, "hot: library information that is not right"),
            (KeyObjects.paperPrefix, "hot: the paper key does not open the daily key"),
        ] {
            let file = place.file(try XCTUnwrap(place.uploads.first { $0.hasPrefix(prefix) })), bytes = try Data(contentsOf: file)
            try Data("a".utf8).write(to: file)
            XCTAssertEqual(try rehearsal.problemsWithoutFiles(), [found])
            try bytes.write(to: file)
        }
        XCTAssertEqual(try rehearsal.problemsWithoutFiles(), [])
    }

    /// A new object of a photo that a key does not open, or that has something else in it. The small library has an AI edit that
    /// gets its first backup in the first start, so there is one of each kind.
    func testANewObjectOfAPhotoIsOpenedWithEachKey() async throws {
        let rehearsal = try Rehearsal(.small(self), self)
        try await rehearsal.start()
        await rehearsal.quit()
        XCTAssertEqual(try rehearsal.problemsWithoutFiles(), [])

        let (daily, paper) = (rehearsal.daily.recipient, rehearsal.recovery.recipient)
        for (index, id) in ["hot", "cold"].enumerated() {
            let place = rehearsal.places[index]
            let photos = place.uploads.filter { RemoteLayout.folder(ofRemoteKey: $0) != nil }
            let details = photos.filter { $0.hasSuffix(".json.age") }, copies = photos.filter { $0.hasSuffix(RemoteKeys.editingEnding) }
            let originals = photos.filter { !details.contains($0) && !copies.contains($0) }
            XCTAssertEqual([originals.count, details.count], [1, 1])
            for name in [originals[0], details[0], copies[0]] {
                let file = place.file(name), bytes = try Data(contentsOf: file)
                let plain = try Age.decrypt(bytes, identities: [rehearsal.recovery])
                // The text of another photo, and details that are right but for one field.
                var other = Data(StandInCopies.text(String(repeating: "0", count: 64)).utf8)
                if name == details[0] {
                    var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: plain) as? [String: Any])
                    fields["originalName"] = "OTHER.JPG"
                    other = try JSONSerialization.data(withJSONObject: fields)
                }
                for (data, keys, found) in [
                    (plain, [daily, paper], []),
                    (plain, [daily], ["\(id): 1 new objects of photos that the paper key does not open"]),
                    (plain, [paper], ["\(id): 1 new objects of photos that the daily key does not open"]),
                    (other, [daily, paper], ["\(id): 1 new objects of photos that have something else in them"]),
                ] as [(Data, [AgeRecipient], [String])] {
                    try Age.encrypt(data, recipients: keys).write(to: file)
                    XCTAssertEqual(try rehearsal.problemsWithoutFiles(), found, RehearsalPlace.kind(name))
                }
                try bytes.write(to: file)
            }
        }
        XCTAssertEqual(try rehearsal.problemsWithoutFiles(), [])
    }

    /// A version that forgets the first backup of an AI edit, in both places: they have the same objects, and each of them is right.
    /// Album would call the library safe, so only the count of the photos tells it.
    func testAPhotoWithoutABackupIsReported() async throws {
        let found = ["hot", "cold"].map { "\($0): 1 photos have no complete backup" }
        for (sql, problems) in [
            ("DELETE FROM uploadJob WHERE assetID = 10", found),
            ("UPDATE uploadJob SET status = 'cancelled' WHERE assetID = 10", found),
            // The wait for the editor never ends.
            ("DELETE FROM uploadJob WHERE assetID = 10; DELETE FROM localCopy WHERE assetID = 10; UPDATE asset SET aiHeld = 1 WHERE id = 10", found),
        ] {
            let rehearsal = try Rehearsal(.small(self), self)
            try await rehearsal.start()
            await rehearsal.quit()
            let catalog = try Catalog.openReadOnly(path: rehearsal.config.catalogURL)
            let names = Set(try catalog.jobs(assetID: 10).map(\.remoteKey))
            try catalog.close()
            for place in rehearsal.places { place.neverGot(names) }
            try change(rehearsal.config.catalogURL, sql)
            // The number of the last row belongs to the rows that are gone.
            try change(rehearsal.config.catalogURL, "UPDATE sqlite_sequence SET seq = (SELECT MAX(id) FROM uploadJob) WHERE name = 'uploadJob'")
            XCTAssertEqual(try rehearsal.problemsWithoutFiles(), problems, sql)
            // One in Recently Deleted needs no backup.
            try change(rehearsal.config.catalogURL, "UPDATE asset SET deletedAt = '2026-12-26 10:00:00.000' WHERE id = 10")
            XCTAssertFalse(try rehearsal.problemsWithoutFiles().contains { $0.contains("backup") }, sql)
        }
    }

    /// The rule of Album 2, on in an old file with numbers that leave no room, is no limit: it is off after the first start, and
    /// nothing else in the file changed.
    func testTheRuleOfAlbum2IsNoLimit() async throws {
        var rehearsal: Rehearsal?
        let problems = try await RehearsalScenes.problemsAfterAYear(.small(self), self) {
            try $0.turnOldRuleOn()
            rehearsal = $0
        }
        XCTAssertEqual(problems, ["the settings or the key file changed"])
        let settings = try XCTUnwrap(rehearsal).settingsNow()
        XCTAssertEqual(settings["evictionEnabled"] as? Bool, false)
        XCTAssertEqual([settings["localCacheBytes"], settings["keepLocalDays"]].map { $0 as? Int }, [0, 30])
        XCTAssertNil(settings["originalsLimit"])
        XCTAssertEqual((settings["destinations"] as? [Any])?.count, 2)
    }

    /// A stop at an upload, and a version that then sends other bytes under the same name.
    func testAStopOfTheFirstStartTellsHarm() async throws {
        let rehearsal = try Rehearsal(.small(self), self)
        let (images, moments) = try await rehearsal.imagesOfTheFirstStart()
        XCTAssertEqual(images.reduce(0) { $0 + $1.count }, moments)
        let image = try XCTUnwrap(images[0].first { $0.moment == "after: upload keys/ at hot" })
        for prefix in [KeyObjects.paperPrefix, ""] {
            try await rehearsal.goBack(to: image)
            if !prefix.isEmpty { rehearsal.places[0].changeBytes(under: prefix) }
            try await rehearsal.start(until: prefix.isEmpty ? .safe : .chores)
            let problems = try rehearsal.problemsWithoutFiles(isFinished: prefix.isEmpty)
            // Album can send the key once more then, under a name with a number, and no rule allows that either.
            if prefix.isEmpty { XCTAssertEqual(problems, []) } else {
                XCTAssertTrue(problems.contains("hot: 1 requests to replace an object with other bytes"), "\(problems)")
            }
            let isSentAgain = rehearsal.places[0].requests.contains { request in
                if case .again(let key) = request { key.hasPrefix(KeyObjects.paperPrefix) } else { false }
            }
            XCTAssertEqual(isSentAgain, prefix.isEmpty)
        }
    }

    /// When there are too many moments, those that stay are spread evenly.
    func testTheTriedMomentsAreSpread() async throws {
        XCTAssertEqual(Rehearsal.spread(5), [0, 4, 2, 1, 3])
        XCTAssertEqual(Rehearsal.spread(1), [0])
        XCTAssertEqual(Rehearsal.spread(0), [])
        let rehearsal = try Rehearsal(.small(self), self)
        let (images, moments) = try await rehearsal.imagesOfTheFirstStart(most: 8)
        XCTAssertGreaterThan(moments, 60)
        for kind in images { XCTAssertTrue((4...8).contains(kind.count), "\(kind.count)") }
    }

    /// On a slow Mac the time is over early, and the least number of stops is tried all the same.
    func testTooFewStopsAreNotEnough() async throws {
        let many = [Array(0..<20), Array(100..<120)]
        for (kinds, time, tried, isEnough) in [
            (many, .zero, [0, 100, 1, 101, 2, 102, 3, 103], true),
            (many, .seconds(3600), (0..<20).flatMap { [$0, 100 + $0] }, true),
            ([[1], many[1]], .zero, [1] + Array(100..<107), true),
            ([[], many[1]], .zero, many[1], false),
            ([[1, 2, 3], [4, 5, 6]], .seconds(3600), [1, 4, 2, 5, 3, 6], false),
            ([], .zero, [], false),
        ] as [([[Int]], Duration, [Int], Bool)] {
            var stops: [Int] = []
            let counts = await RehearsalScenes.tryInTurn(kinds, least: 8, time: time) { stops.append($0) }
            XCTAssertEqual(stops, tried)
            XCTAssertEqual(counts.reduce(0, +), tried.count)
            XCTAssertEqual(RehearsalScenes.areEnough(counts, least: 8), isEnough, "\(counts)")
        }
    }

    /// The next stop begins at its own time, also when the one before it waited for a day.
    func testAStopHasItsOwnTime() async throws {
        let rehearsal = try Rehearsal(.small(self), self)
        let image = try XCTUnwrap(rehearsal.imagesOfTheUpdate().first)
        rehearsal.clock.advance(days: 3)
        try await rehearsal.goBack(to: image)
        XCTAssertEqual(rehearsal.clock.now().timeIntervalSince(image.time), 0, accuracy: 60)
    }

    /// After an update that harmed nothing, somebody harms everything: the rehearsal tells each harm.
    func testARehearsalTellsEachHarm() async throws {
        let folder = try RehearsalFolder.small(self)
        let rehearsal = try Rehearsal(folder, self)
        try await rehearsal.start()
        await rehearsal.quit()
        var problems = try await rehearsal.problems()
        XCTAssertEqual(problems, [])

        try change(rehearsal.config.catalogURL, "UPDATE asset SET isFavourite = 0")
        problems = try await rehearsal.problems()
        XCTAssertEqual(problems, ["asset.isFavourite: 1 rows changed", "favourites: 1 before, 0 now"])

        let copy = rehearsal.appSupport.appendingPathComponent("catalog-before-\(Catalog.schemaVersion).sqlite")
        try change(copy, "DELETE FROM edit")
        problems = try await rehearsal.problems()
        XCTAssertTrue(problems.contains("safety copy: edit: 1 rows gone"), "\(problems)")
        try FileManager.default.removeItem(at: copy)
        problems = try await rehearsal.problems()
        XCTAssertTrue(problems.contains("safety copies: 0"), "\(problems)")

        let small = try XCTUnwrap(regularFiles(under: rehearsal.appSupport).first { $0.hasPrefix("editing/") })
        try FileManager.default.removeItem(at: rehearsal.appSupport.appendingPathComponent(small))
        try change(rehearsal.config.catalogURL, "CREATE VIEW later AS SELECT 1")
        problems = try await rehearsal.problems()
        for harm in [
            "1 small copies are not there", "view later: new, without a rule",
            "view later: not as in an empty catalog of this version",
        ] { XCTAssertTrue(problems.contains(harm), "\(harm) is not in \(problems)") }

        let original = rehearsal.library.appendingPathComponent("2025/06/P1011.JPG")
        try FileManager.default.removeItem(at: original)
        try Data("x".utf8).write(to: folder.root.appendingPathComponent("new"))
        try Data("{}".utf8).write(to: rehearsal.config.wrappedKeyURL)
        problems = try await rehearsal.problems()
        for harm in [
            "files: 1 removed", "originals on this Mac: 9 before, 8 now", "the settings or the key file changed", "the given folder changed",
        ] { XCTAssertTrue(problems.contains(harm), "\(harm) is not in \(problems)") }

        // And the engine gets no catalog that leads out of the clone, also not at a later start.
        try change(rehearsal.config.catalogURL, "UPDATE asset SET localPath = '/Users/somebody/a.jpg' WHERE id = 1")
        do {
            try await rehearsal.start()
            XCTFail("the engine started")
        } catch { XCTAssertTrue(error is RehearsalRefused, "\(error)") }
        XCTAssertNil(rehearsal.engine)
    }

    // MARK: - Helpers

    /// The catalog of Album 2 twice.
    private func twoCatalogs() throws -> (URL, URL) {
        let folder = try temporaryFolder()
        let files = ["old.sqlite", "new.sqlite"].map { folder.appendingPathComponent($0) }
        for file in files { try FileManager.default.copyItem(at: OldLibrary.source.appendingPathComponent("catalog.sqlite"), to: file) }
        return (files[0], files[1])
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rehearsal-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func change(_ file: URL, _ sql: String) throws {
        var configuration = Configuration()
        configuration.foreignKeysEnabled = false
        let queue = try DatabaseQueue(path: file.path, configuration: configuration)
        try queue.write { try $0.execute(sql: sql) }
        try queue.close()
    }
}
