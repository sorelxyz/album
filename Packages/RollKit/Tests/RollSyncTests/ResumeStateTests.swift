import Foundation
import XCTest
@testable import RollSync

final class ResumeStateTests: XCTestCase {
    func testS3ResumeStateCodable() throws {
        let state = S3ResumeState(uploadID: "2~abcDEF-123", parts: [1: "\"etag-1\"", 2: "\"etag-2\"", 10_000: "\"etag-last\""])
        let data = try JSONEncoder().encode(state)
        XCTAssertEqual(try JSONDecoder().decode(S3ResumeState.self, from: data), state)
        XCTAssertEqual(try S3ResumeState.decode(data), state)
        XCTAssertEqual(try S3ResumeState.decode(state.encoded()), state)
    }

    func testS3ResumeStateRejectsGarbage() {
        XCTAssertThrowsError(try S3ResumeState.decode(Data("not json".utf8)))
    }

    func testSFTPResumeStateCodable() throws {
        let state = SFTPResumeState(offset: 123_456_789)
        XCTAssertEqual(try SFTPResumeState.decode(state.encoded()), state)
    }

    func testSFTPResumeOffsetUsesSavedAckedOffsetRoundedDown() {
        let kib: Int64 = 1024
        // Saved state is the acknowledged contiguous offset; it is trusted but never beyond the remote size.
        XCTAssertEqual(
            SFTPResumeState.resumeOffset(partialSize: 10_000 * kib, saved: .init(offset: 4_096 * kib + 5), byteCount: 20_000 * kib),
            4_096 * kib)
        XCTAssertEqual(
            SFTPResumeState.resumeOffset(partialSize: 1_000 * kib, saved: .init(offset: 4_000 * kib), byteCount: 20_000 * kib),
            960 * kib)
        XCTAssertEqual(SFTPResumeState.resumeOffset(partialSize: nil, saved: .init(offset: 4_000 * kib), byteCount: 20_000 * kib), 0)
    }

    func testSFTPResumeOffsetWithoutSavedStateSkipsTheInFlightWindow() {
        let kib: Int64 = 1024
        // Without saved state the last in-flight window may hold holes, so it is written again.
        let window = Int64(SFTPDestination.maxWritesInFlight * SFTPDestination.writeSize)
        let size = 10_000 * kib
        let expected = (size - window) / (64 * kib) * (64 * kib)
        XCTAssertEqual(SFTPResumeState.resumeOffset(partialSize: size, saved: nil, byteCount: 20_000 * kib), expected)
        XCTAssertEqual(SFTPResumeState.resumeOffset(partialSize: 100 * kib, saved: nil, byteCount: 20_000 * kib), 0)
        XCTAssertEqual(SFTPResumeState.resumeOffset(partialSize: nil, saved: nil, byteCount: 20_000 * kib), 0)
    }

    func testS3PartPlan() throws {
        let mib = 1 << 20
        let plan = try S3PartPlan(byteCount: Int64(70 * mib), partSize: 64 * mib)
        XCTAssertEqual(plan.count, 2)
        XCTAssertEqual(plan.range(of: 1), 0..<Int64(64 * mib))
        XCTAssertEqual(plan.range(of: 2), Int64(64 * mib)..<Int64(70 * mib))

        let exact = try S3PartPlan(byteCount: Int64(128 * mib), partSize: 64 * mib)
        XCTAssertEqual(exact.count, 2)
        XCTAssertEqual(exact.range(of: 2).count, 64 * mib)
    }

    func testS3PartPlanEnforcesLimits() {
        let mib = 1 << 20
        XCTAssertThrowsError(try S3PartPlan(byteCount: Int64(100 * mib), partSize: 4 * mib))
        XCTAssertThrowsError(try S3PartPlan(byteCount: Int64(100 * mib), partSize: (5 << 30) + 1))
        // 10,000 parts is the most S3 accepts.
        XCTAssertNoThrow(try S3PartPlan(byteCount: Int64(10_000) * Int64(5 * mib), partSize: 5 * mib))
        XCTAssertThrowsError(try S3PartPlan(byteCount: Int64(10_000) * Int64(5 * mib) + 1, partSize: 5 * mib))
    }

    func testS3ListedPartsAreTheTruthOnResume() throws {
        let mib = 1 << 20
        let plan = try S3PartPlan(byteCount: Int64(150 * mib), partSize: 64 * mib)  // parts 64, 64, 22 MiB
        let listed = [
            S3ListedPart(partNumber: 1, eTag: "\"a\"", size: Int64(64 * mib), checksumCRC64NVME: "x"),
            S3ListedPart(partNumber: 2, eTag: "\"b\"", size: Int64(10 * mib), checksumCRC64NVME: nil),  // wrong size
            S3ListedPart(partNumber: 3, eTag: "\"c\"", size: Int64(22 * mib), checksumCRC64NVME: nil),
            S3ListedPart(partNumber: 4, eTag: "\"d\"", size: Int64(1 * mib), checksumCRC64NVME: nil),  // outside the plan
            S3ListedPart(partNumber: 3, eTag: "", size: Int64(22 * mib), checksumCRC64NVME: nil),  // no ETag
        ]
        let usable = plan.usableParts(listed)
        XCTAssertEqual(Set(usable.keys), [1, 3])
        XCTAssertEqual(usable[1]?.eTag, "\"a\"")
        XCTAssertEqual(usable[3]?.eTag, "\"c\"")
        XCTAssertEqual(plan.missingParts(given: usable), [2])
    }
}
