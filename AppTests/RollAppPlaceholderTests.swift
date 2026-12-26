import RollCore
import RollEngine
import XCTest
@testable import Roll

@MainActor
final class RollAppPlaceholderTests: XCTestCase {
    func testEnvironmentStartsInLibrary() {
        let environment = AppEnvironment()
        XCTAssertEqual(environment.route, .library(SearchQuery()))
    }
}

// MARK: - Finder folder

final class FinderFolderTextsTests: XCTestCase {
    func testTextsForEachState() {
        let working = FinderFolderTexts.texts(available: true, problem: nil)
        XCTAssertEqual(working.title, "Your originals are in Finder.")
        XCTAssertNotNil(working.message)
        XCTAssertEqual(
            FinderFolderTexts.texts(available: true, problem: FinderDomain.openFailed).title, FinderDomain.openFailed)
        let noHelper = FinderFolderTexts.texts(available: false, problem: nil)
        XCTAssertEqual(noHelper.title, "The Finder folder needs the background helper.")
        for texts in [working, noHelper] {
            XCTAssertFalse(texts.title.contains("!"))
            XCTAssertFalse(texts.message?.contains("!") ?? false)
        }
    }

    @MainActor
    func testFinderFolderOnlyInHelperMode() {
        XCTAssertFalse(AppEnvironment(engine: PreviewEngine(), mode: .inProcess).finderFolderAvailable)
        XCTAssertFalse(AppEnvironment(engine: PreviewEngine(), mode: .preview).finderFolderAvailable)
        let helper = AppEnvironment(engine: PreviewEngine(), mode: .helper)
        XCTAssertTrue(helper.finderFolderAvailable)
        // Library changes signal the folder only after the launch added it.
        XCTAssertFalse(helper.finderFolderAdded)
        helper.handleForTesting(.assetsChanged)
        XCTAssertFalse(helper.finderFolderAdded)
    }

    func testDomainIdentity() {
        XCTAssertEqual(FinderDomain.identifier.rawValue, "app.roll.library")
        XCTAssertEqual(FinderDomain.displayName, "Album")
        XCTAssertFalse(FinderDomain.makeDomain().supportsSyncingTrash)
    }
}
