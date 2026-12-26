import Foundation
import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import Synchronization
import XCTest

/// One place only, what a connection test learns, and a verify that reads the file back.
final class PlacesEngineTests: XCTestCase {
    /// A place whose answers a test sets.
    private final class Scripted: Destination, FactFinding, PathResolving {
        let id: String
        let folder: LocalFolderDestination
        let found: PlaceFacts
        let refusal: DestinationError?
        /// What the uploads showed.
        let shown = Mutex(PlaceFacts())
        /// The full path of each folder, as the server says it; `unreachable` when it does not answer.
        let paths = Mutex<[String: String]?>([:])
        let downloads = Mutex<[String]>([])
        let downloadError = Mutex<DestinationError?>(nil)
        init(id: String, folder: LocalFolderDestination, facts: PlaceFacts, refusal: DestinationError? = nil) {
            self.id = id
            self.folder = folder
            self.found = facts
            self.refusal = refusal
        }
        func upload(
            _ request: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
            progress: @escaping @Sendable (TransferProgress) -> Void
        ) async throws {
            try await folder.upload(request, resume: resume, saveResume: saveResume, progress: progress)
        }
        func verify(_ request: UploadRequest) async throws -> Bool { try await folder.verify(request) }
        func list(prefix: String) async throws -> [RemoteObject] { try await folder.list(prefix: prefix) }
        func download(key: String, to local: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
            downloads.withLock { $0.append(key) }
            if let error = downloadError.withLock({ $0 }) { throw error }
            try await folder.download(key: key, to: local, progress: progress)
        }
        func learned() -> PlaceFacts { shown.withLock { $0 } }
        func realPath(of root: String) async throws -> String? {
            guard let paths = paths.withLock({ $0 }) else { throw DestinationError.unreachable("no route") }
            return paths[root]
        }
        func delete(key: String) async throws { try await folder.delete(key: key) }
        func checkConnection() async throws { if let refusal { throw refusal } }
        func facts(deleteLock: Bool?) async -> PlaceFacts { found }
    }

    // MARK: - One place

    func testOnePlaceBacksUpCalmly() async throws {
        let h = try EngineHarness(self)
        h.config.destinations = [DestinationSettings(id: "cold", kind: .local, path: h.cold.path)]
        let engine = try h.makeEngine()
        // At its start, and after the photos, the engine sends the library data.
        try await h.wait("the calm state of an empty library") { await engine.status().health == .onePlace }
        let card = try await h.importCard(h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.drain(engine)
        try await h.wait("the calm state") { await engine.status().health == .onePlace }
        XCTAssertFalse(regularFiles(under: h.cold).isEmpty, "the backup runs")
        let status = try await XCTUnwrapAsync(await engine.importStatus(cardID: card))
        XCTAssertEqual([status.fullyBackedUp, status.deletableNow], [0, 0])
        XCTAssertEqual(BackupRule.placesConfigured(["cold"]), 1)
        XCTAssertEqual(BackupRule.placesConfigured(["cold", "spare"]), 1)
        XCTAssertEqual(BackupRule.placesConfigured(["cold", "hot"]), 2)
        XCTAssertEqual(BackupRule.placesConfigured([]), 0)
    }

    /// The second place gets everything that the first one has; only then the card can be cleaned.
    func testASecondPlaceAddedLaterMakesItSafe() async throws {
        let h = try EngineHarness(self)
        let second = h.config.destinations[1]
        h.config.destinations.removeLast()
        let engine = try h.makeEngine()
        let card = try await h.importCard(h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.drain(engine)
        let before = await engine.status().health
        XCTAssertEqual(before, .onePlace)
        try await engine.saveDestination(second, secret: nil)
        try await h.wait("both places to have everything") { await engine.status().health == .safe }
        let status = try await XCTUnwrapAsync(await engine.importStatus(cardID: card))
        XCTAssertEqual([status.fullyBackedUp, status.deletableNow], [1, 1])
        XCTAssertEqual(
            regularFiles(under: h.cold).filter { $0.contains("/20") || $0.hasPrefix("20") }.count, 2, "the photo and its facts")
    }

    func testNoPlaceAsksForOne() async throws {
        let h = try EngineHarness(self)
        h.config.destinations = []
        let health = await (try h.makeEngine()).status().health
        XCTAssertEqual(health, .attention("Set up a backup place."))
    }

    // MARK: - The connection test

    private func engine(
        _ h: EngineHarness, facts: PlaceFacts, refusal: DestinationError? = nil
    ) throws -> Engine {
        try h.makeEngine(destination: { settings, _ in
            Scripted(
                id: settings.id, folder: LocalFolderDestination(id: settings.id, root: h.hot), facts: facts,
                refusal: refusal)
        }, start: false)
    }

    private func saved(_ h: EngineHarness, _ id: String) throws -> DestinationSettings {
        let config = try EngineConfig.load(from: h.config.configURL)
        return try XCTUnwrap(config.destinations.first { $0.id == id })
    }

    func testATestSavesWhatItLearned() async throws {
        let h = try EngineHarness(self)
        h.config.destinations = [
            DestinationSettings(id: "hot", kind: .sftp, host: "h.example.test", username: "u", hostKey: "ssh-ed25519 AAAA"),
            DestinationSettings(
                id: "cold", kind: .s3, endpoint: "https://s3.example.test", region: "r", bucket: "b", accessKeyID: "k"),
        ]
        try h.config.save(to: h.config.configURL)
        let engine = try engine(h, facts: PlaceFacts(deleteLock: false, verifiesByReading: true))
        let bucket = try await engine.testDestination(id: "cold")
        XCTAssertTrue(bucket.ok)
        XCTAssertEqual([bucket.deleteLock, bucket.verifiesByReading], [false, true])
        XCTAssertFalse(bucket.suggestsReading)
        XCTAssertFalse(try saved(h, "cold").needsDeleteKey)
        XCTAssertEqual(try saved(h, "cold").verifiesByReading, true)
        XCTAssertNil(try saved(h, "hot").verifiesByReading, "only the tested place")
        _ = try await engine.testDestination(id: "hot")
        XCTAssertEqual(try saved(h, "hot").verifiesByReading, true)

        // The form sends no word about it: what is known about the same place stays.
        try await engine.saveDestination(h.config.destinations[1], secret: nil)
        XCTAssertEqual(try saved(h, "cold").deleteLock, false)
        // Another bucket is another place: nothing is known about it.
        var other = h.config.destinations[1]
        other.bucket = "other"
        try await engine.saveDestination(other, secret: nil)
        XCTAssertNil(try saved(h, "cold").deleteLock)
        XCTAssertTrue(try saved(h, "cold").needsDeleteKey)
    }

    func testAnUnclearAnswerOrAFailureChangesNothing() async throws {
        for (facts, refusal) in [
            (PlaceFacts(answersNoCommands: true), nil),
            (PlaceFacts(deleteLock: false, verifiesByReading: true), DestinationError.unreachable("no route")),
        ] as [(PlaceFacts, DestinationError?)] {
            let h = try EngineHarness(self)
            let place = DestinationSettings(
                id: "cold", kind: .s3, endpoint: "https://s3.example.test", bucket: "b", deleteLock: true)
            h.config.destinations = [place]
            try h.config.save(to: h.config.configURL)
            let engine = try engine(h, facts: facts, refusal: refusal)
            let result = try await engine.testDestination(id: "cold")
            XCTAssertEqual(result.ok, refusal == nil)
            XCTAssertEqual(result.suggestsReading, refusal == nil)
            XCTAssertEqual(try saved(h, "cold"), place)
        }
    }

    /// The user said that the bucket has no lock (or that it has one). A test does not change that.
    func testATestNeverChangesWhatTheUserChose() async throws {
        for (chosen, found) in [(false, true), (true, false)] {
            let h = try EngineHarness(self)
            h.config.destinations = [DestinationSettings(
                id: "cold", kind: .s3, endpoint: "https://s3.example.test", bucket: "b", deleteLock: chosen)]
            try h.config.save(to: h.config.configURL)
            let engine = try engine(h, facts: PlaceFacts(deleteLock: found, verifiesByReading: true))
            let result = try await engine.testDestination(id: "cold")
            XCTAssertEqual(result.deleteLock, chosen)
            XCTAssertEqual(try saved(h, "cold").deleteLock, chosen)
            XCTAssertEqual(try saved(h, "cold").verifiesByReading, true)
        }
    }

    /// A place with a lock gets no test file, so its first upload shows that the server refuses checksums.
    func testWhatTheFirstUploadShowsIsSaved() async throws {
        let h = try EngineHarness(self)
        let place = DestinationSettings(
            id: "cold", kind: .s3, endpoint: "https://s3.example.test", region: "r", bucket: "b", accessKeyID: "k")
        h.config.destinations = [place]
        try h.config.save(to: h.config.configURL)
        let bucket = Scripted(
            id: "cold", folder: LocalFolderDestination(id: "cold", root: h.cold), facts: PlaceFacts())
        let engine = try h.makeEngine(destination: { _, _ in bucket })
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(try saved(h, "cold"), place, "nothing is known yet")
        bucket.shown.withLock { $0 = PlaceFacts(verifiesByReading: true, refusesChecksums: true) }
        try await h.wait(timeout: 10, "it to be saved") { try self.saved(h, "cold").refusesChecksums == true }
        XCTAssertEqual(try saved(h, "cold").verifiesByReading, true)
        XCTAssertNil(try saved(h, "cold").deleteLock)

        // The form says nothing about it; another bucket is another place.
        try await engine.saveDestination(place, secret: nil)
        XCTAssertEqual(try saved(h, "cold").refusesChecksums, true)
        // A connection test that ran out of time found out that the bucket takes them: that is saved without its answer.
        bucket.shown.withLock { $0 = PlaceFacts(refusesChecksums: false) }
        try await h.wait(timeout: 10, "it to be forgotten") { try self.saved(h, "cold") == place }
        bucket.shown.withLock { $0 = PlaceFacts() }
        var other = place
        other.bucket = "other"
        try await engine.saveDestination(other, secret: nil)
        XCTAssertNil(try saved(h, "cold").refusesChecksums)
    }

    func testATestThatSaysNothingKeepsASavedRefusal() async throws {
        let h = try EngineHarness(self)
        let place = DestinationSettings(
            id: "cold", kind: .s3, endpoint: "https://s3.example.test", region: "r", bucket: "b", accessKeyID: "k")
        var refusing = place
        (refusing.verifiesByReading, refusing.refusesChecksums) = (true, true)
        h.config.destinations = [refusing]
        try h.config.save(to: h.config.configURL)
        // Without a word about it, what is saved stays.
        _ = try await engine(h, facts: PlaceFacts()).testDestination(id: "cold")
        XCTAssertEqual(try saved(h, "cold"), refusing)
    }

    /// The server takes checksums after all: nothing about it is saved any more.
    func testATestClearsASavedRefusal() async throws {
        let h = try EngineHarness(self)
        let place = DestinationSettings(
            id: "cold", kind: .s3, endpoint: "https://s3.example.test", region: "r", bucket: "b", accessKeyID: "k")
        var refusing = place
        (refusing.verifiesByReading, refusing.refusesChecksums) = (true, true)
        h.config.destinations = [refusing]
        try h.config.save(to: h.config.configURL)
        let engine = try engine(h, facts: PlaceFacts(refusesChecksums: false))
        let result = try await engine.testDestination(id: "cold")
        XCTAssertTrue(result.ok, result.message)
        XCTAssertEqual(try saved(h, "cold"), place)
        try await engine.saveDestination(place, secret: nil)
        XCTAssertEqual(try saved(h, "cold"), place)
    }

    // MARK: - One folder under two names

    private func sftp(_ id: String, _ path: String, hostKey: String? = "ssh-ed25519 AAAA") -> DestinationSettings {
        DestinationSettings(id: id, kind: .sftp, host: "h.example.test", username: "u", path: path, hostKey: hostKey)
    }

    /// `roll` is saved as `hot`. Saves `path` on the same server as `cold`, and returns the refusal.
    private func saveSecondFolder(
        _ path: String, paths: [String: String]?, first: String = "roll", hostKey: String? = "ssh-ed25519 AAAA"
    ) async throws -> String? {
        let h = try EngineHarness(self)
        h.config.destinations = [sftp("hot", first, hostKey: hostKey)]
        let engine = try h.makeEngine(destination: { settings, _ in
            let server = Scripted(
                id: settings.id, folder: LocalFolderDestination(id: settings.id, root: h.hot), facts: PlaceFacts())
            server.paths.withLock { $0 = paths }
            return server
        }, start: false)
        do {
            try await engine.saveDestination(sftp("cold", path), secret: nil)
            let saved = await engine.setupState().destinations.map(\.id)
            XCTAssertEqual(saved, ["hot", "cold"])
            return nil
        } catch {
            let saved = await engine.setupState().destinations.map(\.id)
            XCTAssertEqual(saved, ["hot"])
            return error.localizedDescription
        }
    }

    func testOneServerFolderUnderTwoNamesIsRefused() async throws {
        let same = "This is the same place as your other backup. Choose another folder or bucket, so that one can fail."
        let unclear = "This can be the same folder as your other backup, and the server does not say. "
            + "Choose a folder with another name."
        let paths = ["roll": "/home/u/roll", "/home/u/roll": "/home/u/roll", "link": "/home/u/roll", "second": "/home/u/second",
                     "/srv/roll": "/srv/roll"]
        for (path, answers, expected) in [
            ("/home/u/roll", paths, same), ("link", paths, same), ("second", paths, nil), ("/srv/roll", paths, nil),
            // The server does not answer, or does not say full paths.
            ("/home/u/roll", nil, unclear), ("/home/u/roll", [:], unclear), ("/srv/roll", [:], unclear),
            ("second", nil, nil), ("second", [:], nil), ("/home/u/other", [:], nil), ("/home/u/troll", [:], nil),
        ] as [(String, [String: String]?, String?)] {
            let refusal = try await saveSecondFolder(path, paths: answers)
            XCTAssertEqual(refusal, expected, "\(path), \(answers == nil ? "no answer" : "\(answers!.count) paths")")
        }
        let reversed = try await saveSecondFolder("roll", paths: [:], first: "/home/u/roll")
        XCTAssertEqual(reversed, unclear)
        // Never ask a server whose key nobody trusted.
        let untrusted = try await saveSecondFolder("link", paths: paths, hostKey: nil)
        XCTAssertNil(untrusted)
    }

    // MARK: - Restore order

    /// A server and a bucket: the server first, the bucket only when that does not work.
    func testAPhotoComesBackFromTheServerBeforeTheBucket() async throws {
        let service = "app.roll.keys.enginetests.\(UUID().uuidString)"
        let vault = KeyVault(service: service, useDataProtectionKeychain: false)
        let h = try EngineHarness(self)
        try vault.storeDailyIdentity(h.daily)
        addTeardownBlock { try? vault.delete(account: KeyVault.dailyIdentityAccount) }
        // The bucket is first in the list: only the kind of the place counts.
        h.config.destinations = [
            DestinationSettings(
                id: "cold", kind: .s3, endpoint: "https://s3.example.test", region: "r", bucket: "b", accessKeyID: "k"),
            sftp("hot", "roll"),
        ]
        let hot = Scripted(id: "hot", folder: LocalFolderDestination(id: "hot", root: h.hot), facts: PlaceFacts())
        let cold = Scripted(id: "cold", folder: LocalFolderDestination(id: "cold", root: h.cold), facts: PlaceFacts())
        let engine = try h.makeEngine(keyVault: vault, destination: { settings, _ in settings.id == "hot" ? hot : cold })
        try await h.importCard(h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.drain(engine)
        let asset = try XCTUnwrap(engine.catalog.search(SearchQuery()).first)
        let id = try XCTUnwrap(asset.id)
        try FileManager.default.removeItem(atPath: try XCTUnwrap(asset.localPath))

        // The photo itself: the engine also reads the small library information now and then.
        func photos(_ place: Scripted) -> Int { place.downloads.withLock { $0.count { $0 == RemoteKeys.original(asset) } } }
        var restored = try await engine.originalURL(assetID: id)
        XCTAssertEqual(try sha256Hex(of: restored), asset.contentHash)
        XCTAssertEqual([photos(hot), photos(cold)], [1, 0])

        try FileManager.default.removeItem(at: restored)
        hot.downloadError.withLock { $0 = .unreachable("no route") }
        restored = try await engine.originalURL(assetID: id)
        XCTAssertEqual(try sha256Hex(of: restored), asset.contentHash)
        XCTAssertEqual([photos(hot), photos(cold)], [2, 1])
    }

    func testTheOrderOfAnyTwoPlaces() {
        let server = sftp("hot", "roll"), drive = DestinationSettings(id: "cold", kind: .local, path: "a", volumeID: "A")
        func bucket(_ id: String, _ storageClass: String?) -> DestinationSettings {
            DestinationSettings(id: id, kind: .s3, storageClass: storageClass)
        }
        for (places, expected) in [
            // Nothing saved about the class is Infrequent Access, as in an old config.
            ([server, bucket("cold", nil)], ["hot", "cold"]),
            // A drive answers at once.
            ([server, drive], ["cold", "hot"]),
            // An archive only refuses.
            ([bucket("hot", "GLACIER"), sftp("cold", "roll")], ["cold", "hot"]),
            ([bucket("hot", "GLACIER"), bucket("cold", "STANDARD")], ["cold", "hot"]),
            ([bucket("hot", "STANDARD"), bucket("cold", "STANDARD")], ["hot", "cold"]),
        ] {
            XCTAssertEqual(CacheManager.restoreOrder(places).map(\.id), expected)
            XCTAssertEqual(CacheManager.restoreOrder(places.reversed()).map(\.id), expected)
        }
    }

    // MARK: - Watchdog

    /// A verify that reads a large file back takes long. It ends when nothing moves any more, not at a fixed time.
    func testAVerifyThatReportsProgressEndsOnlyWhenItStalls() async throws {
        let timings = WatchdogTimings(firstByte: .seconds(30), stall: .seconds(30), tick: .milliseconds(10))
        let slow = await Watchdog.run(timings, progressBased: false, limit: .milliseconds(120), stall: .milliseconds(120)) { mark in
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(30))
                mark.touch()
            }
            return true
        }
        XCTAssertTrue(try slow.result.get())
        let stalled = await Watchdog.run(timings, progressBased: false, limit: .seconds(30), stall: .milliseconds(100)) { mark in
            mark.touch()
            try await Task.sleep(for: .seconds(20))
            return true
        }
        XCTAssertThrowsError(try stalled.result.get())
        let silent = await Watchdog.run(timings, progressBased: false, limit: .milliseconds(100), stall: .seconds(30)) { _ in
            try await Task.sleep(for: .seconds(20))
            return true
        }
        XCTAssertThrowsError(try silent.result.get())
    }
}
