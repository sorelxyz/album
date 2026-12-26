import CoreGraphics
import Foundation
import XCTest
@testable import Roll

/// Records decodes and holds each one until the test releases it.
private final class DecodeProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    private let gate = DispatchSemaphore(value: 0)
    private let result: CGImage?

    init(result: CGImage?) {
        self.result = result
    }

    var calls: [URL] {
        lock.withLock { urls }
    }

    func decode(_ url: URL) -> CGImage? {
        lock.withLock { urls.append(url) }
        gate.wait()
        return result
    }

    func release(_ count: Int = 32) {
        for _ in 0..<count { gate.signal() }
    }
}

final class ThumbnailLoaderTests: XCTestCase {
    private let directory = URL(filePath: "/tmp/roll-thumbnail-loader-tests", directoryHint: .isDirectory)

    private static func image() -> CGImage {
        let context = CGContext(
            data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        return context.makeImage()!
    }

    /// Waits up to two seconds for `condition`.
    private func eventually(_ condition: @escaping () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("condition not met in time", file: file, line: line)
    }

    func testConcurrentRequestsForSameKeyDecodeOnce() async {
        let probe = DecodeProbe(result: Self.image())
        let loader = ThumbnailLoader(directory: directory, decode: { probe.decode($0) })
        let first = Task { await loader.image(hash: "ab0001", tier: 512) }
        let second = Task { await loader.image(hash: "ab0001", tier: 512) }
        await eventually { loader.waiterCount(hash: "ab0001", tier: 512) == 2 }
        probe.release()
        let images = await [first.value, second.value]
        XCTAssertNotNil(images[0])
        XCTAssertNotNil(images[1])
        XCTAssertEqual(probe.calls.map(\.lastPathComponent), ["ab0001-512.jpg"])
        XCTAssertEqual(loader.inFlightCount, 0)
        // The next request comes from memory.
        let cached = await loader.image(hash: "ab0001", tier: 512)
        XCTAssertNotNil(cached)
        XCTAssertEqual(probe.calls.count, 1)
    }

    func testCancellingTheLastRequestStopsThePendingDecode() async {
        // Every file is missing, so without cancellation the decode tries all four tiers.
        let probe = DecodeProbe(result: nil)
        let loader = ThumbnailLoader(directory: directory, decode: { probe.decode($0) })
        let request = Task { await loader.image(hash: "cd0002", tier: 512) }
        await eventually { probe.calls.count == 1 }
        request.cancel()
        await eventually { loader.inFlightCount == 0 }
        probe.release()
        let image = await request.value
        XCTAssertNil(image)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(probe.calls.map(\.lastPathComponent), ["cd0002-512.jpg"])
    }

    func testCancellingOneOfTwoRequestsKeepsTheDecode() async {
        let probe = DecodeProbe(result: Self.image())
        let loader = ThumbnailLoader(directory: directory, decode: { probe.decode($0) })
        let cancelled = Task { await loader.image(hash: "ef0003", tier: 256) }
        let kept = Task { await loader.image(hash: "ef0003", tier: 256) }
        await eventually { loader.waiterCount(hash: "ef0003", tier: 256) == 2 }
        cancelled.cancel()
        await eventually { loader.waiterCount(hash: "ef0003", tier: 256) == 1 }
        probe.release()
        let cancelledImage = await cancelled.value
        let keptImage = await kept.value
        XCTAssertNil(cancelledImage)
        XCTAssertNotNil(keptImage)
        XCTAssertEqual(probe.calls.count, 1)
    }

    func testPrefetchSkipsLoadingFilesAndDropsStaleOnes() async {
        let probe = DecodeProbe(result: nil)
        let loader = ThumbnailLoader(directory: directory, decode: { probe.decode($0) })
        loader.prefetch(hashes: ["aa0004"], tier: 512)
        await eventually { probe.calls.count == 1 }
        // Asked again while it loads: no second decode of aa0004.
        loader.prefetch(hashes: ["aa0004", "bb0005"], tier: 512)
        await eventually { probe.calls.count == 2 }
        XCTAssertEqual(loader.inFlightCount, 2)
        // A prefetch elsewhere cancels both: they stop after the file they are reading.
        loader.prefetch(hashes: [], tier: 512)
        XCTAssertEqual(loader.inFlightCount, 0)
        probe.release()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(Set(probe.calls.map(\.lastPathComponent)), ["aa0004-512.jpg", "bb0005-512.jpg"])
        XCTAssertEqual(probe.calls.count, 2)
    }

    func testRequestJoinsARunningPrefetch() async {
        let probe = DecodeProbe(result: Self.image())
        let loader = ThumbnailLoader(directory: directory, decode: { probe.decode($0) })
        loader.prefetch(hashes: ["cc0006"], tier: 1024)
        await eventually { probe.calls.count == 1 }
        let request = Task { await loader.image(hash: "cc0006", tier: 1024) }
        await eventually { loader.waiterCount(hash: "cc0006", tier: 1024) == 1 }
        probe.release()
        let image = await request.value
        XCTAssertNotNil(image)
        XCTAssertEqual(probe.calls.count, 1)
    }

    func testThumbnailPathUsesTheFirstTwoHashCharacters() {
        let loader = ThumbnailLoader(directory: directory)
        XCTAssertEqual(loader.url(hash: "9f86d081", tier: 256).path, "/tmp/roll-thumbnail-loader-tests/9f/9f86d081-256.jpg")
        XCTAssertEqual(ThumbnailLoader.tier(forPixels: 300), 512)
        XCTAssertEqual(ThumbnailLoader.tier(forPixels: 5000), 2560)
    }
}
