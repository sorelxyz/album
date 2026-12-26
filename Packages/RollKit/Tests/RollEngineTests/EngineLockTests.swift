import Foundation
import RollCore
@testable import RollEngine
import XCTest

/// One engine per app-support folder (final review I10).
final class EngineLockTests: XCTestCase {
    func testASecondEngineOnTheSameFolderThrows() async throws {
        let h = try EngineHarness(self)
        let first = try h.makeEngine(start: false)

        XCTAssertThrowsError(try h.makeEngine(start: false)) { error in
            XCTAssertEqual(error as? EngineError, .engineAlreadyRunning)
            XCTAssertEqual(error.localizedDescription, "Another copy of Album is running.")
        }

        // Another folder is fine, and the folder is free again once the first engine stops.
        let other = try EngineHarness(self)
        _ = try other.makeEngine(start: false)
        await first.stop()
        _ = try h.makeEngine(start: false)
    }

    func testTheLockIsTakenBeforeTheCatalogIsOpened() throws {
        let h = try EngineHarness(self)
        let lock = try EngineLock(url: h.appSupport.appendingPathComponent("engine.lock"))
        defer { lock.release() }
        XCTAssertThrowsError(try h.makeEngine(start: false))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: h.appSupport.appendingPathComponent("catalog.sqlite").path),
            "the refused engine opened nothing")
    }
}
