import Foundation
import GRDB
import SQLite3
@testable import RollCore
import XCTest

/// The engine (in RollHelper) and the app open the same catalog at the same time. A connection that finds
/// the file locked waits for the other one (`Catalog.busyTimeout`) instead of failing with "database is
/// locked".
final class CatalogBusyTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "roll-busy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// A raw SQLite connection (GRDB does not leave a transaction open across calls) that runs `sql`, which
    /// ends in an open exclusive transaction, and commits it after `seconds` on another thread.
    private func holdLock(_ path: URL, sql: String, releaseAfter seconds: Double) throws {
        var handle: OpaquePointer?
        guard sqlite3_open(path.path, &handle) == SQLITE_OK, let handle else {
            throw DatabaseError(message: "cannot open \(path.path)")
        }
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else {
            let message = String(cString: sqlite3_errmsg(handle))
            sqlite3_close(handle)
            throw DatabaseError(message: message)
        }
        let box = HandleBox(handle)
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) {
            sqlite3_exec(box.handle, "COMMIT", nil, nil, nil)
            sqlite3_close(box.handle)
        }
    }

    func testTheEngineWaitsForAnotherConnectionInsteadOfFailing() throws {
        let path = folder.appending(path: "catalog.sqlite")
        try holdLock(
            path, sql: "PRAGMA journal_mode = WAL; CREATE TABLE other (x INTEGER); BEGIN EXCLUSIVE; INSERT INTO other VALUES (1)",
            releaseAfter: 0.5)

        let started = Date()
        let catalog = try Catalog(path: path)
        XCTAssertGreaterThan(Date().timeIntervalSince(started), 0.3, "the open waited for the lock")
        XCTAssertEqual(try catalog.search(SearchQuery()).count, 0)
    }

    func testTheAppWaitsForAnotherConnectionInsteadOfFailing() throws {
        let path = folder.appending(path: "catalog.sqlite")
        _ = try Catalog(path: path)
        // A writer in rollback-journal mode blocks readers while it holds its lock.
        try holdLock(
            path, sql: "PRAGMA journal_mode = DELETE; BEGIN EXCLUSIVE; CREATE TABLE other (x INTEGER)",
            releaseAfter: 0.5)

        let started = Date()
        let catalog = try Catalog.openReadOnly(path: path)
        XCTAssertEqual(try catalog.search(SearchQuery()).count, 0)
        XCTAssertGreaterThan(Date().timeIntervalSince(started), 0.3, "the read waited for the lock")
    }
}

private struct HandleBox: @unchecked Sendable {
    let handle: OpaquePointer
    init(_ handle: OpaquePointer) { self.handle = handle }
}
