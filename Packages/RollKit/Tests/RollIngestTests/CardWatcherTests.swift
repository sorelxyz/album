import Foundation
import XCTest
@testable import RollIngest

final class CardWatcherTests: XCTestCase {
    private final class Events: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func add(_ item: String) { lock.lock(); items.append(item); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return items }
    }

    private func makeHandler(_ events: Events) -> CardWatcher.Handler {
        CardWatcher.Handler(
            onMount: { events.add("mount \($0.url.path)") },
            onUnmount: { events.add("unmount \($0.path)") })
    }

    func testAMountIsReportedOnceUntilTheVolumeIsUnmounted() {
        let events = Events()
        let handler = makeHandler(events)
        let card = URL(fileURLWithPath: "/Volumes/CARD", isDirectory: true)
        handler.volumeMounted(at: card, bsdName: "disk9s1")
        handler.volumeMounted(at: card, bsdName: "disk9s1")
        handler.volumeUnmounted(bsdName: "disk9s1")
        handler.volumeUnmounted(bsdName: "disk9s1")
        handler.volumeMounted(at: card, bsdName: "disk9s1")
        XCTAssertEqual(events.all, ["mount /Volumes/CARD", "unmount /Volumes/CARD", "mount /Volumes/CARD"])
    }

    func testAnUnmountOfAnUnknownDiskIsIgnored() {
        let events = Events()
        let handler = makeHandler(events)
        handler.volumeUnmounted(bsdName: "disk9s1")
        XCTAssertEqual(events.all, [])
    }

    func testANewMountPointForTheSameDiskUnmountsTheOldOne() {
        let events = Events()
        let handler = makeHandler(events)
        handler.volumeMounted(at: URL(fileURLWithPath: "/Volumes/CARD", isDirectory: true), bsdName: "disk9s1")
        handler.volumeMounted(at: URL(fileURLWithPath: "/Volumes/CARD 1", isDirectory: true), bsdName: "disk9s1")
        XCTAssertEqual(events.all, ["mount /Volumes/CARD", "unmount /Volumes/CARD", "mount /Volumes/CARD 1"])
    }

    func testStartAndStopCanRepeat() {
        let watcher = CardWatcher(onMount: { _ in }, onUnmount: { _ in })
        watcher.start()
        watcher.start()
        watcher.stop()
        watcher.stop()
        watcher.start()
        watcher.stop()
    }
}
