import RollCore
import RollEngine
import XCTest

@testable import Roll

/// Which photos have a dot in the library: their backup is not complete.
@MainActor
final class NotSafeYetTests: XCTestCase {
    private let both = NotSafeYet.Places(setUp: ["hot", "cold"], confirmed: ["hot", "cold"])
    private let one = NotSafeYet.Places(setUp: ["hot"], confirmed: ["hot"])

    private func status(_ ids: [String], unchecked: [String] = []) -> EngineStatus {
        EngineStatus(
            health: .safe, pendingUploads: 0, lastSnapshotAt: nil,
            destinations: ids.map {
                DestinationStatus(id: $0, kind: .s3, reachable: true, verifiedBytes: 0, isUnchecked: unchecked.contains($0))
            })
    }

    func testAPhotoIsSafeWhenEveryPlaceThatIsSetUpHasIt() {
        XCTAssertFalse(both.isComplete(.onlyOnThisMac))
        XCTAssertFalse(both.isComplete(.inOneCloud))
        XCTAssertTrue(both.isComplete(.inBothClouds))
        XCTAssertFalse(one.isComplete(.onlyOnThisMac))
        XCTAssertTrue(one.isComplete(.inOneCloud), "with one place, that one is the whole backup")
    }

    func testThePlacesOfAStatus() {
        XCTAssertEqual(NotSafeYet.Places(nil), NotSafeYet.Places())
        XCTAssertEqual(NotSafeYet.Places(status([])), NotSafeYet.Places())
        XCTAssertEqual(NotSafeYet.Places(status(["cold", "hot"])), both)
        XCTAssertEqual(
            NotSafeYet.Places(status(["hot", "cold"], unchecked: ["cold"])), .init(setUp: ["hot", "cold"], confirmed: ["hot"]))
    }

    func testAnUploadTakesAwayItsDot() {
        let known: Set<Int64> = [1, 2, 3]
        XCTAssertEqual(NotSafeYet.waiting(known, [2: .inBothClouds, 3: .inOneCloud, 4: .onlyOnThisMac], both), [1, 3, 4])
        XCTAssertEqual(NotSafeYet.waiting(known, [:], both), known)
    }

    func testNoPlaceMeansNoDots() async throws {
        let (catalog, _) = try library()
        let dots = NotSafeYet(pause: .zero)
        dots.read(catalog, places: .init())
        XCTAssertEqual(dots.photos, .none)
        XCTAssertFalse(dots.photos.contains(1))
    }

    func testADriveThatNobodyLookedAtCountsForNothing() async throws {
        let (catalog, ids) = try library()
        let dots = NotSafeYet(pause: .zero)
        dots.read(catalog, places: .init(setUp: ["hot", "cold"], confirmed: ["hot"]))
        XCTAssertEqual(dots.photos, .all)
        XCTAssertTrue(ids.allSatisfy(dots.photos.contains))
    }

    func testItReadsTheLibraryAndThenFollowsTheUploads() async throws {
        let (catalog, ids) = try library()
        for place in both.setUp { try upload(ids[0], to: place, in: catalog) }
        try upload(ids[1], to: "hot", in: catalog)
        let dots = NotSafeYet(pause: .milliseconds(1))
        dots.read(catalog, places: both)
        try await until { dots.photos == .some([ids[1], ids[2]]) }

        try upload(ids[1], to: "cold", in: catalog)
        dots.readChanges()
        try await until { dots.photos == .some([ids[2]]) }

        for place in both.setUp { try upload(ids[2], to: place, in: catalog) }
        dots.readChanges()
        try await until { dots.photos == .none }
    }

    private func library() throws -> (Catalog, [Int64]) {
        let catalog = try Catalog.inMemory()
        let ids = try (0..<3).map { n in
            try catalog.insertAsset(
                Asset(contentHash: "h\(n)", originalName: "\(n)", kind: .photo, captureDate: Date(), byteSize: 1, remoteID: "r\(n)"),
                subjects: [], collections: []).id!
        }
        return (catalog, ids)
    }

    private func upload(_ id: Int64, to place: String, in catalog: Catalog) throws {
        for role in [ObjectRole.original, .sidecar] {
            _ = try catalog.enqueue(UploadJob(
                assetID: id, role: role, destinationID: place, remoteKey: "\(place)-\(id)-\(role.rawValue)", localFile: "x",
                byteCount: 1, sha256Hex: "", crc64: 0, status: .verified))
        }
    }

    private func until(_ passes: () -> Bool) async throws {
        for _ in 0..<600 where !passes() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(passes())
    }
}
