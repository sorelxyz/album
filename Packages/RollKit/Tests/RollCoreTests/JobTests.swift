import Foundation
@testable import RollCore
import XCTest

func makeJob(
    assetID: Int64?,
    role: ObjectRole = .original,
    destination: String = "hot",
    key: String = "2026/12/abc.age",
    status: UploadStatus = .pending,
    nextAttemptAt: Date? = nil,
    updatedAt: Date = utcDate(2026, 12, 20)
) -> UploadJob {
    UploadJob(
        assetID: assetID,
        role: role,
        destinationID: destination,
        remoteKey: key,
        localFile: "/tmp/staging/abc.age",
        byteCount: 42,
        sha256Hex: String(repeating: "0", count: 64),
        crc64: Int64(bitPattern: 0xFFFF_FFFF_FFFF_FFFE),
        status: status,
        nextAttemptAt: nextAttemptAt,
        updatedAt: updatedAt
    )
}

final class JobTests: XCTestCase {
    func testEnqueueIsUniquePerDestinationAndKey() throws {
        let catalog = try Catalog.inMemory()
        let asset = try catalog.insertAsset(makeAsset(hash: "a"), subjects: [], collections: [])

        let first = try catalog.enqueue(makeJob(assetID: asset.id))
        XCTAssertNotNil(first.id)
        XCTAssertEqual(first.crc64Unsigned, 0xFFFF_FFFF_FFFF_FFFE)

        var again = makeJob(assetID: asset.id)
        again.byteCount = 99
        let second = try catalog.enqueue(again)
        XCTAssertEqual(second, first)

        let cold = try catalog.enqueue(makeJob(assetID: asset.id, destination: "cold"))
        XCTAssertNotEqual(cold.id, first.id)
        let otherKey = try catalog.enqueue(makeJob(assetID: asset.id, key: "2026/12/abc.json.age"))
        XCTAssertNotEqual(otherKey.id, first.id)

        // Snapshot and key jobs have no asset.
        let snapshot = try catalog.enqueue(makeJob(assetID: nil, role: .snapshot, key: "catalog/roll-20261220-120000.sqlite.age"))
        XCTAssertNil(snapshot.assetID)

        XCTAssertEqual(try catalog.jobs(assetID: asset.id!).count, 3)
    }

    func testDueJobsHonourBackoff() throws {
        let catalog = try Catalog.inMemory()
        let asset = try catalog.insertAsset(makeAsset(hash: "a"), subjects: [], collections: [])
        let now = utcDate(2026, 12, 20)

        let ready = try catalog.enqueue(makeJob(assetID: asset.id, key: "k1"))
        let past = try catalog.enqueue(makeJob(assetID: asset.id, key: "k2", status: .failed, nextAttemptAt: now.addingTimeInterval(-1)))
        _ = try catalog.enqueue(makeJob(assetID: asset.id, key: "k3", status: .failed, nextAttemptAt: now.addingTimeInterval(60)))
        _ = try catalog.enqueue(makeJob(assetID: asset.id, key: "k4", status: .verified))
        _ = try catalog.enqueue(makeJob(assetID: asset.id, destination: "cold", key: "k5"))

        XCTAssertEqual(try catalog.dueJobs(destinationID: "hot", now: now, limit: 10).map(\.id), [ready.id, past.id])
        XCTAssertEqual(try catalog.dueJobs(destinationID: "hot", now: now, limit: 1).map(\.id), [ready.id])
        XCTAssertEqual(try catalog.dueJobs(destinationID: "hot", now: now.addingTimeInterval(61), limit: 10).count, 3)

        var updated = ready
        updated.status = .uploading
        updated.attempts = 1
        updated.nextAttemptAt = now.addingTimeInterval(5)
        updated.resumeState = Data([1, 2, 3])
        updated.lastError = "timeout"
        try catalog.update(updated)
        XCTAssertEqual(try catalog.dueJobs(destinationID: "hot", now: now, limit: 10).map(\.id), [past.id])
        XCTAssertEqual(try catalog.jobs(assetID: asset.id!).first { $0.id == ready.id }, updated)
    }

    func testFullyBackedUpNeedsBothRolesOnEveryDestination() throws {
        let catalog = try Catalog.inMemory()
        let asset = try catalog.insertAsset(makeAsset(hash: "a"), subjects: [], collections: [])
        let id = asset.id!
        let destinations = ["hot", "cold"]

        var jobs: [UploadJob] = []
        for destination in destinations {
            jobs.append(try catalog.enqueue(makeJob(assetID: id, role: .original, destination: destination, key: "o")))
            jobs.append(try catalog.enqueue(makeJob(assetID: id, role: .sidecar, destination: destination, key: "s")))
        }
        try catalog.markLocal(assetID: id, path: "/Pictures/Roll Library/2026/12/P1000001.RW2", verified: true)
        XCTAssertFalse(try catalog.isFullyBackedUp(assetID: id, destinationIDs: destinations))

        for (index, var job) in jobs.enumerated() {
            job.status = .verified
            try catalog.update(job)
            let expected = index == jobs.count - 1
            XCTAssertEqual(try catalog.isFullyBackedUp(assetID: id, destinationIDs: destinations), expected, "after job \(index)")
        }
        // A destination without jobs blocks the result.
        XCTAssertFalse(try catalog.isFullyBackedUp(assetID: id, destinationIDs: destinations + ["third"]))
        // No destinations never counts as backed up.
        XCTAssertFalse(try catalog.isFullyBackedUp(assetID: id, destinationIDs: []))
        // The local copy must be verified too.
        try catalog.markLocal(assetID: id, path: "/x", verified: false)
        XCTAssertFalse(try catalog.isFullyBackedUp(assetID: id, destinationIDs: destinations))
        // An original that left this Mac by the space rule is as safe as its two copies.
        try catalog.markLocal(assetID: id, path: nil, verified: false)
        XCTAssertTrue(try catalog.isFullyBackedUp(assetID: id, destinationIDs: destinations))
        XCTAssertThrowsError(try catalog.markLocal(assetID: 9_999, path: nil, verified: false))
    }
}
