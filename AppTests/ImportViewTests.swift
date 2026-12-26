import RollCore
import RollEngine
import SwiftUI
import XCTest
@testable import Roll

/// The numbers of the one-by-one view: throwing, swiping and the places of the piles.
final class PhotoThrowTests: XCTestCase {
    private func thrown(_ x: CGFloat, _ y: CGFloat = 0) -> PhotoThrow { PhotoThrow(offset: CGSize(width: x, height: y)) }

    func testAShortWayIsAClickAndALongOneAPile() {
        XCTAssertFalse(thrown(6).isDrag)
        XCTAssertNil(thrown(-5).target)
        XCTAssertEqual(thrown(-7).target, .skip)
        XCTAssertEqual(thrown(7).target, .keep)
        XCTAssertNil(thrown(110).landing, "springs back")
        XCTAssertEqual(thrown(111).landing, .keep)
        XCTAssertEqual(thrown(-111).landing, .skip)
        XCTAssertNil(thrown(0, 300).landing, "up and down is no throw")
    }

    func testThePhotoTiltsALittleAndThePileGrows() {
        XCTAssertEqual(thrown(100, 40).translation, CGSize(width: 100, height: 10))
        XCTAssertEqual(thrown(100).degrees, 1.2, accuracy: 0.001)
        XCTAssertEqual(thrown(55).pull, 0.5, accuracy: 0.001)
        XCTAssertEqual(thrown(-500).pull, 1)
    }

    func testASwipeStepsOncePerWayAndPause() {
        var swipe = SwipeSteps()
        XCTAssertEqual(swipe.scroll(CGSize(width: -40, height: 3), began: true, at: 10), 0)
        XCTAssertEqual(swipe.scroll(CGSize(width: -30, height: 3), began: false, at: 10.01), 1, "fingers left: next")
        XCTAssertEqual(swipe.scroll(CGSize(width: -90, height: 0), began: false, at: 10.1), 0, "one swipe, one photo")
        XCTAssertEqual(swipe.scroll(CGSize(width: -70, height: 0), began: false, at: 10.5), 1, "a long swipe goes on")
        XCTAssertEqual(swipe.scroll(CGSize(width: 70, height: 0), began: true, at: 11), -1)
        XCTAssertEqual(swipe.scroll(CGSize(width: 70, height: 90), began: true, at: 12), 0, "up and down is no swipe")
        XCTAssertEqual(swipe.scroll(CGSize(width: 40, height: 0), began: true, at: 13), 0)
        XCTAssertEqual(swipe.scroll(CGSize(width: 40, height: 0), began: true, at: 14), 0, "a new touch starts at zero")
    }

    func testThePilesAreInTheBottomCornersAndLeaveThePhotoItsRoom() {
        let wide = PilesLayout(size: CGSize(width: 1200, height: 736))
        XCTAssertEqual(wide.stackFrame(.skip), CGRect(x: 26, y: 608, width: 150, height: 104))
        XCTAssertEqual(wide.stackFrame(.keep), CGRect(x: 1024, y: 608, width: 150, height: 104))
        XCTAssertEqual(wide.photo, CGRect(x: 26, y: 0, width: 1148, height: 586))
        // The smallest window, without and with the panel.
        XCTAssertFalse(PilesLayout(size: CGSize(width: 720, height: 416)).isCompact)
        let narrow = PilesLayout(size: CGSize(width: 416, height: 416))
        XCTAssertTrue(narrow.isCompact)
        XCTAssertGreaterThan(narrow.photo.height, 280)
    }
}

final class ImportGridLayoutTests: XCTestCase {
    private func item(_ id: String) -> ReviewItem {
        ReviewItem(id: id, fileName: id, kind: .photo, captureDate: nil, byteSize: 1, alreadyBackedUp: false)
    }

    private func layout(days: Int, older: Int = 0) -> ImportGridLayout {
        let all = (0..<days).map { day -> (day: ImportSelection.Day, items: [ReviewItem]) in
            let items = (0..<8).map { item("d\(day)-\($0)") }
            return (ImportSelection.Day(key: SectionKey(year: 2026, month: 12, day: day + 1), itemIDs: items.map(\.id)), items)
        }
        return ImportGridLayout(days: all, older: (0..<older).map { item("old\($0)") }, width: 900)
    }

    func testDayTitlesOnlyWithMoreThanOneDay() {
        func titles(_ layout: ImportGridLayout) -> Int {
            layout.lines.count { if case .day = $0.content { true } else { false } }
        }
        XCTAssertEqual(titles(layout(days: 1)), 0)
        XCTAssertEqual(titles(layout(days: 3)), 3)
    }

    func testAPointFindsItsPhoto() {
        let layout = layout(days: 2, older: 3)
        XCTAssertNil(layout.photo(at: CGPoint(x: 10, y: 10)), "the title of the first day")
        XCTAssertEqual(layout.photo(at: CGPoint(x: 10, y: ImportGridLayout.titleHeight + 10)), "d0-0")
        XCTAssertNil(layout.photo(at: CGPoint(x: -4, y: ImportGridLayout.titleHeight + 10)))
        XCTAssertNil(layout.photo(at: CGPoint(x: 10, y: layout.height - 20)), "a photo that is in the library already")
        XCTAssertNil(layout.photo(at: CGPoint(x: 10, y: layout.height + 100)))
        // Every line starts where the one before it ends.
        for (line, next) in zip(layout.lines, layout.lines.dropFirst()) {
            XCTAssertGreaterThanOrEqual(next.y, line.y + line.height)
        }
    }

    /// A photo that the user deleted is not under "Already in the library".
    func testDeletedPhotosHaveTheirOwnTitles() {
        var older = (0..<6).map { item("old\($0)") }
        for index in 1...2 { older[index].deleted = .inRecentlyDeleted }
        for index in 3...5 { older[index].deleted = .forGood }
        func piles(_ older: [ReviewItem]) -> [String] {
            ImportGridLayout(days: [], older: older, width: 900).lines.compactMap {
                switch $0.content {
                case .olderTitle(let deleted, let count): "\(ImportGrid.olderTitle(deleted)) \(count)"
                case .olderRow(let items, _): items.map(\.id).joined(separator: " ")
                default: nil
                }
            }
        }
        XCTAssertEqual(piles(older), [
            "Already in the library 1", "old0", "In Recently Deleted 2", "old1 old2", "Deleted before 3", "old3 old4 old5",
        ])
        XCTAssertEqual(piles([older[4]]), ["Deleted before 1", "old4"])
        XCTAssertEqual(Set(ImportGridLayout(days: [], older: older, width: 900).lines.map(\.id)).count, 6)
        // "Clean card" is at the first title.
        XCTAssertNil(ImportGrid.firstPile(older))
        XCTAssertEqual(ImportGrid.firstPile(Array(older[2...])), .inRecentlyDeleted)
        XCTAssertEqual(ImportGrid.firstPile([older[4]]), .forGood)
        XCTAssertNil(ImportGrid.olderHint(nil, count: 2))
        XCTAssertEqual(ImportGrid.olderHint(.inRecentlyDeleted, count: 1), "Restore it there.")
        XCTAssertEqual(ImportGrid.olderHint(.inRecentlyDeleted, count: 2), "Restore them there.")
        XCTAssertEqual(ImportGrid.olderHint(.forGood, count: 1), "It is not imported. Keep the file if you still want it.")
        XCTAssertEqual(ImportGrid.olderHint(.forGood, count: 2), "They are not imported. Keep the files if you still want them.")
    }

    /// A fast drag gives few points; the photos between them count too.
    func testADragFindsEveryPhotoOnItsWay() {
        let layout = layout(days: 1)
        let y = 20.0
        let row = layout.photos(from: CGPoint(x: 5, y: y), to: CGPoint(x: 895, y: y))
        XCTAssertGreaterThanOrEqual(row.count, 3)
        XCTAssertEqual(row, (0..<row.count).map { "d0-\($0)" })
        XCTAssertEqual(layout.photos(from: CGPoint(x: 5, y: y), to: CGPoint(x: 6, y: y)), ["d0-0"])
    }
}

@MainActor
final class ImportWordsTests: XCTestCase {
    func testSummary() {
        XCTAssertEqual(ImportTexts.summary(kept: 4, skipped: 3), "4 to keep, 3 stay on the card.")
        XCTAssertEqual(ImportTexts.summary(kept: 4, skipped: 1), "4 to keep, 1 stays on the card.")
        XCTAssertEqual(ImportTexts.summary(kept: 25, skipped: 0), "25 to keep.")
        XCTAssertEqual(ImportTexts.summary(kept: 0, skipped: 25), "25 stay on the card.")
        XCTAssertEqual(
            ImportTexts.all(kept: 25, skipped: 0), "Everything comes in. Click a photo to leave it on the card.")
        XCTAssertEqual(ImportTexts.all(kept: 22, skipped: 3), "22 to keep, 3 stay on the card.", "not everything")
        XCTAssertEqual(ImportTexts.unsavedEdits(["P1.RW2"]), "The edit of P1.RW2 is not saved.")
        XCTAssertEqual(ImportTexts.unsavedEdits(["P1.RW2", "P2.RW2"]), "2 edits are not saved.")
    }

    /// The sentence after the last photo, and what its numbers open.
    func testTheEndIsOneSentence() {
        func text(_ coming: Int, _ skipped: Int, _ open: Int = 0) -> String {
            ImportTexts.end(coming: coming, skipped: skipped, open: open).map(\.text).joined()
        }
        XCTAssertEqual(text(12, 4), "Import 12 photos, leave 4 on the card.")
        XCTAssertEqual(text(1, 1), "Import 1 photo, leave 1 on the card.")
        XCTAssertEqual(text(1_600, 0), "Import all \(1_600.formatted()) photos.")
        XCTAssertEqual(text(1, 0), "Import 1 photo.")
        XCTAssertEqual(text(0, 16), "Leave all 16 on the card.")
        XCTAssertEqual(text(0, 1), "Leave 1 photo on the card.")
        XCTAssertEqual(text(12, 4, 3), "Import 12 photos, leave 4 on the card. 3 have no pile yet.")
        XCTAssertEqual(text(12, 4, 1), "Import 12 photos, leave 4 on the card. 1 has no pile yet.")
        XCTAssertEqual(text(16, 0, 16), "Import all 16 photos.", "nobody used the piles: nothing is missing")

        let opens = ImportTexts.end(coming: 12, skipped: 4, open: 3).compactMap(\.opens)
        XCTAssertEqual(opens, [.coming, .pile(.skip), .open])
        XCTAssertEqual(ImportTexts.end(coming: 12, skipped: 4, open: 0).compactMap(\.opens), [.pile(.keep), .pile(.skip)])
    }

    func testTheSentenceBreaksOnlyBetweenWords() {
        let words = ImportTexts.words(ImportTexts.end(coming: 12, skipped: 4, open: 3))
        XCTAssertEqual(
            words.map { $0.map(\.text).joined() },
            ["Import", "12 photos,", "leave", "4", "on", "the", "card.", "3", "have", "no", "pile", "yet."])
        XCTAssertEqual(words[1].map(\.opens), [.coming, nil])
    }

    func testTheBarSaysWhichPhotoItIs() {
        XCTAssertEqual(ImportTexts.place(7, of: 16, again: nil), "8 of 16")
        XCTAssertEqual(ImportTexts.place(0, of: 16, again: .all), "1 of 16")
        XCTAssertEqual(ImportTexts.place(0, of: 4, again: .pile(.skip)), "1 of the 4 you skip")
        XCTAssertEqual(ImportTexts.place(1, of: 12, again: .pile(.keep)), "2 of the 12 you keep")
        XCTAssertEqual(ImportTexts.place(1, of: 12, again: .coming), "2 of the 12 to import")
        XCTAssertEqual(ImportTexts.place(1, of: 3, again: .open), "2 of the 3 without a pile")
    }

    func testAlbumsNamedInTheReviewComeFirst() {
        let sea = Album(
            summary: CollectionSummary(
                id: 1, name: "Sea trip", count: 9, coverAssetIDs: [], firstDate: .distantPast, lastDate: .distantPast),
            coverHashes: [])
        let albums = CardAlbumList.albums([sea], named: ["Dogs", "sea trip"])
        XCTAssertEqual(albums.map(\.name), ["Dogs", "Sea trip"])
        XCTAssertLessThan(albums[0].id, 0)
    }

    func testTheIconsFollowThePanel() {
        let state = ImportReviewState(cardID: "card")
        XCTAssertEqual(state.mode, .oneByOne)
        XCTAssertNil(state.shownTab(hasEditor: true))
        state.panelTab = .edit
        state.drawerOpen = true
        XCTAssertEqual(state.shownTab(hasEditor: true), .edit)
        XCTAssertEqual(state.shownTab(hasEditor: false), .details, "a video has only details")
    }
}

/// The panel stands beside the bar and the photo, from the top of the window to the bottom.
@MainActor
final class ImportPanelLayoutTests: XCTestCase {
    private func item(_ name: String) -> ReviewItem {
        ReviewItem(id: name, fileName: name, kind: .photo, captureDate: nil, byteSize: 1, alreadyBackedUp: false)
    }

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        view as? T ?? view.subviews.lazy.compactMap { self.find(type, in: $0) }.first
    }

    func testTheBarIsAsWideAsThePhotoArea() async throws {
        let engine = StubEngine()
        engine.state.withLock { $0.reviewItems = [item("P1.RW2"), item("P2.RW2")] }
        let controller = ImportReviewController(environment: AppEnvironment(engine: engine), cardID: "card")
        controller.view.frame = CGRect(x: 0, y: 0, width: 720, height: 480)
        for _ in 0..<500 where find(OneByOneView.self, in: controller.view) == nil {
            try await Task.sleep(for: .milliseconds(2))
        }
        let photo = try XCTUnwrap(find(OneByOneView.self, in: controller.view))
        let bar = try XCTUnwrap(find(NSHostingView<ImportTopBar>.self, in: controller.view))
        let panel = try XCTUnwrap(find(NSHostingView<ImportSidePanel>.self, in: controller.view))

        /// The widths of the bar and of the photo area, once the views followed the state.
        func widths() async throws -> [CGFloat] {
            try await Task.sleep(for: .milliseconds(30))
            controller.view.layoutSubtreeIfNeeded()
            return [bar.frame.width, photo.bounds.width]
        }
        var found = try await widths()
        XCTAssertEqual(found, [720, 720])
        XCTAssertTrue(panel.isHidden)

        controller.state.togglePanel(.details, model: nil)
        found = try await widths()
        XCTAssertEqual(found, [720 - Theme.panelWidth, 720 - Theme.panelWidth])
        XCTAssertFalse(panel.isHidden)
        XCTAssertEqual(panel.frame, CGRect(x: 720 - Theme.panelWidth, y: 0, width: Theme.panelWidth, height: 480))

        // All photos and the last page have the whole width.
        controller.state.mode = .grid
        found = try await widths()
        XCTAssertEqual(found[0], 720)
        XCTAssertTrue(panel.isHidden)
        controller.state.mode = .oneByOne
        controller.state.selection?.decide(.keep)
        controller.state.selection?.decide(.keep)
        found = try await widths()
        XCTAssertEqual(found[0], 720)
        XCTAssertTrue(panel.isHidden)
    }
}

/// "Delete all from the card" in the clean-card sheet: when it shows, and its words.
final class EmptyCardTextsTests: XCTestCase {
    private func status(
        deletable: Int = 0, older: Int = 0, onCard: Int?, notInAlbum: Int?, notSafe: Int? = 0
    ) -> CardImportStatus {
        CardImportStatus(
            kept: deletable, localVerified: deletable, fullyBackedUp: deletable, deletableNow: deletable, olderBackedUp: older,
            olderBackedUpSince: nil, onCard: onCard, notInAlbum: notInAlbum, inAlbumNotSafe: notSafe, notInAlbumMark: 7)
    }

    func testItShowsOnlyWhenItDeletesMoreThanTheMainButton() {
        let skipped = status(deletable: 100, older: 12, onCard: 126, notInAlbum: 14)
        XCTAssertEqual(
            CleanTexts.emptyChoice(skipped, deleteCount: 112), EmptyCardChoice(deletes: 126, notInAlbum: 14, stays: 0, mark: 7))
        let safe = status(deletable: 100, older: 12, onCard: 112, notInAlbum: 0)
        XCTAssertNil(CleanTexts.emptyChoice(safe, deleteCount: 112))
        XCTAssertEqual(
            CleanTexts.emptyChoice(safe, deleteCount: 100), EmptyCardChoice(deletes: 112, notInAlbum: 0, stays: 0, mark: 7),
            "the older files are not ticked")
        // A file whose backup is not checked stays with both buttons.
        XCTAssertNil(CleanTexts.emptyChoice(status(deletable: 100, onCard: 105, notInAlbum: 0, notSafe: 5), deleteCount: 100))
        XCTAssertEqual(
            CleanTexts.emptyChoice(status(deletable: 100, onCard: 126, notInAlbum: 21, notSafe: 5), deleteCount: 100),
            EmptyCardChoice(deletes: 121, notInAlbum: 21, stays: 5, mark: 7))
        XCTAssertNil(CleanTexts.emptyChoice(status(onCard: 0, notInAlbum: 0), deleteCount: 0), "the card is out")
    }

    func testAnOldEngineHidesTheChoice() {
        XCTAssertNil(CleanTexts.emptyChoice(status(deletable: 3, onCard: nil, notInAlbum: nil, notSafe: nil), deleteCount: 3))
        XCTAssertNil(CleanTexts.emptyChoice(status(deletable: 3, onCard: 9, notInAlbum: nil), deleteCount: 3))
        XCTAssertNil(CleanTexts.emptyChoice(status(deletable: 3, onCard: 9, notInAlbum: 6, notSafe: nil), deleteCount: 3))
    }

    func testTheWordsForManyAndForOne() {
        let many = EmptyCardChoice(deletes: 1126, notInAlbum: 14, stays: 0, mark: 7)
        XCTAssertEqual(many.title, "Delete all \(1126.formatted()) from the card")
        XCTAssertEqual(many.question, "14 photos are only on this card")
        XCTAssertEqual(many.warning, "They are not in Album. After this, nobody can bring them back.")
        XCTAssertEqual(many.confirm, "Delete all \(1126.formatted())")
        XCTAssertNil(many.staysLine)

        let one = EmptyCardChoice(deletes: 126, notInAlbum: 1, stays: 0, mark: 7)
        XCTAssertEqual(one.question, "1 photo is only on this card")
        XCTAssertEqual(one.warning, "It is not in Album. After this, nobody can bring it back.")
        XCTAssertEqual(one.confirm, "Delete all 126")

        let single = EmptyCardChoice(deletes: 1, notInAlbum: 1, stays: 0, mark: 7)
        XCTAssertEqual(single.title, "Delete 1 file from the card")
        XCTAssertEqual(single.confirm, "Delete 1 file")
    }

    /// "All" only when all of them go.
    func testItSaysWhatStays() {
        let some = EmptyCardChoice(deletes: 121, notInAlbum: 21, stays: 5, mark: 7)
        XCTAssertEqual(some.title, "Delete 121 of 126 from the card")
        XCTAssertEqual(some.confirm, "Delete 121 of 126")
        XCTAssertEqual(some.staysLine, "5 files stay on the card. Album could not check their backups.")
        XCTAssertEqual(
            EmptyCardChoice(deletes: 121, notInAlbum: 21, stays: 1, mark: 7).staysLine,
            "1 file stays on the card. Album could not check its backups.")
    }

    func testTheCleanedPageSaysWhatWentAndWhatStayed() {
        func text(_ deleted: Int, notInAlbum: Int, refused: Int = 0, notDeleted: Int = 0) -> String {
            CleanTexts.cleanedText(CleanResult(
                deleted: deleted, refused: refused, skippedNotKept: 0, deletedNotInAlbum: notInAlbum, notDeleted: notDeleted))
        }
        XCTAssertEqual(text(126, notInAlbum: 14), "Deleted 126 files from the card. 14 of them were not in Album.")
        XCTAssertEqual(text(126, notInAlbum: 1), "Deleted 126 files from the card. 1 of them was not in Album.")
        XCTAssertEqual(text(1, notInAlbum: 1), "Deleted 1 file from the card. It was not in Album.")
        XCTAssertEqual(text(126, notInAlbum: 0), "Deleted 126 files from the card.")
        XCTAssertEqual(
            text(9, notInAlbum: 2, refused: 1, notDeleted: 1),
            "Deleted 9 files from the card. 2 of them were not in Album. "
                + "1 file stays on the card. Album could not check its backups. 1 file was not deleted and stays on the card.")
        XCTAssertEqual(
            text(9, notInAlbum: 0, notDeleted: 3), "Deleted 9 files from the card. 3 files were not deleted and stay on the card.")
        let locked = CleanResult(deleted: 9, refused: 0, skippedNotKept: 0, notDeleted: 3)
        XCTAssertEqual(CleanTexts.cleanedTitle(locked), "Some files stay on the card")
    }

    /// "Clean card" without a file that the main button deletes: after "Delete all" broke off, or before the first answer.
    func testThePageOfWhatIsLeftSaysWhatIsOnTheCard() {
        func left(_ onCard: Int?, notInAlbum: Int? = 0, isMounted: Bool = true) -> [String?] {
            let left = CleanTexts.left(status(onCard: onCard, notInAlbum: notInAlbum), isMounted: isMounted)
            return [left.title, left.text]
        }
        XCTAssertEqual(left(5, notInAlbum: 3), ["5 files are left on the card", "3 of them are not in Album."])
        XCTAssertEqual(left(5, notInAlbum: 1), ["5 files are left on the card", "1 of them is not in Album."])
        XCTAssertEqual(left(5), ["5 files are left on the card", nil])
        XCTAssertEqual(left(1, notInAlbum: 1), ["1 file is left on the card", "It is not in Album."])
        XCTAssertEqual(left(1), ["1 file is left on the card", nil])
        XCTAssertEqual(left(0), ["No photos or videos are left on the card", nil])
        XCTAssertEqual(left(nil, notInAlbum: nil), ["Looking at the card", "Album checks what is on it."])
        XCTAssertEqual(left(0, isMounted: false), ["The card is out", "Put it in again to see what is left on it."])
    }

    /// The engine refuses before the first delete. When its answer got lost, nobody knows.
    func testAFailurePromisesOnlyWhatIsKnown() {
        XCTAssertEqual(
            CleanTexts.emptyingFailed(EngineError.moreFilesOnlyOnCard(14)),
            "14 photos on the card are not in Album now. Look at the number again. No file was deleted.")
        XCTAssertEqual(
            CleanTexts.emptyingFailed(XPCEngineError.remote("The disk is busy.")), "The disk is busy. No file was deleted.")
        XCTAssertEqual(
            CleanTexts.emptyingFailed(XPCEngineError.connection("It stopped.")),
            "The backup helper is not reachable: It stopped. Some files can be gone from the card already.")
        XCTAssertTrue(
            CleanTexts.emptyingFailed(XPCEngineError.unexpectedResponse("emptyCard")).hasSuffix("can be gone from the card already."))
    }
}

/// The second question of "Delete all" is about the files on one card. It closes when it is not about them any more.
@MainActor
final class EmptyCardQuestionTests: XCTestCase {
    private let engine = StubEngine()
    private let card = CardSummary(
        id: "card", volumeName: "LUMIX", cameraModel: "DC-S5M2X", cameraSerial: "1", newCount: 2, newBytes: 2, alreadyBackedUpCount: 3)

    private func status(onCard: Int? = 5, notInAlbum: Int? = 2, notSafe: Int? = 1, mark: Int? = 7) -> CardImportStatus {
        CardImportStatus(
            kept: 0, localVerified: 0, fullyBackedUp: 0, deletableNow: 0, olderBackedUp: 2, olderBackedUpSince: nil,
            onCard: onCard, notInAlbum: notInAlbum, inAlbumNotSafe: notSafe, notInAlbumMark: mark)
    }

    private func answer(_ app: AppEnvironment, _ status: CardImportStatus?) async throws {
        engine.state.withLock { $0.importStatus["card"] = status }
        app.handleForTesting(.cardInserted(card))
        for _ in 0..<200 where app.importStatus != status { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(app.importStatus, status)
    }

    /// The app with the sheet of "Clean card" and its second question.
    private func asked() async throws -> AppEnvironment {
        let app = AppEnvironment(engine: engine)
        app.beginImport(.cleanOnly(cardID: "card", card: card))
        try await answer(app, status())
        app.importSession?.question = try XCTUnwrap(EmptyCardChoice(status()))
        return app
    }

    func testItStaysOpenWhileItsNumbersAreTrue() async throws {
        let app = try await asked()
        var other = status()
        other.olderBackedUp = 1
        try await answer(app, other)
        XCTAssertEqual(app.importSession?.question, EmptyCardChoice(deletes: 4, notInAlbum: 2, stays: 1, mark: 7))
    }

    func testItClosesWhenANumberChanges() async throws {
        for changed in [
            status(onCard: 6), status(onCard: 6, notInAlbum: 3), status(notSafe: 0), status(onCard: 6, notSafe: 2),
            // Another card with the same id, and as many photos.
            status(mark: 8),
            // The engine reads the card again.
            status(onCard: nil, notInAlbum: nil, notSafe: nil, mark: nil), nil,
        ] {
            let app = try await asked()
            try await answer(app, changed)
            XCTAssertNil(app.importSession?.question, "\(String(describing: changed))")
            XCTAssertEqual(app.importSession?.clean, .asking)
        }
    }

    /// Also when the same card is back before the next answer of the engine.
    func testItClosesWhenTheCardLeaves() async throws {
        let app = try await asked()
        app.handleForTesting(.cardRemoved(id: "another"))
        XCTAssertNotNil(app.importSession?.question)
        app.handleForTesting(.cardRemoved(id: "card"))
        XCTAssertNil(app.importSession?.question)
    }

    // MARK: - While the files go

    /// The numbers change while the files go: the page with the busy sign stays until the engine's answer.
    func testItStaysWhileTheFilesGo() async throws {
        let app = try await asked()
        let before = try XCTUnwrap(app.cleanPage)
        app.startCleaning(isEmptying: true)
        try await answer(app, status(onCard: 1, notInAlbum: 0))
        app.handleForTesting(.cardRemoved(id: "card"))
        XCTAssertEqual(app.importSession?.question, EmptyCardChoice(status()))
        XCTAssertEqual(app.cleanPage, before)
    }

    /// The same for a delete without a second question, from each form of the first page.
    func testTheFirstPageStaysWhileTheFilesGo() async throws {
        var nothingSafe = status()
        nothingSafe.olderBackedUp = 0
        var notChecked = nothingSafe
        notChecked.kept = 3
        var imported = status()
        (imported.kept, imported.fullyBackedUp) = (2, 2)
        for (cleanOnly, first) in [(true, status()), (false, imported), (true, nothingSafe)] {
            let app = AppEnvironment(engine: engine)
            var session = ImportSession.cleanOnly(cardID: "card", card: card)
            session.cleanOnly = cleanOnly
            app.beginImport(session)
            try await answer(app, first)
            let before = try XCTUnwrap(app.cleanPage)
            XCTAssertEqual(before, first == nothingSafe ? .left(first, isMounted: true) : .delete(first))
            app.startCleaning(isEmptying: true)

            try await answer(app, notChecked)
            XCTAssertEqual(app.cleanPage, before)
            app.handleForTesting(.cardRemoved(id: "card"))
            XCTAssertEqual(app.cleanPage, before)

            // It broke off: "Back" shows what is true now.
            app.importSession?.clean = .asking
            XCTAssertEqual(app.cleanPage, .left(nil, isMounted: false))
        }
    }

    /// After an import without "Delete all", the sheet waits for the backups. In "Clean card" nobody waits for one.
    func testOnlyAnImportWaitsForItsBackups() {
        var notChecked = status()
        (notChecked.kept, notChecked.olderBackedUp) = (3, 0)
        var session = ImportSession.cleanOnly(cardID: "card", card: card)
        XCTAssertEqual(session.page(notChecked, isMounted: true), .left(notChecked, isMounted: true))
        session.cleanOnly = false
        XCTAssertEqual(session.page(notChecked, isMounted: true), .checking)
        session.isEmptying = true
        XCTAssertEqual(session.page(notChecked, isMounted: true), .left(notChecked, isMounted: true))
    }

    /// The imported files went, then "Delete all" broke off: there is no "Delete 0 files", but what is left.
    func testAfterAnImportThePageSaysWhatIsLeftToo() {
        var status = status(onCard: 2, notInAlbum: 2, notSafe: 0)
        (status.kept, status.fullyBackedUp, status.olderBackedUp) = (3, 3, 0)
        var session = ImportSession.cleanOnly(cardID: "card", card: card)
        (session.cleanOnly, session.isEmptying) = (false, true)
        func words() -> [String?] {
            guard case .left(let left, let isMounted) = session.page(status, isMounted: true) else { return [] }
            let words = CleanTexts.left(left, isMounted: isMounted)
            return [words.title, words.text]
        }
        XCTAssertEqual(words(), ["2 files are left on the card", "2 of them are not in Album."])
        (status.onCard, status.notInAlbum) = (0, 0)
        XCTAssertEqual(words(), ["No photos or videos are left on the card", nil])

        // It broke off before the imported files went: they can still go.
        (status.onCard, status.deletableNow) = (3, 3)
        XCTAssertEqual(session.page(status, isMounted: true), .delete(status))
    }

    /// "Keep on card" has the Escape key: it closes the sheet, but not while the files go.
    func testKeepOnCardWaitsWhileTheFilesGo() async throws {
        for isEmptying in [nil, false, true] {
            let app = AppEnvironment(engine: engine)
            app.beginImport(.cleanOnly(cardID: "card", card: card))
            try await answer(app, status())
            if let isEmptying { app.startCleaning(isEmptying: isEmptying) }
            let session = try XCTUnwrap(app.importSession)
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 500, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: CleanCardSheet(environment: app, session: session))
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            let escape = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53))
            _ = window.performKeyEquivalent(with: escape)
            XCTAssertEqual(app.importSession?.clean, isEmptying == nil ? .closed : .cleaning, "\(String(describing: isEmptying))")
        }
    }
}
