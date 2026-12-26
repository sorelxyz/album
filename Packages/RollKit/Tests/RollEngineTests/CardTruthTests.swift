import Foundation
import RollCore
@testable import RollEngine
import RollIngest
@testable import RollSync
import XCTest

/// The engine counts the files it does not import, and a card it cannot read fails visibly (final
/// review I4).
final class CardTruthTests: XCTestCase {
    private var locked: [URL] = []

    override func tearDown() {
        for url in locked { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path) }
        super.tearDown()
    }

    private func write(_ card: MountedVolume, _ relative: String) throws {
        let url = card.url.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
    }

    func testOtherFilesAreCountedBeforeAndAfterTheClean() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try write(card, "PRIVATE/AVCHD/BDMV/STREAM/00000.MTS")
        try write(card, "DCIM/100_PANA/P1000001.XMP")
        try write(card, ".Spotlight-V100/Store-V2/x")

        let cardID = try await h.importCard(card, into: engine)
        let cards = await engine.cards()
        let summary = try XCTUnwrap(cards.first { $0.id == cardID })
        XCTAssertEqual(summary.otherFileCount, 2)
        try await h.drain(engine)

        let result = try await engine.cleanCard(cardID: cardID, includeOlderBackedUp: true)

        XCTAssertEqual(result, CleanResult(deleted: 1, refused: 0, skippedNotKept: 0, otherFiles: 2))
        let cardsAfter = await engine.cards()
        let after = try XCTUnwrap(cardsAfter.first { $0.id == cardID })
        XCTAssertEqual(after.otherFileCount, 2)
    }

    func testAnUnreadableCardFolderIsReportedAndNothingIsDeleted() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let card = try h.makeCard(names: ["P1000001.RW2"])
        let cardID = try await h.importCard(card, into: engine)
        try await h.drain(engine)

        // A second DCF folder that cannot be read.
        try write(card, "DCIM/101_PANA/P1010001.RW2")
        let unreadable = card.url.appendingPathComponent("DCIM/101_PANA")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
        locked.append(unreadable)

        do {
            _ = try await engine.cleanCard(cardID: cardID, includeOlderBackedUp: true)
            XCTFail("a card that cannot be read completely must not be cleaned")
        } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: card.url.appendingPathComponent("DCIM/100_PANA/P1000001.RW2").path))

        // Mounted again in that state: the engine says so instead of ignoring the card.
        await engine.handleUnmounted(card.url)
        await engine.handleMountedForTesting(card)
        let health = await engine.status().health
        guard case .attention(let message) = health else { return XCTFail("expected attention, got \(health)") }
        XCTAssertTrue(message.hasPrefix("The card LUMIX could not be read"), message)

        // Readable again: the message goes away.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: unreadable.path)
        await engine.handleMountedForTesting(card)
        let fixed = await engine.status().health
        XCTAssertEqual(fixed, .safe)
    }
}
