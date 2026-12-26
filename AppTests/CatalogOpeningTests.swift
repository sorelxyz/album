import Foundation
import RollCore
import RollEngine
import SQLite3
import XCTest
@testable import Roll

@MainActor
final class CatalogOpeningTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "roll-catalog-opening-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testMissingFileIsAnEmptyLibrary() {
        guard case .missing = AppEnvironment.openCatalog(at: folder.appending(path: "catalog.sqlite")) else {
            return XCTFail("expected .missing")
        }
        let environment = AppEnvironment(paths: LibraryPaths(
            catalog: folder.appending(path: "catalog.sqlite"), thumbnails: folder.appending(path: "thumbs")))
        XCTAssertFalse(environment.hasCatalogFile)
        XCTAssertNil(environment.catalogError)
    }

    func testDamagedFileReportsTheError() throws {
        let url = folder.appending(path: "catalog.sqlite")
        try Data(repeating: 0x42, count: 8192).write(to: url)
        guard case .failed(let message) = AppEnvironment.openCatalog(at: url) else {
            return XCTFail("expected .failed")
        }
        XCTAssertFalse(message.isEmpty)

        let environment = AppEnvironment(paths: LibraryPaths(catalog: url, thumbnails: folder.appending(path: "thumbs")))
        XCTAssertFalse(environment.hasCatalogFile)
        XCTAssertEqual(environment.catalogError, message)
    }

    func testExistingCatalogOpens() throws {
        let url = folder.appending(path: "catalog.sqlite")
        let writer = try Catalog(path: url)
        guard case .opened = AppEnvironment.openCatalog(at: url) else {
            return XCTFail("expected .opened")
        }
        let environment = AppEnvironment(paths: LibraryPaths(catalog: url, thumbnails: folder.appending(path: "thumbs")))
        XCTAssertTrue(environment.hasCatalogFile)
        XCTAssertNil(environment.catalogError)
        withExtendedLifetime(writer) {}
    }

    // MARK: A catalog of the last version

    /// A real catalog of the version before (`m2-faces`), as the app finds it after an update, before the helper starts.
    private func oldCatalog() throws -> URL {
        let url = folder.appending(path: "catalog.sqlite")
        let old = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Packages/RollKit/Tests/OldCatalogs/m2-faces.sqlite")
        try FileManager.default.copyItem(at: old, to: url)
        return url
    }

    private func environment(_ url: URL) -> AppEnvironment {
        AppEnvironment(
            engine: PreviewEngine(), paths: LibraryPaths(catalog: url, thumbnails: folder.appending(path: "thumbs")))
    }

    /// The old helper still has the file open, as in the moment of an update.
    func testAnOldCatalogThatIsOpenWaits() throws {
        let url = try oldCatalog()
        var old: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &old), SQLITE_OK)
        defer { sqlite3_close(old) }
        XCTAssertEqual(sqlite3_exec(old, "SELECT count(*) FROM asset", nil, nil, nil), SQLITE_OK)
        XCTAssertFalse(Catalog.isAtRest(path: url))
        guard case .waiting = AppEnvironment.openCatalog(at: url) else { return XCTFail("expected .waiting") }
    }

    /// A catalog of this version that stands alone, as after a copy: SQLite does not open it for a reader.
    func testACatalogWaitsForItsEngine() async throws {
        let url = folder.appending(path: "catalog.sqlite")
        // Made and closed. SQLite on a Mac leaves the two files of an open catalog behind.
        _ = try Catalog(path: url)
        for end in ["-wal", "-shm"] { try? FileManager.default.removeItem(atPath: url.path + end) }
        XCTAssertTrue(Catalog.isAtRest(path: url))
        let environment = environment(url)
        XCTAssertTrue(environment.catalogWaits)
        XCTAssertNil(environment.catalogError)
        XCTAssertEqual(environment.backupWords.title, "Album is getting ready")
        // An engine that cannot start never opens it: the user reads why.
        let failed = AppEnvironment(engine: UnavailableEngine(reason: "No space left", catalogPath: url), paths: environment.paths)
        XCTAssertFalse(failed.catalogWaits)
        XCTAssertEqual(failed.catalogError, "No space left")
    }

    func testAnOldCatalogWaitsQuietly() async throws {
        let url = try oldCatalog()
        let before = try Data(contentsOf: url)
        guard case .waiting = AppEnvironment.openCatalog(at: url) else { return XCTFail("expected .waiting") }
        let environment = environment(url)
        XCTAssertTrue(environment.catalogWaits)
        XCTAssertNil(environment.catalogError)
        XCTAssertFalse(environment.hasCatalogFile)
        // An event of the engine does not turn it into an error or an empty library.
        environment.handleForTesting(.assetsChanged)
        XCTAssertTrue(environment.catalogWaits)
        XCTAssertNil(environment.catalogError)
        environment.stop()
        XCTAssertEqual(try Data(contentsOf: url), before, "the app only reads")

        // The pages say that the library gets ready.
        let library = LibraryViewController(environment: environment, query: SearchQuery())
        library.loadViewIfNeeded()
        library.show(LibraryContent())
        XCTAssertEqual(library.emptyTitle, "Getting your library ready")
        let search = SearchModel(environment: environment)
        search.open(reduceMotion: false)
        await search.settle()
        XCTAssertEqual(search.emptyMessage, "Getting your library ready.")
    }

    func testTheLibraryOpensByItselfAfterTheMigration() async throws {
        let url = try oldCatalog()
        let environment = environment(url)
        environment.start()
        defer { environment.stop() }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(environment.catalogWaits)
        let revision = environment.libraryRevision

        // The engine starts and migrates the file. It sends no event.
        let writer = try Catalog(path: url)
        for _ in 0..<250 where environment.catalogWaits { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(environment.catalogWaits)
        XCTAssertTrue(environment.hasCatalogFile)
        XCTAssertNil(environment.catalogError)
        XCTAssertGreaterThan(environment.libraryRevision, revision, "the pages read the catalog again")
        XCTAssertEqual(try environment.catalog.assetCount(), try writer.assetCount())
        XCTAssertGreaterThan(try environment.catalog.assetCount(), 0)
        for _ in 0..<250 where environment.albums.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(environment.albums.isEmpty)
    }

    func testThePreviewShowsTheCopyOfItsEngineWithTheThumbnailsOfTheSample() {
        let dev = ["ROLL_DEV_CATALOG": "/sample/catalog.sqlite"]
        let copy = URL(filePath: "/tmp/copy/catalog.sqlite")
        let shown = LibraryPaths.resolve(engineCatalog: copy, engineHasCopy: true, environment: dev)
        XCTAssertEqual(shown.catalog, copy)
        XCTAssertEqual(shown.thumbnails.path, "/sample/thumbs")
        XCTAssertEqual(LibraryPaths.resolve(engineCatalog: copy, environment: dev).catalog.path, "/sample/catalog.sqlite")
    }

    /// The Album that people use shows its own library, whatever the variables say.
    func testAReleaseBuildHasNoSampleLibrary() {
        let dev = ["ROLL_DEV_CATALOG": "/sample/catalog.sqlite", "ROLL_DEV_THUMBS": "/sample/pictures"]
        let own = URL(filePath: "/library/catalog.sqlite")
        let paths = LibraryPaths.resolve(engineCatalog: own, environment: dev, isDebug: false)
        XCTAssertEqual(paths.catalog, own)
        XCTAssertEqual(paths.thumbnails.path, "/library/thumbs")
        XCTAssertEqual(LibraryPaths.resolve(engineCatalog: own, environment: dev, isDebug: true).thumbnails.path, "/sample/pictures")
    }
}
