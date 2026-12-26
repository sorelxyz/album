import RollCore
import RollEngine
import XCTest
@testable import Roll

@MainActor
final class ImportSelectionTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!
    /// 2026-12-18 10:00 UTC.
    private let dayOne = Date(timeIntervalSince1970: 1_797_588_000)

    /// Two days: a1–a3 on 18 December, b1–b2 on 19 December, and one file that is
    /// already in the library.
    private func makeItems() -> [ReviewItem] {
        let dayTwo = dayOne.addingTimeInterval(86_400)
        return [
            item("a1", dayOne), item("a2", dayOne.addingTimeInterval(60)), item("a3", dayOne.addingTimeInterval(120)),
            item("b1", dayTwo), item("b2", dayTwo.addingTimeInterval(60)),
            item("old", dayOne.addingTimeInterval(-86_400), alreadyInLibrary: true),
        ]
    }

    private func item(_ id: String, _ date: Date, alreadyInLibrary: Bool = false) -> ReviewItem {
        ReviewItem(
            id: id, fileName: "\(id).RW2", kind: .photo, captureDate: date, byteSize: 1_000,
            alreadyBackedUp: alreadyInLibrary)
    }

    private func makeSelection() -> ImportSelection {
        ImportSelection(items: makeItems(), timeZone: utc)
    }

    func testDefaultsKeepAll() {
        let selection = makeSelection()
        XCTAssertEqual(selection.keep, ["a1", "a2", "a3", "b1", "b2"])
        XCTAssertTrue(selection.selected.isEmpty)
        XCTAssertTrue(selection.collections.isEmpty)
        // Files already in the library are not part of the review.
        XCTAssertEqual(selection.alreadyInLibrary.map(\.id), ["old"])
        XCTAssertFalse(selection.items.map(\.id).contains("old"))
        // Days newest first, files in capture order inside a day.
        XCTAssertEqual(selection.items.map(\.id), ["b1", "b2", "a1", "a2", "a3"])
        XCTAssertEqual(selection.days.map(\.itemIDs), [["b1", "b2"], ["a1", "a2", "a3"]])
        XCTAssertEqual(selection.keptCount, 5)
        XCTAssertEqual(selection.keptBytes, 5_000)
    }

    func testAReviewGoesOnWhereTheUserLeftIt() {
        let earlier = makeSelection()
        earlier.decide(.skip)  // b1
        earlier.decide(.keep)  // b2
        earlier.addCollection("Sea trip", to: "a1")
        earlier.move(by: 1)  // a2

        let again = makeSelection()
        again.resume(earlier)
        XCTAssertEqual(again.skipped, ["b1"])
        XCTAssertEqual(again.kept, ["b2"])
        XCTAssertEqual(again.keep, ["a1", "a2", "a3", "b2"])
        XCTAssertEqual(again.collections, ["a1": ["Sea trip"]])
        XCTAssertEqual(again.current?.id, "a2")
        again.undo()
        XCTAssertEqual(again.current?.id, "b2")
        XCTAssertEqual(again.kept, [])

        // Files that left the card, or came in meanwhile, are left out.
        let fewer = ImportSelection(items: makeItems().filter { !["a1", "a2", "b1"].contains($0.id) }, timeZone: utc)
        fewer.resume(earlier)
        XCTAssertEqual(fewer.skipped, [])
        XCTAssertEqual(fewer.kept, ["b2"])
        XCTAssertTrue(fewer.collections.isEmpty)
        XCTAssertEqual(fewer.keptCount, 2)
    }

    func testToggleKeep() {
        let selection = makeSelection()
        selection.toggleKeep("a2")
        XCTAssertFalse(selection.keep.contains("a2"))
        XCTAssertEqual(selection.keptCount, 4)
        selection.toggleKeep("a2")
        XCTAssertTrue(selection.keep.contains("a2"))
        // An unknown id changes nothing.
        selection.toggleKeep("nope")
        XCTAssertEqual(selection.keep.count, 5)
    }

    func testSelectDayReplacesSelection() {
        let selection = makeSelection()
        selection.toggleSelection("b1")
        XCTAssertEqual(selection.selected, ["b1"])
        let dayOneKey = selection.days[1].key
        selection.select(day: dayOneKey)
        XCTAssertEqual(selection.selected, ["a1", "a2", "a3"])
        selection.select(day: selection.days[0].key)
        XCTAssertEqual(selection.selected, ["b1", "b2"])

        // Shift-click extends from the last clicked file, across days, in display order.
        selection.clearSelection()
        selection.toggleSelection("b2")
        selection.extendSelection(to: "a2")
        XCTAssertEqual(selection.selected, ["b2", "a1", "a2"])

        // Bulk skip and keep act on the selection.
        selection.setKeepForSelection(false)
        XCTAssertEqual(selection.keep, ["a3", "b1"])
        selection.setKeepForSelection(true)
        XCTAssertEqual(selection.keep, ["a1", "a2", "a3", "b1", "b2"])
    }

    func testApplyCollectionToSelection() {
        let selection = makeSelection()
        selection.select(day: selection.days[0].key)
        selection.applyCollection("Sinaia")
        selection.applyCollection("  Sinaia ")
        selection.applyCollection("   ")
        XCTAssertEqual(selection.collections, ["b1": ["Sinaia"], "b2": ["Sinaia"]])
        selection.select(day: selection.days[1].key)
        selection.toggleSelection("b2")
        selection.applyCollection("Winter")
        XCTAssertEqual(selection.collections["b2"], ["Sinaia", "Winter"])
        XCTAssertEqual(selection.collections["a1"], ["Winter"])
        XCTAssertEqual(selection.collectionNames, ["Sinaia", "Winter"])
        // One file from the details drawer.
        selection.addCollection("Dogs", to: "a3")
        selection.addCollection("Dogs", to: "a3")
        XCTAssertEqual(selection.collections["a3"], ["Winter", "Dogs"])
        XCTAssertEqual(selection.count(inCollection: "Winter"), 4)
    }

    func testDecisionsCarryCollections() {
        let selection = makeSelection()
        selection.toggleSelection("a1")
        selection.applyCollection("Dogs")
        selection.toggleKeep("b2")
        let decisions = selection.decisions()
        XCTAssertEqual(decisions.map(\.itemID), ["b1", "b2", "a1", "a2", "a3"])
        XCTAssertEqual(decisions.first { $0.itemID == "a1" }, ReviewDecision(itemID: "a1", keep: true, collections: ["Dogs"]))
        XCTAssertEqual(decisions.first { $0.itemID == "b2" }, ReviewDecision(itemID: "b2", keep: false, collections: []))
        XCTAssertEqual(decisions.filter(\.keep).count, 4)
    }

    func testADecisionGoesOnToTheNextPhotoWithoutOne() {
        let selection = makeSelection()
        XCTAssertEqual(selection.current?.id, "b1")
        XCTAssertNil(selection.pile(of: "b1"), "nobody decided, and it is imported")
        XCTAssertEqual(selection.keptCount, 5)
        selection.decide(.skip)
        XCTAssertEqual(selection.pile(of: "b1"), .skip)
        XCTAssertEqual(selection.keptCount, 4)
        XCTAssertEqual(selection.current?.id, "b2")
        // ← and → decide nothing.
        selection.move(by: 2)
        XCTAssertEqual(selection.current?.id, "a2")
        selection.decide(.keep)
        XCTAssertEqual(selection.current?.id, "a3")
        selection.decide(.keep)
        XCTAssertTrue(selection.isAtEnd, "it never starts again by itself, also with photos in no pile")
        XCTAssertEqual(selection.ids(in: .keep), ["a2", "a3"], "the last one is on top")
        XCTAssertEqual(selection.keptCount, 4, "photos without a pile are imported too")
        XCTAssertEqual(selection.openCount, 2)

        selection.move(by: -1)
        selection.move(by: -5)
        XCTAssertEqual(selection.current?.id, "b1")
        selection.decide(.keep)
        XCTAssertEqual(selection.ids(in: .skip), [])
        XCTAssertEqual(selection.ids(in: .keep), ["a2", "a3", "b1"], "the other key moves the photo")
        XCTAssertEqual(selection.current?.id, "b2")
    }

    func testTheEndAndGoAgain() {
        let selection = makeSelection()
        for _ in 0..<5 {
            XCTAssertFalse(selection.isAtEnd)
            selection.decide(.keep)
        }
        XCTAssertTrue(selection.isAtEnd)
        XCTAssertNil(selection.current)
        selection.decide(.skip)
        XCTAssertEqual(selection.keptCount, 5, "after the last photo nothing is decided")
        selection.move(by: 1)
        XCTAssertTrue(selection.isAtEnd)
        selection.move(by: -1)
        XCTAssertEqual(selection.current?.id, "a3", "← goes back to the last photo")
        selection.move(by: 1)
        XCTAssertTrue(selection.isAtEnd, "→ goes to the end again")

        selection.goAgain()
        XCTAssertEqual(selection.current?.id, "b1")
        XCTAssertEqual(selection.pile(of: "b1"), .keep, "the decisions stay")
        selection.decide(.skip)
        XCTAssertEqual(selection.current?.id, "b2", "one by one to the end")
        for _ in 0..<4 { selection.decide(.keep) }
        XCTAssertTrue(selection.isAtEnd)
        XCTAssertEqual(selection.keptCount, 4)
    }

    /// Without a decision, → still arrives at the end, and everything is imported.
    func testLookingAtEveryPhotoEndsToo() {
        let selection = makeSelection()
        for _ in 0..<5 { selection.move(by: 1) }
        XCTAssertTrue(selection.isAtEnd)
        XCTAssertEqual(selection.keptCount, 5)
        XCTAssertEqual(selection.openCount, 5)
        // "Go again" shows them in order, also the ones without a pile.
        selection.goAgain()
        selection.decide(.skip)
        XCTAssertEqual(selection.current?.id, "b2")
    }

    func testGoAgainThroughOnePile() {
        let selection = makeSelection()
        for pile: ImportSelection.Pile in [.skip, .keep, .skip, .keep] { selection.decide(pile) }
        selection.move(by: 1)  // a3 has no pile.
        XCTAssertTrue(selection.isAtEnd)

        selection.goAgain(.pile(.skip))
        XCTAssertEqual(selection.current?.id, "b1")
        XCTAssertEqual(selection.roundCount, 2)
        XCTAssertNil(selection.neighbour(-1))
        XCTAssertEqual(selection.neighbour(1)?.id, "a1")
        selection.decide(.keep)
        XCTAssertEqual(selection.current?.id, "a1", "only this pile")
        selection.move(by: -1)
        XCTAssertEqual(selection.current?.id, "b1", "it changed its pile and is still in the round")
        selection.move(by: 1)
        selection.decide(.skip)
        XCTAssertTrue(selection.isAtEnd, "the end of the pile is the end")

        selection.goAgain(.open)
        XCTAssertEqual(selection.current?.id, "a3")
        XCTAssertEqual(selection.roundCount, 1)
        selection.goAgain(.coming)
        XCTAssertEqual(selection.roundCount, 4, "photos in no pile come in too")
        selection.goAgain(.pile(.keep))
        XCTAssertEqual(selection.roundCount, 3)

        // Undo of a photo that is not in the round goes back to all photos.
        selection.goAgain(.pile(.skip))
        XCTAssertEqual(selection.current?.id, "a1")
        selection.undo()  // b1 was in Skip before.
        XCTAssertEqual(selection.current?.id, "b1")
        XCTAssertNil(selection.again)
        XCTAssertEqual(selection.roundCount, 5)

        // An empty pile has nothing to look at.
        let fresh = makeSelection()
        fresh.goAgain(.pile(.skip))
        XCTAssertNil(fresh.again)
        XCTAssertEqual(fresh.roundCount, 5)
    }

    /// The user leaves the importer at the end, or in the middle of a pile, and comes back.
    func testTheEndAndTheRoundAreThereAgain() {
        let earlier = makeSelection()
        for _ in 0..<3 { earlier.decide(.skip) }
        for _ in 0..<2 { earlier.move(by: 1) }
        XCTAssertTrue(earlier.isAtEnd)
        let atEnd = makeSelection()
        atEnd.resume(earlier)
        XCTAssertTrue(atEnd.isAtEnd)
        atEnd.move(by: -1)
        XCTAssertEqual(atEnd.current?.id, "a3")

        earlier.goAgain(.pile(.skip))
        earlier.move(by: 1)
        let inPile = makeSelection()
        inPile.resume(earlier)
        XCTAssertEqual(inPile.again, .pile(.skip))
        XCTAssertEqual(inPile.current?.id, "b2")
        XCTAssertEqual(inPile.roundCount, 3)
    }

    func testUndoTakesTheLastDecisionBack() {
        let selection = makeSelection()
        XCTAssertFalse(selection.canUndo)
        selection.decide(.skip)
        selection.decide(.keep)
        selection.move(by: -1)
        selection.decide(.keep)  // b2 is there already: nothing to take back.
        selection.show("b1")
        selection.decide(.keep)
        XCTAssertEqual(selection.ids(in: .keep), ["b2", "b1"])

        selection.undo()
        XCTAssertEqual(selection.current?.id, "b1")
        XCTAssertEqual(selection.pile(of: "b1"), .skip, "where it was before")
        selection.undo()
        XCTAssertEqual(selection.current?.id, "b2")
        XCTAssertNil(selection.pile(of: "b2"))
        selection.undo()
        XCTAssertEqual(selection.current?.id, "b1")
        XCTAssertEqual(selection.keptCount, 5)
        XCTAssertFalse(selection.canUndo)

        for _ in 0..<5 { selection.decide(.skip) }
        XCTAssertTrue(selection.isAtEnd)
        selection.undo()
        XCTAssertEqual(selection.current?.id, "a3", "also from the end")
    }

    /// The import has read the decisions: nothing changes until it says how it went.
    func testNothingChangesWhileAnImportStarts() {
        let selection = makeSelection()
        selection.decide(.skip)
        let state = ImportReviewState(cardID: "card")
        state.selection = selection
        state.starting = true
        selection.decide(.skip)
        selection.undo()
        selection.toggleKeep("a1")
        selection.setKeep(["a2"], false)
        selection.addCollection("Dogs", to: "a1")
        XCTAssertEqual(selection.ids(in: .skip), ["b1"])
        XCTAssertEqual(selection.current?.id, "b2")
        XCTAssertEqual(selection.collectionNames, [])
        state.starting = false
        selection.undo()
        XCTAssertEqual(selection.keptCount, 5)
    }

    func testAllPhotosAndThePilesAreOneTruth() {
        let selection = makeSelection()
        selection.toggleKeep("a1")
        XCTAssertEqual(selection.ids(in: .skip), ["a1"])
        selection.decide(.keep)
        selection.setKeep(["b1", "b2", "a1", "nope"], false)
        XCTAssertEqual(selection.ids(in: .skip), ["a1", "b1", "b2"], "one that is there already does not move")
        XCTAssertEqual(selection.ids(in: .keep), [])
        selection.setKeep(["b1"], true)
        XCTAssertNil(selection.pile(of: "b1"), "brought back")
        XCTAssertEqual(selection.decisions().filter(\.keep).map(\.itemID), ["b1", "a2", "a3"])
        selection.selectAll()
        XCTAssertEqual(selection.selected.count, 5)
    }
}

final class SetupRulesTests: XCTestCase {
    func testPassphraseRules() {
        XCTAssertEqual(PassphraseRules.problem("short", "short"), .tooShort)
        XCTAssertEqual(PassphraseRules.problem("correct horse battery", "correct horse batterY"), .different)
        XCTAssertNil(PassphraseRules.problem("correct horse battery", "correct horse battery"))
        XCTAssertNil(PassphraseRules.problem("123456789012", "123456789012"))
    }

    func testRecoveryConfirmationNeedsLastSixCharacters() {
        let key = "AGE-SECRET-KEY-1QQQQQQQQQABCDEF"
        XCTAssertTrue(RecoveryConfirmation.matches(typed: "ABCDEF", key: key))
        XCTAssertTrue(RecoveryConfirmation.matches(typed: " abcdef ", key: key))
        XCTAssertFalse(RecoveryConfirmation.matches(typed: "BCDEF", key: key))
        XCTAssertFalse(RecoveryConfirmation.matches(typed: "QABCDE", key: key))
    }

    func testCardTextsSayAlreadyInLibrary() {
        let card = CardSummary(
            id: "c", volumeName: "LUMIX", cameraModel: "DC-S5M2X", cameraSerial: nil, newCount: 29,
            newBytes: 11_500_000_000, alreadyBackedUpCount: 6)
        XCTAssertEqual(CardTexts.title(card), "LUMIX S5IIX card")
        XCTAssertEqual(
            CardTexts.body(card),
            "29 new photos and videos, \(Formats.bytes(11_500_000_000)). 6 older files are already in your library.")
        var deleted = card
        deleted.deletedCount = 5
        XCTAssertEqual(
            CardTexts.body(deleted), "29 new photos and videos, \(Formats.bytes(11_500_000_000)). 1 older file is already in your library.")
        deleted.deletedCount = 6
        XCTAssertEqual(CardTexts.body(deleted), "29 new photos and videos, \(Formats.bytes(11_500_000_000)).")
        var none = card
        none.alreadyBackedUpCount = 0
        XCTAssertEqual(CardTexts.body(none), "29 new photos and videos, \(Formats.bytes(11_500_000_000)).")
    }

}
