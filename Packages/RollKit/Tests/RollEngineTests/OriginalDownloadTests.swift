import Foundation
@testable import RollCore
@testable import RollEngine
@testable import RollSync
import Synchronization
import XCTest

/// Downloads of originals that somebody waits for. A person who goes through photos without small copies starts one for each.
final class OriginalDownloadTests: XCTestCase {
    /// Downloads that wait until the test lets them go on, or until they are cancelled.
    private final class Gate: Sendable {
        struct State {
            var isOpen = false
            var running = 0
            var most = 0
            var started: [String] = []
        }
        let state = Mutex(State())
        var running: Int { state.withLock { $0.running } }
        var most: Int { state.withLock { $0.most } }
        var started: [String] { state.withLock { $0.started } }
        func open() { state.withLock { $0.isOpen = true } }

        func pass(_ key: String) async {
            state.withLock { state in
                state.started.append(key)
                state.running += 1
                state.most = max(state.most, state.running)
            }
            let end = Date().addingTimeInterval(15)
            while !state.withLock({ $0.isOpen }), !Task.isCancelled, Date() < end { try? await Task.sleep(for: .milliseconds(10)) }
            state.withLock { $0.running -= 1 }
        }
    }

    /// Every original and every small copy is only in the clouds, and no cloud has a small copy.
    private func library(_ names: [String]) async throws -> (SpaceLibrary, Engine, Gate) {
        let library = try await SpaceLibrary(self, names: names)
        let engine = try await library.open()
        for name in names {
            let reason = await engine.removeOriginal(assetID: try library.mac.id(name))
            XCTAssertNil(reason)
            try FileManager.default.removeItem(at: engine.localCopies.url(try library.mac.asset(name)))
        }
        try library.change("DELETE FROM localCopy")
        try library.change("DELETE FROM uploadJob WHERE role = 'editing'")
        let gate = Gate()
        for cloud in library.clouds.all { cloud.onDownload { await gate.pass($0) } }
        return (library, engine, gate)
    }

    func testADownloadEndsWhenNobodyWaitsForIt() async throws {
        let (library, engine, gate) = try await library(["A.JPG"])
        let id = try library.mac.id("A.JPG")
        let page = Task { try await engine.editSourceURL(assetID: id) }
        try await library.mac.wait("the download") { gate.running == 1 }
        page.cancel()
        try await library.mac.wait("its end", timeout: 5) { gate.running == 0 }
        guard case .failure(let error) = await page.result else { return XCTFail("a page that is gone got a file") }
        XCTAssertTrue(error is CancellationError, "\(error)")
        XCTAssertNil(try library.mac.asset("A.JPG").localPath)
        // The photo opens again.
        gate.open()
        let source = try await engine.editSourceURL(assetID: id)
        XCTAssertEqual(source, .original(URL(fileURLWithPath: try library.path())))
        try library.assertStays()
    }

    func testADownloadThatSomebodyElseNeedsGoesOn() async throws {
        let (library, engine, gate) = try await library(["A.JPG"])
        let id = try library.mac.id("A.JPG")
        let page = Task { try await engine.editSourceURL(assetID: id) }
        try await library.mac.wait("the download") { gate.running == 1 }
        let export = Task { try await engine.originalURL(assetID: id) }
        try await Task.sleep(for: .milliseconds(200))
        page.cancel()
        _ = await page.result
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(gate.running, 1)
        gate.open()
        let url = try await export.value
        XCTAssertEqual(try Data(contentsOf: url), library.bytes["A.JPG"])
        XCTAssertEqual(gate.started.count, 1, "one download for both")
    }

    func testTwoDownloadsAtTheSameTime() async throws {
        let (library, engine, gate) = try await library(["A.JPG", "B.JPG", "C.JPG", "D.JPG"])
        let pages = try library.names.map { name in
            let id = try library.mac.id(name)
            return Task { try await engine.editSourceURL(assetID: id) }
        }
        try await library.mac.wait("two downloads") { gate.running == 2 }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(gate.most, 2)
        // One that waits for its turn leaves too, and never loads.
        let loading = Set(gate.started)
        let left = try XCTUnwrap(library.names.indices.first { index in
            guard let asset = try? library.mac.asset(library.names[index]) else { return false }
            return !loading.contains(RemoteKeys.original(asset))
        })
        pages[left].cancel()
        _ = await pages[left].result
        gate.open()
        for index in pages.indices where index != left {
            _ = try await pages[index].value
            try library.assertStays(library.names[index])
        }
        XCTAssertEqual(gate.most, 2)
        XCTAssertEqual(gate.started.count, 3)
        XCTAssertNil(try library.mac.asset(library.names[left]).localPath)
    }
}
