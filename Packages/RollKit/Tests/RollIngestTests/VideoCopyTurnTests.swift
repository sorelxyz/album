import Foundation
import Synchronization
import XCTest
@testable import RollIngest

/// When a small video says that its encode begins. Nothing here comes as far as the encoder.
final class VideoCopyTurnTests: XCTestCase {
    func testAVideoSaysThatItBeginsOnlyWithItsTurnAndAGoodOriginal() async throws {
        let folder = try makeTemporaryDirectory(self), notAVideo = folder.appendingPathComponent("1.MP4")
        try Data("no video".utf8).write(to: notAVideo)
        let begun = Mutex(0)
        let write: @Sendable () async throws -> Void = {
            try await VideoCopy.write(
                from: notAVideo, contentHash: nil, to: folder.appendingPathComponent("small.mp4"), codec: .hevc,
                willEncode: { begun.withLock { $0 += 1 } }, progress: { _ in })
        }
        try await VideoCopy.turn.take()
        let waiting = Task(operation: write)
        while VideoCopy.turn.waiting == 0 { try await Task.sleep(for: .milliseconds(5)) }
        waiting.cancel()
        let result = await waiting.result
        VideoCopy.turn.give()
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        do {
            try await write()
            XCTFail("a text made a video")
        } catch {}
        XCTAssertEqual(begun.withLock { $0 }, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["1.MP4"])
    }
}
