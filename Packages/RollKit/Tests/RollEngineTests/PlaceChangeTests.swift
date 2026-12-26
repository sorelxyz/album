import Foundation
@testable import RollCore
@testable import RollEngine
@testable import RollSync
import XCTest

/// Another backup place takes the role of one that has the only readable copy of some originals: these come back to this Mac
/// first, or the user says that the old place is lost.
final class PlaceChangeTests: XCTestCase {
    /// The settings of the same place at another address.
    private func moved(_ library: SpaceLibrary, _ id: String) throws -> DestinationSettings {
        var place = try XCTUnwrap(try library.mac.savedConfig().destinations.first { $0.id == id })
        if place.kind == .s3 { place.endpoint = "https://s3.other.test" } else { place.host = "other.example.test" }
        return place
    }

    /// Every original is only in the backup.
    private func library(_ names: [String] = ["A.JPG", "B.JPG"], coldIsArchive: Bool = false) async throws -> SpaceLibrary {
        let library = try await SpaceLibrary(self, names: names)
        let engine = try await library.open(limit: 0)
        for name in names {
            let path = try library.path(name), reason = await engine.removeOriginal(assetID: try library.mac.id(name))
            XCTAssertNil(reason)
            try library.assertGone(name, from: path)
        }
        if coldIsArchive {
            library.clouds.cold.refuseDownloads { $0.hasPrefix("20") }
            try await engine.changeConfig { config in
                for index in config.destinations.indices where config.destinations[index].id == "cold" {
                    config.destinations[index].storageClass = "DEEP_ARCHIVE"
                }
            }
        }
        return library
    }

    private func assertRefused(
        _ library: SpaceLibrary, _ place: DestinationSettings, count: Int, name: String, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let engine = try XCTUnwrap(library.mac.engine)
        let (config, jobs, checks) = (try library.mac.savedConfig(), try engine.catalog.allJobs(), try engine.catalog.placeChecks())
        do {
            try await engine.saveDestination(place, secret: nil)
            XCTFail("the place was replaced", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? EngineError, .originalsOnlyThere(count: count, place: name), file: file, line: line)
        }
        XCTAssertEqual(try library.mac.savedConfig(), config, "nothing changes before the refusal", file: file, line: line)
        XCTAssertEqual(try engine.catalog.placeChecks(), checks, file: file, line: line)
        XCTAssertEqual(try engine.catalog.allJobs().filter { $0.assetID != nil }.map(\.status),
            jobs.filter { $0.assetID != nil }.map(\.status), file: file, line: line)
    }

    private func assertEveryOriginalIsHere(_ library: SpaceLibrary, file: StaticString = #filePath, line: UInt = #line) throws {
        for name in library.names { try library.assertStays(name, file: file, line: line) }
    }

    /// The first change is safe: the other place has everything. The second one has to wait for what the first new place does
    /// not have yet.
    func testTwoPlacesOneAfterTheOther() async throws {
        let library = try await library()
        var engine = try XCTUnwrap(library.mac.engine)
        try await engine.saveDestination(moved(library, "hot"), secret: nil)
        try await assertRefused(library, moved(library, "cold"), count: 2, name: "Cloud copy 2")

        engine = try await library.open(limit: 0, start: true)
        try await library.mac.wait("the photos in the new place, or on this Mac") {
            try engine.catalog.originalsOnly(in: "cold", besides: ["hot"]).isEmpty
        }
        try await engine.saveDestination(moved(library, "cold"), secret: nil)
        try await library.mac.settle()
        for name in library.names { try library.assertInBothPlaces(name) }
    }

    /// A cold archive needs hours before anything can be read there: it does not count. Nothing lacks these photos, so nothing
    /// else would bring them back, and the limit would take them away again.
    func testTheOtherPlaceIsAColdArchive() async throws {
        let library = try await library(coldIsArchive: true)
        try await assertRefused(library, moved(library, "hot"), count: 2, name: "Cloud copy 1")
        let engine = try await library.open(limit: 0, start: true)
        let waiting = await engine.spaceStatus().placeChange
        XCTAssertNotNil(waiting, "the wish is known after a new start")
        try await library.mac.wait("the originals on this Mac") { try library.names.allSatisfy { try library.mac.asset($0).localPath != nil } }
        try await library.mac.wait("a look at the space") { await engine.isSpaceWorkDone }
        try assertEveryOriginalIsHere(library)
        let reason = await engine.removeOriginal(assetID: try library.mac.id("A.JPG"))
        XCTAssertEqual(reason, .blocked(.placeChanges(place: "Cloud copy 1")), "the limit waits for the change")
        let status = await engine.spaceStatus()
        XCTAssertEqual(status.placeChange,
            "You can change Cloud copy 1 now. No original is only there. Until then, every original stays on this Mac, for 7 days at most.")
        XCTAssertNil(status.blockedReason, "one sentence says it")

        try await engine.saveDestination(moved(library, "hot"), secret: nil)
        let after = await engine.spaceStatus()
        XCTAssertNil(after.placeChange)
        try await library.mac.settle()
        for name in library.names { try library.assertInBothPlaces(name) }
    }

    /// The other place has every original.
    func testTheArchiveItselfCanGo() async throws {
        let library = try await library(coldIsArchive: true)
        try await library.mac.engine?.saveDestination(moved(library, "cold"), secret: nil)
        XCTAssertEqual(try library.mac.savedConfig().destinations.last?.endpoint, "https://s3.other.test")
    }

    /// The wish ends by itself, so that the limit counts again.
    func testAWishThatNobodyFollowsEnds() async throws {
        let library = try await library(["A.JPG"], coldIsArchive: true)
        try await assertRefused(library, moved(library, "hot"), count: 1, name: "Cloud copy 1")
        library.mac.clock.advance(days: 8)
        let engine = try await library.open(limit: 0, start: true)
        try await library.mac.wait("a look at the space") { await engine.isSpaceWorkDone }
        let status = await engine.spaceStatus()
        XCTAssertNil(status.placeChange)
        XCTAssertNil(try library.mac.asset("A.JPG").localPath)
    }

    /// A place that is lost for good: the question comes, and only the second answer passes.
    func testAPlaceThatIsLost() async throws {
        let library = try await library(coldIsArchive: true)
        library.clouds.hot.isDown = true
        try await assertRefused(library, moved(library, "hot"), count: 2, name: "Cloud copy 1")
        var engine = try await library.open(limit: 0, start: true, asksWhoIsActive: false)
        try await library.mac.wait("the reason") {
            await engine.spaceStatus().placeChange == "2 originals are still only in Cloud copy 1. Cloud copy 1 does not answer now."
        }
        await library.mac.quit()
        engine = try await library.open(limit: 0, asksWhoIsActive: false)
        try await engine.saveDestination(moved(library, "hot"), secret: nil, anyway: true)
        XCTAssertEqual(try library.mac.savedConfig().destinations.first?.host, "other.example.test")
        let status = await engine.spaceStatus()
        XCTAssertNil(status.placeChange)
    }

    func testNoRoomForTheOriginals() async throws {
        let library = try await library(["A.JPG"], coldIsArchive: true)
        try await assertRefused(library, moved(library, "hot"), count: 1, name: "Cloud copy 1")
        let engine = try await library.open(limit: 0, start: true, change: { $0.freeBytes = { _ in 19_000_000_000 } })
        try await library.mac.wait("the reason") {
            await engine.spaceStatus().placeChange
                == "1 original is still only in Cloud copy 1. This Mac needs more free space to bring it back."
        }
        XCTAssertNil(try library.mac.asset("A.JPG").localPath)
    }

    /// Every original is here, or the other place has it: no question.
    func testNoQuestionWithoutNeed() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG"])
        let engine = try await library.open(limit: nil)
        for id in ["hot", "cold"] { try await engine.saveDestination(moved(library, id), secret: nil) }
        XCTAssertEqual(try library.mac.savedConfig().destinations.map(\.id), ["hot", "cold"])
        let status = await engine.spaceStatus()
        XCTAssertNil(status.placeChange)
    }

    /// The call of today is the one that an older helper knows, and one without the new word is no "anyway".
    func testTheCallOfToday() throws {
        let place = DestinationSettings(id: "cold", kind: .s3, bucket: "b")
        let plain = String(decoding: try JSONEncoder().encode(EngineRequest.saveDestination(place, secret: "s")), as: UTF8.self)
        XCTAssertFalse(plain.contains("anyway"), plain)
        let old = Data(#"{"saveDestination":{"_0":{"id":"cold","kind":"s3","bucket":"b"},"secret":"s"}}"#.utf8)
        guard case .saveDestination(let settings, let secret, let anyway) = try JSONDecoder().decode(EngineRequest.self, from: old)
        else { return XCTFail("another request") }
        XCTAssertEqual(settings, place)
        XCTAssertEqual(secret, "s")
        XCTAssertNil(anyway)
        let error = EngineError.originalsOnlyThere(count: 1240, place: "Cloud copy 1")
        XCTAssertEqual(XPCErrorWire.decode(XPCErrorWire.encode(error)) as? EngineError, error)
        XCTAssertEqual(error.errorDescription, "\(1240.formatted()) originals are only in Cloud copy 1. Album brings them back to "
            + "this Mac first. Wait until they are here, then change the place.")
    }
}
