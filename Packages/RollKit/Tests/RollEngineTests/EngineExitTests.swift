import Foundation
@testable import RollEngine
import Synchronization
import XCTest

/// The end of the process: soon, and never in the middle of a video that is being encoded.
final class EngineExitTests: XCTestCase {
    private func exit(limit: Duration, stop: Gate, encodes: Gate) -> Task<Void, Never> {
        Task {
            await EngineExit.wait(limit: limit, stop: { try? await stop.wait() }, encodesEnd: { try? await encodes.wait() })
        }
    }

    private func ends(_ task: Task<Void, Never>, within time: Duration) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            let done = AsyncStream<Void> { stream in
                Task {
                    await task.value
                    stream.yield()
                    stream.finish()
                }
            }
            group.addTask { for await _ in done { return true }; return false }
            group.addTask {
                try? await Task.sleep(for: time)
                return false
            }
            defer { group.cancelAll() }
            return await group.next() == true
        }
    }

    func testAnEngineThatStopsEndsTheProcessAtOnce() async {
        let stop = Gate(), encodes = Gate()
        let task = exit(limit: .seconds(60), stop: stop, encodes: encodes)
        stop.open()
        let ended = await ends(task, within: .seconds(5))
        XCTAssertTrue(ended)
    }

    func testAnEngineThatHangsEndsAfterTheLimit() async {
        let stop = Gate(), encodes = Gate()
        encodes.open()
        let start = ContinuousClock.now
        await exit(limit: .milliseconds(200), stop: stop, encodes: encodes).value
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(200))
        stop.open()
    }

    func testAnEncodeIsNeverCutOff() async {
        let stop = Gate(), encodes = Gate()
        let task = exit(limit: .milliseconds(50), stop: stop, encodes: encodes)
        var ended = await ends(task, within: .milliseconds(400))
        XCTAssertFalse(ended, "the process ended in the middle of an encode")
        encodes.open()
        ended = await ends(task, within: .seconds(5))
        XCTAssertTrue(ended)
        stop.open()
    }

    // MARK: - All encodes

    /// Launchd waits 20 seconds. So every encode has to hear of the end at once, also when another part of the engine takes
    /// long to stop.
    func testNoEncodeWaitsForAnotherOneToEnd() async throws {
        for hangs in ["a link", "a small copy"] {
            let library = try await SpaceLibrary(self, names: ["V1.MP4"])
            let vault = library.mac.vault, store = MemoryShareStore(), gate = Gate()
            addTeardownBlock { try? vault.delete(account: Engine.shareSecretAccount) }
            // Also when something here fails: the end of the test waits for the engine.
            defer { gate.open() }
            let started = Mutex<Set<String>>([]), ended = Mutex<Set<String>>([])
            /// An encode that ends when it is told to, or one that does not hear it.
            let encode: @Sendable (String) async throws -> Void = { name in
                started.withLock { _ = $0.insert(name) }
                defer { ended.withLock { _ = $0.insert(name) } }
                if name == hangs {
                    await gate.waitInAnyCase()
                } else {
                    try await Task.sleep(for: .seconds(600))
                }
                throw CancellationError()
            }
            var maker = library.copies.maker
            maker.makeVideo = { _, _, _, _ in try await encode("a small copy") }
            var hooks = ShareTestHooks(quickWith: store)
            hooks.makeVideo = { _, _ in try await encode("a link") }
            // Without a limit first, so that the original is there for the link.
            let engine = try await library.open(limit: nil, start: true) { [maker, hooks] in ($0.copies, $0.sharing) = (maker, hooks) }
            let result = try await engine.testShareStorage(
                ShareStorageSettings(endpoint: "https://s3.example.test", region: "r1", bucket: "album-shares", accessKeyID: "SHAREKEY"),
                secret: "share-secret-key")
            XCTAssertTrue(result.ok)
            try await engine.addToCollection(assetIDs: [library.mac.id("V1.MP4")], name: "Rome")
            _ = try await engine.createShare(collection: "Rome", password: nil, allowsRAW: false)
            try await library.mac.wait("the encode for the link") { started.withLock { $0.contains("a link") } }
            // The other encode comes from another video: the link holds this one.
            try await library.addVideo("V2.MP4")
            try await engine.setOriginalsLimit(0)
            try await library.mac.wait("the encode of the small copy") {
                library.mac.clock.advance(days: 1)
                return started.withLock { $0.contains("a small copy") }
            }
            let stop = Task { await engine.stop() }
            try await library.mac.wait("the end of the encode that is not \(hangs)", timeout: 10) { ended.withLock { $0.count } == 1 }
            XCTAssertFalse(ended.withLock { $0.contains(hangs) })
            gate.open()
            await stop.value
            XCTAssertEqual(ended.withLock { $0 }, ["a link", "a small copy"], "the engine did not wait for an encode")
        }
    }

    /// The small copies have their own queue in front of the encoder. The process ends after it, whoever is first in it.
    func testTheEndOfTheProcessWaitsForASmallCopy() async throws {
        let library = try await SpaceLibrary(self), gate = Gate()
        let engine = try await library.open(limit: nil)
        let copies = engine.localCopies
        let work = Task {
            await copies.lock.withLock { await gate.waitInAnyCase() }
        }
        defer { gate.open() }
        try await library.mac.wait("the copy") { gate.reached > 0 }
        let videos = Mutex(false)
        let end = Task { await engine.encodesEnd { videos.withLock { $0 = true } } }
        let ended = await ends(end, within: .milliseconds(300))
        XCTAssertFalse(ended, "the process ended while a small copy was made")
        XCTAssertFalse(videos.withLock { $0 }, "nothing may take the turn of the encoder from a copy that waits for it")
        gate.open()
        await work.value
        await end.value
        XCTAssertTrue(videos.withLock { $0 })
    }
}
