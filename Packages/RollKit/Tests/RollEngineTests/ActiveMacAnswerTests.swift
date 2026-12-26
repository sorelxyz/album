import Foundation
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import Synchronization
import XCTest

/// How Album asks the clouds which Mac is active, and what counts as an answer (`Engine+ActiveMac.swift`).
final class ActiveMacAnswerTests: XCTestCase {
    // MARK: - The catalog copy goes to the front

    /// Cloud copy 2 has one lane, and every original there takes longer than an answer stays fresh. The catalog copy keeps the lane
    /// while it asks, so it goes after the upload that runs. Cloud copy 1 takes the question and stays silent: it gets a short time.
    func testACatalogCopyDoesNotWaitForTheQueue() async throws {
        for isSilent in [false, true] {
            let old = try OldLibrary(self)
            try await old.update()
            let engine = try await old.mac.open { hooks in
                (hooks.freshAnswer, hooks.quickAnswer) = (.milliseconds(500), .milliseconds(600))
                // Longer than an upload here takes: all of them arrive.
                hooks.watchdog = WatchdogTimings(firstByte: .seconds(25), stall: .seconds(25), tick: .milliseconds(50))
            }
            try await old.mac.settle()
            let cold = old.clouds.cold
            let isOriginal: @Sendable (String) -> Bool = { $0.hasPrefix("20") && !$0.hasSuffix(".json.age") && !$0.hasSuffix(".edit.age") }
            cold.slow(uploads: { isOriginal($0) ? .milliseconds(1500) : .zero }, lists: .milliseconds(100))
            if isSilent { old.clouds.hot.hangs = true } else { old.clouds.hot.slow(uploads: nil, lists: .milliseconds(300)) }
            cold.forgetLog()
            try await old.mac.add(TestPictures.files((1...6).map { "LONG\($0).JPG" }, in: old.clouds.root.appendingPathComponent("drop")))
            // The copy comes when the originals already leave one after the other.
            try await old.mac.wait("the first original") { cold.uploads.contains(where: isOriginal) }
            let copies = Set(cold.names("catalog/"))
            try await engine.runCatalogBackup()
            let before = cold.uploads.count(where: isOriginal), askedAt = ContinuousClock.now
            let copy = try XCTUnwrap(engine.catalog.newestCatalogCopy())
            XCTAssertFalse(copies.contains(copy))
            try await old.mac.wait("the catalog copy") { cold.uploads.contains(copy) }
            let took = ContinuousClock.now - askedAt, uploads = cold.uploads
            let originals = uploads[..<(try XCTUnwrap(uploads.firstIndex(of: copy)))].count(where: isOriginal)
            XCTAssertLessThanOrEqual(originals, before + 1, "silent: \(isSilent) \(uploads)")
            XCTAssertLessThan(took, .seconds(15), "silent: \(isSilent), the lane waits for a silent place")
            XCTAssertLessThan(before + 1, 6, "an original is left that could go first")
            old.clouds.hot.hangs = false
            await old.mac.quit()
        }
        XCTAssertEqual(WatchdogTimings.standard.atMost(EngineTestHooks().quickAnswer).overall(), .seconds(10))
    }

    // MARK: - How often Album asks

    /// The clouds are silent after a recovery. The claim asks at longer and longer distances, for both places together. The network
    /// comes back, or the user tests a place: it asks at once.
    func testAClaimThatWaitsAsksSeldom() async throws {
        for isNetwork in [true, false] {
            let old = try OldLibrary(self)
            try await old.update()
            let before = Set(old.clouds.hot.names("library/"))
            for cloud in old.clouds.all { cloud.holdUploads { $0.hasPrefix("library/") && !before.contains($0) } }
            let new = try old.newMac(self)
            let network = Mutex(NetworkState.satisfied(expensive: false, constrained: false))
            let engine = try await new.open { hooks in
                hooks.policyFactory = { keysPresent in
                    PowerNetworkPolicy(
                        keysPresent: keysPresent, network: { network.withLock { $0 } }, battery: { BatteryState(onBattery: false, level: 1) })
                }
            }
            try await new.recover(old.passphrase)
            try await new.wait("a claim on its way") { try engine.catalog.allJobs().contains { $0.role == .library && $0.attempts > 0 } }
            let asked = Mutex(0)
            for cloud in old.clouds.all {
                let isFirst = cloud.id == "hot"
                cloud.refuseLists { prefix in
                    if isFirst, prefix == "library/" { asked.withLock { $0 += 1 } }
                    return true
                }
            }
            // 20 minutes.
            for _ in 0..<40 {
                new.clock.advance(days: 30.0 / 86_400)
                try await Task.sleep(for: .milliseconds(150))
            }
            for cloud in old.clouds.all { cloud.holdUploads(nil) }
            let count = asked.withLock { $0 }
            XCTAssertGreaterThanOrEqual(count, 3)
            XCTAssertLessThanOrEqual(count, 15)
            for cloud in old.clouds.all { XCTAssertEqual(Set(cloud.names("library/")), before) }

            if isNetwork {
                network.withLock { $0 = .unsatisfied }
                try await Task.sleep(for: .milliseconds(400))
            }
            for cloud in old.clouds.all { cloud.refuseLists(nil) }
            if isNetwork {
                network.withLock { $0 = .satisfied(expensive: false, constrained: false) }
            } else {
                let result = try await engine.testDestination(id: "hot")
                XCTAssertTrue(result.ok, result.message)
            }
            try await new.wait("the claim", timeout: 10) { old.clouds.all.allSatisfy { $0.names("library/").count == before.count + 1 } }
            await new.quit()
        }
    }

    /// A server can lock out who tries a wrong password too often. The other place goes on.
    func testARefusedPasswordIsNotTriedAgainSoon() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let engine = try await old.mac.open(start: false), cold = old.clouds.cold
        cold.refuseLogins(true)
        for _ in 0..<3 {
            let reading = await engine.readLibraryInformation()
            XCTAssertEqual(reading?.answered, ["hot"])
            XCTAssertEqual(reading?.failed, ["cold"], "a place that is not asked is silent")
        }
        old.mac.clock.advance(days: 59.0 / 1440)
        await engine.readLibraryInformation()
        XCTAssertEqual(cold.refusedLogins, 1)
        old.mac.clock.advance(days: 2.0 / 1440)
        await engine.readLibraryInformation()
        XCTAssertEqual(cold.refusedLogins, 2)

        cold.refuseLogins(false)
        var answered = await engine.readLibraryInformation()?.answered
        XCTAssertEqual(answered, ["hot"])
        let settings = try XCTUnwrap(old.mac.config.destinations.first { $0.id == "cold" })
        try await engine.saveDestination(settings, secret: nil)
        answered = await engine.readLibraryInformation()?.answered
        XCTAssertEqual(answered, ["hot", "cold"])
    }

    // MARK: - News that nobody can read

    /// The old Mac was off for a month, and a new one brought back a photo that the old one had deleted. The only news that the old
    /// Mac gets is damaged. It could name another Mac, so nothing goes on its own.
    func testNewsThatCannotBeReadIsNoAnswer() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        var engine = try await old.mac.open()
        try await engine.deleteAssets(ids: [old.mac.id("P1012.JPG")])
        try await old.mac.copyCatalog()
        await old.mac.quit()
        let new = try old.newMac(self)
        let newEngine = try await new.open()
        try await new.recover(old.passphrase)
        try await new.settle()
        try await newEngine.restoreAssets(ids: [new.id("P1012.JPG")])
        await new.quit()
        try old.clouds.hot.damage(XCTUnwrap(old.clouds.hot.names("library/").last))
        old.clouds.cold.isDown = true
        old.mac.clock.advance(days: 31)
        engine = try await old.mac.open(start: false)
        let answered = await engine.readLibraryInformation()?.answered
        XCTAssertEqual(answered, ["hot"])
        var knows = await engine.knowsWhoIsActive
        XCTAssertFalse(knows)
        await engine.runDailyPurgeIfDue()
        XCTAssertNil(try old.mac.asset("P1012.JPG").purgedAt)
        XCTAssertTrue(try FileManager.default.fileExists(atPath: XCTUnwrap(old.mac.asset("P1012.JPG").localPath)))

        // The other place has the news as it was written.
        old.clouds.cold.isDown = false
        await engine.readLibraryInformation()
        knows = await engine.knowsWhoIsActive
        XCTAssertTrue(knows)
        let isActive = await engine.isActiveMac
        XCTAssertFalse(isActive)
        await engine.runDailyPurgeIfDue()
        XCTAssertNil(try old.mac.asset("P1012.JPG").purgedAt)
    }

    /// The same, but the old Mac was on all the time, and the answer before was a good one. It is no answer about the time since then.
    func testNewsThatCannotBeReadEndsAnEarlierAnswer() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        var engine = try await old.mac.open()
        try await engine.deleteAssets(ids: [old.mac.id("P1012.JPG")])
        try await old.mac.copyCatalog()
        await old.mac.quit()
        engine = try await old.mac.open(start: false)
        await engine.readLibraryInformation()
        var knows = await engine.knowsWhoIsActive
        XCTAssertTrue(knows)

        let new = try old.newMac(self)
        let newEngine = try await new.open()
        try await new.recover(old.passphrase)
        try await new.settle()
        try await newEngine.restoreAssets(ids: [new.id("P1012.JPG")])
        await new.quit()
        try old.clouds.hot.damage(XCTUnwrap(old.clouds.hot.names("library/").last))
        old.clouds.cold.isDown = true
        old.mac.clock.advance(days: 31)
        await engine.readLibraryInformation()
        await engine.runDailyPurgeIfDue()
        XCTAssertNil(try old.mac.asset("P1012.JPG").purgedAt)
        XCTAssertTrue(try FileManager.default.fileExists(atPath: XCTUnwrap(old.mac.asset("P1012.JPG").localPath)))
        knows = await engine.knowsWhoIsActive
        XCTAssertFalse(knows)
        // Silence says nothing new, and the next good answer counts again.
        old.clouds.hot.isDown = true
        await engine.readLibraryInformation()
        knows = await engine.knowsWhoIsActive
        XCTAssertFalse(knows)
        for cloud in old.clouds.all { cloud.isDown = false }
        await engine.readLibraryInformation()
        knows = await engine.knowsWhoIsActive
        XCTAssertTrue(knows)
        let isActive = await engine.isActiveMac
        XCTAssertFalse(isActive)
    }
}
