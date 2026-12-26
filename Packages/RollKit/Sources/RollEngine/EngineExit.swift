import Foundation
import RollIngest

/// The end of the process that has the engine: launchd waits for a time after it asked (`ExitTimeOut` in the helper's
/// plist), and then ends the helper wherever it is.
enum EngineExit {
    /// Returns when `stop` did. When that takes longer than `limit` (a storage that hangs), it returns as soon as no video
    /// is being encoded: a process that is killed in the middle of an encode can take the whole Mac with it.
    static func wait(
        limit: Duration, stop: @escaping @Sendable () async -> Void, encodesEnd: @escaping @Sendable () async -> Void
    ) async {
        await withCheckedContinuation { continuation in
            let end = FirstCall { continuation.resume() }
            Task {
                await stop()
                end()
            }
            Task {
                try? await Task.sleep(for: limit)
                guard !end.wasCalled else { return }
                await encodesEnd()
                end()
            }
        }
    }
}

extension Engine {
    /// `stop()` for the end of the process: after 15 seconds it does not wait for anything but a picture or a video that is
    /// being encoded. The engine must not be used after it.
    public nonisolated func stopForExit() async {
        await EngineExit.wait(limit: .seconds(15), stop: { await self.stop() }, encodesEnd: { await self.encodesEnd() })
    }

    /// Returns when nothing is being encoded, for a link or as a small copy, and nothing begins after it. The small copies
    /// (the space work, the photos that come back) have their own turn, and wait for the one of the videos inside of it: so
    /// theirs is taken first.
    nonisolated func encodesEnd(videos: @Sendable () async -> Void = { await VideoCopy.endForGood() }) async {
        await localCopies.lock.lock()
        await videos()
    }
}
