import Foundation
import RollCore
import RollEngine
import SwiftUI
import XCTest
@testable import Roll

/// Texts of Recently Deleted, the removal line and the pause button.
final class RecentlyDeletedTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func deleted(daysAgo days: Double) -> Date {
        now.addingTimeInterval(-days * 86_400)
    }

    func testDaysLeftText() {
        // 0, 1 and 29 days left.
        XCTAssertEqual(RecentlyDeletedTexts.daysLeftText(deletedAt: deleted(daysAgo: 30), now: now), "Deleted today")
        XCTAssertEqual(RecentlyDeletedTexts.daysLeftText(deletedAt: deleted(daysAgo: 31), now: now), "Deleted today")
        XCTAssertEqual(RecentlyDeletedTexts.daysLeftText(deletedAt: deleted(daysAgo: 29), now: now), "1 day left")
        XCTAssertEqual(RecentlyDeletedTexts.daysLeftText(deletedAt: deleted(daysAgo: 29.5), now: now), "1 day left")
        XCTAssertEqual(RecentlyDeletedTexts.daysLeftText(deletedAt: deleted(daysAgo: 1), now: now), "29 days left")
        XCTAssertEqual(RecentlyDeletedTexts.daysLeftText(deletedAt: deleted(daysAgo: 0), now: now), "30 days left")
        XCTAssertEqual(RecentlyDeletedTexts.daysLeft(deletedAt: deleted(daysAgo: 0.5), now: now), 30)
    }

    func testRemovalLineIsHiddenAtZero() {
        XCTAssertNil(RecentlyDeletedTexts.removalLine(.none, from: "Cloud copy 2"))
        XCTAssertNil(RecentlyDeletedTexts.removalLine(OVHRemovalStatus(ready: 0, waiting: 4, nextReadyDate: now), from: "Cloud copy 2"))
        XCTAssertEqual(
            RecentlyDeletedTexts.removalLine(OVHRemovalStatus(ready: 1, waiting: 0, nextReadyDate: nil), from: "Cloud copy 2"),
            "1 file ready to remove from Cloud copy 2")
        XCTAssertEqual(
            RecentlyDeletedTexts.removalLine(OVHRemovalStatus(ready: 12, waiting: 3, nextReadyDate: now), from: "Cloud copy 2"),
            "12 files ready to remove from Cloud copy 2")
    }

    func testConfirmationTexts() {
        XCTAssertEqual(RecentlyDeletedTexts.moveTitle(count: 1), "Move 1 item to Recently Deleted?")
        XCTAssertEqual(RecentlyDeletedTexts.moveTitle(count: 3), "Move 3 items to Recently Deleted?")
        XCTAssertEqual(RecentlyDeletedTexts.moveMessage, "You can restore them for 30 days.")
        XCTAssertEqual(RecentlyDeletedTexts.deleteNowTitle(count: 2), "Delete 2 items now?")
        XCTAssertEqual(
            RecentlyDeletedTexts.deleteNowMessage([
                DestinationSettings(id: "hot", kind: .sftp), DestinationSettings(id: "cold", kind: .s3),
            ]),
            "They go to the Trash of this Mac, and Cloud copy 1 deletes them. Cloud copy 2 keeps them until its lock ends.")
        XCTAssertEqual(RecentlyDeletedTexts.keepDays, Engine.recentlyDeletedDays, "the texts say what the engine does")
    }

    /// An original that is only in the backup cannot go to the Trash: nothing brings it back after "Delete now".
    func testDeleteNowSaysWhichOriginalsAreGoneForGood() {
        let server = DestinationSettings(id: "hot", kind: .sftp), locked = DestinationSettings(id: "cold", kind: .s3)
        let open = DestinationSettings(id: "cold", kind: .s3, deleteLock: false)
        func message(_ places: [DestinationSettings], _ count: Int, _ away: Int) -> String {
            RecentlyDeletedTexts.deleteNowMessage(places, count: count, onlyInBackup: away)
        }
        XCTAssertEqual(message([server, open], 3, 0), "They go to the Trash of this Mac, and their backups are deleted.")
        XCTAssertEqual(
            message([server, open], 1240, 1200),
            "\(1200.formatted()) originals are only in your backup and are deleted for good. "
                + "The others go to the Trash of this Mac, and their backups are deleted.")
        XCTAssertEqual(
            message([server, locked], 3, 1),
            "1 original is only in your backup and is deleted for good. The others go to the Trash of this Mac, "
                + "and Cloud copy 1 deletes them. Cloud copy 2 keeps them until its lock ends.")
        XCTAssertEqual(message([server, open], 3, 3), "3 originals are only in your backup and are deleted for good.")
        XCTAssertEqual(message([server, open], 1, 1), "1 original is only in your backup and is deleted for good.")
        XCTAssertEqual(
            message([locked], 1, 1), "1 original is only in your backup and is deleted for good. Cloud copy 2 keeps it until its lock ends.")
        XCTAssertEqual(
            message([server, open], 2, 1),
            "1 original is only in your backup and is deleted for good. The other one goes to the Trash of this Mac, "
                + "and its backups are deleted.")
        XCTAssertEqual(
            message([server, locked], 3, 3),
            "3 originals are only in your backup and are deleted for good. Cloud copy 2 keeps them until its lock ends.")
        XCTAssertEqual(
            message([locked], 2, 2),
            "2 originals are only in your backup and are deleted for good. Cloud copy 2 keeps them until its lock ends.")
    }

    func testRemovalResult() {
        XCTAssertEqual(
            RecentlyDeletedTexts.removalResult(OVHRemovalResult(removed: 2, stillLocked: 0, failed: 0, message: nil)),
            "Removed 2 files.")
        XCTAssertEqual(
            RecentlyDeletedTexts.removalResult(OVHRemovalResult(removed: 0, stillLocked: 1, failed: 1, message: "Cloud copy 2 refused this key.")),
            "Removed 0 files. 1 still locked. 1 not removed. Cloud copy 2 refused this key.")
    }

    @MainActor func testPausedByYou() {
        XCTAssertEqual(CircleTip.title(.pause), "Pause")
        XCTAssertEqual(CircleTip.title(.goOn), "Go on")
        XCTAssertTrue(BackupTexts.pauses(.userPaused, .copy1))
        XCTAssertTrue(BackupTexts.pauses(.userPaused, .copy2))
        XCTAssertFalse(BackupTexts.pauses(.userPaused, .mac), "copies to this Mac go on")
    }

    @MainActor
    func testRestoreSaysWhatCameBackAndClearsTheSelection() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "roll-deleted-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "catalog.sqlite")
        let writer = try Catalog(path: url)
        var ids: [Int64] = []
        for index in 0..<3 {
            var photo = Asset(
                contentHash: "h\(index)", originalName: "P\(index).RW2", kind: .photo, captureDate: now, byteSize: 1,
                remoteID: "r\(index)")
            photo.deletedAt = now
            let asset = try writer.insertAsset(photo, subjects: [], collections: [])
            ids.append(try XCTUnwrap(asset.id))
        }
        let engine = StubEngine()
        let environment = AppEnvironment(engine: engine, paths: LibraryPaths(catalog: url, thumbnails: folder))
        let model = RecentlyDeletedModel(environment: environment)
        await model.load()
        XCTAssertEqual(model.assets.count, 3)

        model.toggle(ids[0])
        model.toggle(ids[1])
        model.toggle(ids[1])
        await model.restore()
        XCTAssertEqual(engine.state.withLock { $0.libraryCalls }, ["restore \(ids[0])"])
        XCTAssertTrue(model.selection.isEmpty)
        XCTAssertEqual(environment.toasts.current?.text, "1 photo back in the library")

        model.chooseAll()
        XCTAssertTrue(model.allChosen)
        await model.deleteNow()
        XCTAssertNotNil(model.problem, "the engine refused: the page says why")
        XCTAssertTrue(model.allChosen, "nothing was deleted, so the photos stay chosen")
        XCTAssertFalse(model.busy)
    }

    /// Only the chosen photos count. A file that somebody took away in the Finder is not on this Mac either.
    @MainActor
    func testTheQuestionCountsWhatIsOnlyInTheBackup() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "roll-deleted-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let here = folder.appending(path: "P0.RW2")
        try Data("original".utf8).write(to: here)
        let url = folder.appending(path: "catalog.sqlite"), writer = try Catalog(path: url)
        var ids: [Int64] = []
        for (index, path) in [here.path, folder.appending(path: "P1.RW2").path, nil, nil].enumerated() {
            var photo = Asset(
                contentHash: "h\(index)", originalName: "P\(index).RW2", kind: .photo, captureDate: now, byteSize: 1,
                remoteID: "r\(index)", localPath: path)
            photo.deletedAt = now
            ids.append(try XCTUnwrap(try writer.insertAsset(photo, subjects: [], collections: []).id))
        }
        let model = RecentlyDeletedModel(
            environment: AppEnvironment(engine: StubEngine(), paths: LibraryPaths(catalog: url, thumbnails: folder)))
        await model.load()
        for (chosen, away) in [([0], 0), ([0, 1, 2], 2), ([2, 3], 2), ([0, 1, 2, 3], 3)] {
            model.choose(chosen.map { ids[$0] })
            model.asksDeleteNow = true
            XCTAssertEqual(model.onlyInBackup, away, "\(chosen)")
            model.asksDeleteNow = false
        }
    }

    /// The same bar as in the library, at the bottom of the window. It waits while the removal sheet is open.
    @MainActor
    func testTheBarIsThereWhilePhotosAreChosen() {
        let model = RecentlyDeletedModel(environment: AppEnvironment(engine: StubEngine()))
        XCTAssertNil(RecentlyDeletedView.bar(model))
        model.choose([1, 2])
        XCTAssertEqual(RecentlyDeletedView.bar(model).map { NSHostingView(rootView: $0).fittingSize.height }, BottomBar.height)
        model.showsRemoval = true
        XCTAssertNil(RecentlyDeletedView.bar(model))
        model.showsRemoval = false
        model.choose([])
        XCTAssertNil(RecentlyDeletedView.bar(model))
    }

    @MainActor
    func testRecentlyDeletedHasItsOwnSidebarRow() {
        XCTAssertEqual(Sidebar.tab(for: .recentlyDeleted, open: false), .recentlyDeleted)
    }
}
