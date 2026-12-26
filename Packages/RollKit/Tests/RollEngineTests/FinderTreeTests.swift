import Foundation
@testable import RollCore
@testable import RollEngine
import XCTest

/// The Finder folder's tree: `YYYY/MM/<originalName>` of the library's originals (photos and videos), never
/// deleted ones, and the read-only XPC service the File Provider extension uses.
final class FinderTreeTests: XCTestCase {
    private var counter = 0

    /// A UTC date.
    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12, _ minute: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    @discardableResult
    private func insert(
        _ engine: Engine, name: String, at captureDate: Date, offset: Int? = 0, kind: MediaKind = .photo,
        size: Int64 = 100, localPath: String? = nil
    ) throws -> Int64 {
        counter += 1
        let asset = try engine.catalog.insertAsset(
            Asset(
                contentHash: String(format: "%064x", counter), originalName: name, kind: kind, captureDate: captureDate,
                timeZoneOffsetSeconds: offset, byteSize: size, remoteID: "remote\(counter)", localPath: localPath,
                localVerified: localPath != nil),
            subjects: [], collections: [])
        return try XCTUnwrap(asset.id)
    }

    // MARK: - Tree

    func testRootListsYears() throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine(start: false)
        try insert(engine, name: "A.RW2", at: date(2025, 12, 31))
        try insert(engine, name: "B.RW2", at: date(2026, 6, 2))
        try insert(engine, name: "C.MOV", at: date(2026, 6, 20), kind: .video)
        // 23:30 UTC on 30 June is 1 July in the capture's own time zone (+01:00).
        try insert(engine, name: "D.RW2", at: date(2026, 6, 30, 23, 30), offset: 3600)

        let root = engine.finderChildren(path: "")
        XCTAssertEqual(root.map(\.name), ["2025", "2026"])
        XCTAssertEqual(root.map(\.path), ["2025", "2026"])
        XCTAssertTrue(root.allSatisfy(\.isFolder))
        XCTAssertTrue(root.allSatisfy { $0.assetID == 0 })
        XCTAssertEqual(engine.finderChildren(path: "/").map(\.name), ["2025", "2026"], "a leading slash means the root too")

        let year = engine.finderChildren(path: "2026")
        XCTAssertEqual(year.map(\.name), ["06", "07"])
        XCTAssertEqual(year.map(\.path), ["2026/06", "2026/07"])
        XCTAssertTrue(year.allSatisfy(\.isFolder))
        XCTAssertEqual(engine.finderChildren(path: "2025").map(\.name), ["12"])
        XCTAssertEqual(engine.finderChildren(path: "2026/07").map(\.name), ["D.RW2"])

        // Unknown or odd paths list nothing.
        for path in ["2024", "2026/05", "2026/06/B.RW2", "abcd", "2026/6", "../2026"] {
            XCTAssertEqual(engine.finderChildren(path: path), [], path)
        }
    }

    func testMonthListsFilesAndDisambiguatesNames() throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine(start: false)
        let first = try insert(engine, name: "P1000001.RW2", at: date(2026, 6, 1), size: 1_000)
        let video = try insert(engine, name: "P1000002.MOV", at: date(2026, 6, 2), kind: .video, size: 5_000)
        // Two cards both had a P1000001.RW2; a lower-case one clashes too (Finder's names are case-insensitive).
        let second = try insert(engine, name: "P1000001.RW2", at: date(2026, 6, 3), size: 2_000)
        let third = try insert(engine, name: "p1000001.rw2", at: date(2026, 6, 4), size: 3_000)
        // A real file called "P1000001 (2).RW2" is not renamed; the clash after it takes the next free number.
        let real = try insert(engine, name: "P1000001 (2).RW2", at: date(2026, 6, 5))
        let noExtension = try insert(engine, name: "README", at: date(2026, 6, 6))
        let noExtensionAgain = try insert(engine, name: "README", at: date(2026, 6, 7))

        let month = engine.finderChildren(path: "2026/06")
        let byID = Dictionary(uniqueKeysWithValues: month.map { ($0.assetID, $0) })
        XCTAssertEqual(month.count, 7)
        XCTAssertEqual(byID[first]?.name, "P1000001.RW2")
        XCTAssertEqual(byID[video]?.name, "P1000002.MOV")
        XCTAssertEqual(byID[second]?.name, "P1000001 (3).RW2")
        XCTAssertEqual(byID[third]?.name, "p1000001 (4).rw2")
        XCTAssertEqual(byID[real]?.name, "P1000001 (2).RW2")
        XCTAssertEqual(byID[noExtension]?.name, "README")
        XCTAssertEqual(byID[noExtensionAgain]?.name, "README (2)")
        XCTAssertEqual(Set(month.map { $0.name.lowercased() }).count, 7, "every name is unique")
        XCTAssertEqual(byID[second]?.path, "2026/06/#\(second)", "a file's identifier is its asset, not its name")
        XCTAssertEqual(byID[second]?.size, 2_000)
        XCTAssertEqual(byID[video]?.size, 5_000)
        XCTAssertEqual(byID[first]?.modified, date(2026, 6, 1))
        XCTAssertTrue(month.allSatisfy { !$0.isFolder })
        // The same listing every time (the names are the items' identifiers in Finder).
        XCTAssertEqual(engine.finderChildren(path: "2026/06"), month)
        XCTAssertEqual(engine.finderChildren(path: "/2026/06/"), month)
    }

    func testDeletedAssetsHidden() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine(start: false)
        let kept = try insert(engine, name: "P1.RW2", at: date(2026, 6, 1))
        let deletedTwin = try insert(engine, name: "P1.RW2", at: date(2026, 5, 31, 23), offset: 7200)
        let onlyInJuly = try insert(engine, name: "P2.RW2", at: date(2026, 7, 1))
        let onlyIn2025 = try insert(engine, name: "P3.RW2", at: date(2025, 1, 1))
        XCTAssertEqual(engine.finderChildren(path: "2026/06").count, 2)
        let before = engine.finderChangeToken()

        try await engine.deleteAssets(ids: [deletedTwin, onlyInJuly, onlyIn2025])
        XCTAssertNotEqual(engine.finderChangeToken(), before, "the change token moves when the tree changes")

        XCTAssertEqual(engine.finderChildren(path: "").map(\.name), ["2026"])
        XCTAssertEqual(engine.finderChildren(path: "2026").map(\.name), ["06"])
        let month = engine.finderChildren(path: "2026/06")
        XCTAssertEqual(month.map(\.assetID), [kept])
        XCTAssertEqual(month.map(\.name), ["P1.RW2"], "a deleted twin takes no name")
        XCTAssertEqual(engine.finderChildren(path: "2026/07"), [])

        await XCTAssertThrowsErrorAsync(try await engine.finderOriginal(assetID: deletedTwin))
        await XCTAssertThrowsErrorAsync(try await engine.finderOriginal(assetID: 9_999))

        let token = engine.finderChangeToken()
        XCTAssertEqual(engine.finderChangeToken(), token, "the same tree has the same token")
        try await engine.restoreAssets(ids: [onlyInJuly])
        XCTAssertNotEqual(engine.finderChangeToken(), token)
        XCTAssertEqual(engine.finderChildren(path: "2026").map(\.name), ["06", "07"])
    }

    func testIdentifiersFollowTheAssetNotTheName() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine(start: false)
        let earlier = try insert(engine, name: "P1.RW2", at: date(2026, 6, 1))
        let later = try insert(engine, name: "P1.RW2", at: date(2026, 6, 2))
        var month = engine.finderChildren(path: "2026/06")
        XCTAssertEqual(month.map(\.path), ["2026/06/#\(earlier)", "2026/06/#\(later)"])
        XCTAssertEqual(month.map(\.name), ["P1.RW2", "P1 (2).RW2"])

        // The earlier twin goes: the later one keeps its identifier, and only its name changes (a rename in Finder).
        try await engine.deleteAssets(ids: [earlier])
        month = engine.finderChildren(path: "2026/06")
        XCTAssertEqual(month.map(\.path), ["2026/06/#\(later)"])
        XCTAssertEqual(month.map(\.name), ["P1.RW2"])
        XCTAssertEqual(month.map(\.assetID), [later])

        // An import of an earlier twin does not take the identifier either.
        let imported = try insert(engine, name: "P1.RW2", at: date(2026, 6, 1, 6))
        month = engine.finderChildren(path: "2026/06")
        XCTAssertEqual(month.first { $0.assetID == later }?.path, "2026/06/#\(later)")
        XCTAssertEqual(month.first { $0.assetID == later }?.name, "P1 (2).RW2")
        XCTAssertEqual(month.first { $0.assetID == imported }?.path, "2026/06/#\(imported)")
        XCTAssertEqual(engine.finderChildren(path: "2026/06/#\(later)"), [], "a file lists nothing")
    }

    func testChangeTokenSeesWhichAssetsAreInTheLibrary() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine(start: false)
        var ids: [Int64] = []
        for day in 1...5 { ids.append(try insert(engine, name: "P\(day).RW2", at: date(2026, 6, day))) }

        // {1, 4, 5} and {2, 3, 5}: the same count, maximum and sum (also of any linear function of the ids). The
        // token must still differ.
        try await engine.deleteAssets(ids: [ids[1], ids[2]])
        let firstAndLast = engine.finderChangeToken()
        try await engine.restoreAssets(ids: [ids[1], ids[2]])
        try await engine.deleteAssets(ids: [ids[0], ids[3]])
        let middleTwo = engine.finderChangeToken()
        XCTAssertNotEqual(firstAndLast, middleTwo)
        XCTAssertGreaterThanOrEqual(middleTwo, 0)
        try await engine.restoreAssets(ids: [ids[0], ids[3]])
        try await engine.deleteAssets(ids: [ids[1], ids[2]])
        XCTAssertEqual(engine.finderChangeToken(), firstAndLast, "the same tree gives the same token")
    }

    // MARK: - XPC service

    func testFinderServiceListsAndOpensOriginalsReadOnly() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine(start: false)
        let file = h.library.appendingPathComponent("P1.RW2")
        let bytes = Data((0..<4096).map { UInt8($0 % 251) })
        try bytes.write(to: file)
        let id = try insert(engine, name: "P1.RW2", at: date(2026, 6, 1), size: Int64(bytes.count), localPath: file.path)

        let server = FinderXPCServer(source: engine, listener: .anonymous(), policy: .acceptAll)
        server.resume()
        defer { server.invalidate() }
        let connection = NSXPCConnection(listenerEndpoint: server.endpoint)
        connection.remoteObjectInterface = RollFinderXPC.interface()
        connection.resume()
        defer { connection.invalidate() }
        let proxy = try XCTUnwrap(connection.remoteObjectProxyWithErrorHandler { error in
            XCTFail("XPC error: \(error)")
        } as? FinderXPCProtocol)

        let entries: [FinderEntry] = await withCheckedContinuation { continuation in
            proxy.children(ofFolder: "2026/06") { continuation.resume(returning: $0) }
        }
        XCTAssertEqual(entries, engine.finderChildren(path: "2026/06"))
        XCTAssertEqual(entries.first?.assetID, id)
        XCTAssertEqual(entries.first?.modified, date(2026, 6, 1))

        let token: Int64 = await withCheckedContinuation { continuation in
            proxy.changeToken { continuation.resume(returning: $0) }
        }
        XCTAssertEqual(token, engine.finderChangeToken())

        let opened: (FileHandle?, String?) = await withCheckedContinuation { continuation in
            proxy.openOriginal(assetID: id) { handle, error in continuation.resume(returning: (handle, error)) }
        }
        let handle = try XCTUnwrap(opened.0, opened.1 ?? "no handle")
        XCTAssertEqual(try handle.readToEnd(), bytes)
        // The handle is read-only: writing through it fails.
        XCTAssertThrowsError(try handle.write(contentsOf: Data([1])))
        try handle.close()

        let missing: (FileHandle?, String?) = await withCheckedContinuation { continuation in
            proxy.openOriginal(assetID: 9_999) { handle, error in continuation.resume(returning: (handle, error)) }
        }
        XCTAssertNil(missing.0)
        XCTAssertNotNil(missing.1)

        // The service offers listing, opening and the move to Recently Deleted only.
        XCTAssertFalse(FinderXPCServer.ExportedFinder.instancesRespond(to: NSSelectorFromString("deleteAssets:reply:")))
        XCTAssertFalse(FinderXPCServer.ExportedFinder.instancesRespond(to: NSSelectorFromString("purgeDeleted:reply:")))
        XCTAssertEqual(FinderXPCServer.ExportedFinder.self.conforms(to: RollXPCProtocol.self), false)
    }

    func testFinderDeleteMovesTheOriginalToRecentlyDeleted() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine(start: false)
        let gone = try insert(engine, name: "P1.RW2", at: date(2026, 6, 1))
        let kept = try insert(engine, name: "P2.RW2", at: date(2026, 6, 2))

        let server = FinderXPCServer(source: engine, listener: .anonymous(), policy: .acceptAll)
        server.resume()
        defer { server.invalidate() }
        let connection = NSXPCConnection(listenerEndpoint: server.endpoint)
        connection.remoteObjectInterface = RollFinderXPC.interface()
        connection.resume()
        defer { connection.invalidate() }
        let proxy = try XCTUnwrap(connection.remoteObjectProxyWithErrorHandler { error in
            XCTFail("XPC error: \(error)")
        } as? FinderXPCProtocol)

        let first: String? = await withCheckedContinuation { continuation in
            proxy.moveToRecentlyDeleted(assetID: gone) { continuation.resume(returning: $0) }
        }
        XCTAssertNil(first)
        XCTAssertEqual(engine.finderChildren(path: "2026/06").map(\.assetID), [kept])
        let asset = try XCTUnwrap(try engine.catalog.asset(id: gone))
        XCTAssertNotNil(asset.deletedAt, "a delete in Finder is a delete in Roll: the asset is in Recently Deleted")

        // Already deleted, or unknown: refused with a text.
        let again: String? = await withCheckedContinuation { continuation in
            proxy.moveToRecentlyDeleted(assetID: gone) { continuation.resume(returning: $0) }
        }
        XCTAssertNotNil(again)
        let unknown: String? = await withCheckedContinuation { continuation in
            proxy.moveToRecentlyDeleted(assetID: 9_999) { continuation.resume(returning: $0) }
        }
        XCTAssertNotNil(unknown)

        // Restore in Roll brings it back to Finder.
        try await engine.restoreAssets(ids: [gone])
        XCTAssertEqual(engine.finderChildren(path: "2026/06").map(\.assetID), [gone, kept])
    }

    func testFinderServiceRequirementIsTheExtensionOfTheSameTeam() {
        XCTAssertEqual(RollFinderXPC.serviceName(teamID: "ABCDE12345"), "ABCDE12345.app.roll.finder")
        XCTAssertEqual(
            RollFinderXPC.clientRequirement(teamID: "ABCDE12345"),
            #"anchor apple generic and identifier "app.roll.Roll.Finder" and certificate leaf[subject.OU] = "ABCDE12345""#)
        XCTAssertNil(RollFinderXPC.clientRequirement(teamID: ""))
        XCTAssertNil(RollFinderXPC.serviceName(teamID: "bad team"))
        XCTAssertEqual(FinderXPCServer.policy(teamID: nil), .refuseAll(reason: FinderXPCServer.noTeamReason))
        XCTAssertEqual(
            FinderXPCServer.policy(teamID: "ABCDE12345"),
            .requirement(RollFinderXPC.clientRequirement(teamID: "ABCDE12345")!))
    }
}

private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T, file: StaticString = #filePath, line: UInt = #line
) async {
    do {
        _ = try await expression()
        XCTFail("expected an error", file: file, line: line)
    } catch {}
}
