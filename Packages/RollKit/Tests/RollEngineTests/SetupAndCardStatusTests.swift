import Foundation
import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import XCTest

/// `setupState`, `importStatus`, the per-file safety flag and the host key fingerprint (Task 9a).
final class SetupAndCardStatusTests: XCTestCase {
    /// Appends a byte so the copy has new content (a different asset).
    private func makeDistinct(_ card: MountedVolume, _ name: String, byte: UInt8) throws {
        let handle = try FileHandle(forWritingTo: card.url.appendingPathComponent("DCIM/100_PANA/\(name)"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([byte]))
        try handle.close()
    }

    private func cardID(_ engine: Engine, _ card: MountedVolume) async throws -> String {
        await engine.handleMountedForTesting(card)
        let cards = await engine.cards()
        return try XCTUnwrap(cards.first { $0.id.contains(card.url.lastPathComponent) }?.id)
    }

    // MARK: - Setup state

    func testSetupStateReportsKeysAndDestinationsWithoutSecrets() async throws {
        let h = try EngineHarness(self, withKeys: false)
        let engine = try h.makeEngine(keyVault: h.ownVault(self), keyWorkFactor: 10)

        let before = await engine.setupState()
        XCTAssertFalse(before.hasKeys)
        XCTAssertEqual(before.destinations.map(\.id), ["hot", "cold"])
        XCTAssertEqual(before.destinations.first?.path, h.hot.path)

        let kit = try await engine.setupKeys(passphrase: "correct horse battery staple")
        try await engine.confirmRecoveryKey(recoveryRecipient: kit.recoveryRecipient)
        let sftp = DestinationSettings(id: "hot", kind: .sftp, host: "u1.example.net", port: 23, username: "u1", path: "roll")
        try await engine.saveDestination(sftp, secret: "the-sftp-password-1")

        let after = await engine.setupState()
        XCTAssertTrue(after.hasKeys)
        XCTAssertEqual(after.destinations.first { $0.id == "hot" }, sftp)
        let json = String(decoding: try JSONEncoder().encode(after), as: UTF8.self)
        XCTAssertFalse(json.contains("the-sftp-password-1"), "a secret left the engine: \(json)")
    }

    // MARK: - Card status

    func testImportStatusCountsOnlyThisCardsKeptFiles() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let card = try h.makeCard(names: ["P1000001.RW2", "P1000002.RW2", "P1000003.RW2"])
        try makeDistinct(card, "P1000002.RW2", byte: 1)
        try makeDistinct(card, "P1000003.RW2", byte: 2)

        let unknown = await engine.importStatus(cardID: "no-such-card")
        XCTAssertNil(unknown)
        let id = try await cardID(engine, card)
        let mounted = try await knownStatus(h, engine, id)
        XCTAssertEqual(mounted, CardImportStatus(
            kept: 0, localVerified: 0, fullyBackedUp: 0, deletableNow: 0, olderBackedUp: 0, olderBackedUpSince: nil,
            onCard: 3, notInAlbum: 3, inAlbumNotSafe: 0))

        let items = try await engine.reviewItems(cardID: id)
        try await engine.startImport(
            cardID: id, decisions: items.map { ReviewDecision(itemID: $0.id, keep: $0.fileName != "P1000003.RW2") })
        await engine.waitForImport()
        let imported = try await XCTUnwrapAsync(await engine.importStatus(cardID: id))
        XCTAssertEqual(imported.kept, 2)
        XCTAssertEqual(imported.localVerified, 2)

        try await h.drain(engine)
        let safe = try await knownStatus(h, engine, id)
        XCTAssertEqual(safe, CardImportStatus(
            kept: 2, localVerified: 2, fullyBackedUp: 2, deletableNow: 2, olderBackedUp: 0, olderBackedUpSince: nil,
            onCard: 3, notInAlbum: 1, inAlbumNotSafe: 0))
        XCTAssertTrue(safe.everyKeptFileIsSafe)

        // The snapshot and the key are backed up too, but are not files of this card.
        let progress = await engine.backupProgress()
        XCTAssertTrue(progress.files.allSatisfy(\.fullyBackedUp))

        let result = try await engine.cleanCard(cardID: id, includeOlderBackedUp: false)
        XCTAssertEqual(result, CleanResult(deleted: 2, refused: 0, skippedNotKept: 1))
        let cleaned = try await knownStatus(h, engine, id)
        // The cleaned files are still kept and safe; none is left to delete.
        XCTAssertEqual(cleaned, CardImportStatus(
            kept: 2, localVerified: 2, fullyBackedUp: 2, deletableNow: 0, olderBackedUp: 0, olderBackedUpSince: nil,
            onCard: 1, notInAlbum: 1, inAlbumNotSafe: 0))
    }

    func testNothingIsSafeWhileOneDestinationFails() async throws {
        let h = try EngineHarness(self)
        // cold is unreachable: its folder does not exist.
        try FileManager.default.removeItem(at: h.cold)
        let engine = try h.makeEngine()
        let card = try h.makeCard(names: ["P1000001.RW2"])
        let id = try await h.importCard(card, into: engine)
        let catalog = engine.catalog
        try await h.wait(timeout: 60, "hot to verify and cold to fail") {
            let jobs = try catalog.allJobs().filter { $0.assetID != nil }
            return jobs.filter { $0.destinationID == "hot" }.allSatisfy { $0.status == .verified }
                && jobs.contains { $0.destinationID == "cold" && $0.status == .failed }
        }

        let status = try await XCTUnwrapAsync(await engine.importStatus(cardID: id))
        XCTAssertEqual(status.kept, 1)
        XCTAssertEqual(status.localVerified, 1)
        XCTAssertEqual(status.fullyBackedUp, 0)
        XCTAssertEqual(status.deletableNow, 0)
        XCTAssertFalse(status.everyKeptFileIsSafe)
        let progress = await engine.backupProgress()
        let file = try XCTUnwrap(progress.files.first { $0.fileName == "P1000001.RW2" })
        XCTAssertEqual(file.hot, 1)
        XCTAssertFalse(file.fullyBackedUp)
    }

    func testOlderFilesCountWithTheDateTheyWereBackedUp() async throws {
        let h = try EngineHarness(self)
        let card = try h.makeCard(names: ["P1000001.RW2"])
        let first = try h.makeEngine()
        try await h.importCard(card, into: first)
        try await h.drain(first)
        let olderAsset = try XCTUnwrap(first.catalog.search(SearchQuery(), limit: 10).first)
        let backedUpAt = try XCTUnwrap(
            first.catalog.jobs(assetID: olderAsset.id!).filter { $0.role == .original || $0.role == .sidecar }
                .map(\.updatedAt).max())
        await first.stop()

        // A new session: one new file next to the older one.
        let newFile = card.url.appendingPathComponent("DCIM/100_PANA/P1000002.RW2")
        try FileManager.default.copyItem(at: card.url.appendingPathComponent("DCIM/100_PANA/P1000001.RW2"), to: newFile)
        try makeDistinct(card, "P1000002.RW2", byte: 7)
        let engine = try h.makeEngine()
        let id = try await cardID(engine, card)
        let items = try await engine.reviewItems(cardID: id)
        XCTAssertEqual(items.filter(\.alreadyBackedUp).map(\.id), ["DCIM/100_PANA/P1000001.RW2"])
        // The review sends decisions for the new files only.
        try await engine.startImport(
            cardID: id, decisions: items.filter { !$0.alreadyBackedUp }.map { ReviewDecision(itemID: $0.id, keep: true) })
        await engine.waitForImport()
        try await h.drain(engine)

        let status = try await XCTUnwrapAsync(await engine.importStatus(cardID: id))
        XCTAssertEqual(status.kept, 1)
        XCTAssertEqual(status.fullyBackedUp, 1)
        XCTAssertEqual(status.deletableNow, 1)
        XCTAssertEqual(status.olderBackedUp, 1)
        XCTAssertEqual(try XCTUnwrap(status.olderBackedUpSince).timeIntervalSince1970, backedUpAt.timeIntervalSince1970, accuracy: 0.01)
        XCTAssertEqual([status.deletableOnlyInBackup, status.olderOnlyInBackup], [0, 0])

        // The originals leave this Mac one after the other: the files can still go, and the sheet says where the photos are.
        for (asset, away) in [(olderAsset, [0, 1]), (try XCTUnwrap(engine.catalog.search(SearchQuery()).first { $0.id != olderAsset.id }), [1, 1])] {
            try h.takeAwayOriginal(asset, engine)
            let now = try await XCTUnwrapAsync(await engine.importStatus(cardID: id))
            XCTAssertEqual([now.deletableNow, now.olderBackedUp], [1, 1])
            XCTAssertEqual([now.deletableOnlyInBackup, now.olderOnlyInBackup], away)
        }
    }

    func testACardStatusOfAnOlderHelper() throws {
        let old = Data(#"{"kept":2,"localVerified":2,"fullyBackedUp":2,"deletableNow":1,"olderBackedUp":3}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(CardImportStatus.self, from: old), CardImportStatus(
            kept: 2, localVerified: 2, fullyBackedUp: 2, deletableNow: 1, olderBackedUp: 3, olderBackedUpSince: nil))
    }

    /// The app refreshes `importStatus` on `.importProgress`, `.backupProgress` and `.statusChanged`.
    /// That must reach "every kept file is safe" without any other trigger.
    func testRefreshingOnEventsReachesEveryFileSafe() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let card = try h.makeCard(names: ["P1000001.RW2", "P1000002.RW2"])
        try makeDistinct(card, "P1000002.RW2", byte: 3)
        let id = try await cardID(engine, card)
        let events = engine.events()
        let items = try await engine.reviewItems(cardID: id)
        try await engine.startImport(cardID: id, decisions: items.map { ReviewDecision(itemID: $0.id, keep: true) })

        let watcher = Task { () -> CardImportStatus? in
            for await event in events {
                switch event {
                case .importProgress, .backupProgress, .statusChanged:
                    if let status = await engine.importStatus(cardID: id), status.everyKeptFileIsSafe { return status }
                default:
                    continue
                }
            }
            return nil
        }
        let timeout = Task {
            try await Task.sleep(for: .seconds(90))
            watcher.cancel()
        }
        let seen = await watcher.value
        timeout.cancel()
        XCTAssertEqual(seen?.fullyBackedUp, 2, "no event came after the last file became safe")
    }

    // MARK: - Host key fingerprint

    func testFingerprintMatchesSSHKeygen() throws {
        let keygen = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: keygen.path), "ssh-keygen is missing")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("fp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = dir.appendingPathComponent("host")
        func run(_ arguments: [String]) throws -> String {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = keygen
            process.arguments = arguments
            process.standardOutput = pipe
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            return String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }
        _ = try run(["-q", "-t", "ed25519", "-N", "", "-C", "test", "-f", key.path])
        // "256 SHA256:abc… test (ED25519)"
        let expected = try run(["-l", "-E", "sha256", "-f", key.path + ".pub"]).split(separator: " ")[1]
        let line = try String(contentsOf: URL(fileURLWithPath: key.path + ".pub"), encoding: .utf8)

        XCTAssertEqual(HostKeyFingerprint.sha256(openSSHPublicKey: line), String(expected))
        XCTAssertNil(HostKeyFingerprint.sha256(openSSHPublicKey: "ssh-ed25519"))
        XCTAssertNil(HostKeyFingerprint.sha256(openSSHPublicKey: "ssh-ed25519 !!!not-base64!!!"))
    }

    func testConnectionTestReturnsThePinnedFingerprint() async throws {
        let h = try EngineHarness(self)
        h.config.destinations = []
        let engine = try h.makeEngine(destination: { settings, _ in
            FakeSFTP(id: settings.id, pinnedKey: settings.hostKey)
        })
        try await engine.saveDestination(
            DestinationSettings(id: "hot", kind: .sftp, host: "u1.example.net", port: 23, username: "u1", path: "roll"),
            secret: nil)
        let expected = try XCTUnwrap(HostKeyFingerprint.sha256(openSSHPublicKey: FakeSFTP.presented))

        // The first test shows the presented key's fingerprint for the user to check.
        let first = try await engine.testDestination(id: "hot")
        XCTAssertFalse(first.ok, first.message)
        XCTAssertEqual(first.hostKeyFingerprint, expected)
        XCTAssertTrue(first.message.contains(expected), first.message)
        try await engine.saveDestination(
            DestinationSettings(
                id: "hot", kind: .sftp, host: "u1.example.net", port: 23, username: "u1", path: "roll",
                hostKey: first.presentedHostKey),
            secret: nil)
        // Later tests report the same pinned key.
        let second = try await engine.testDestination(id: "hot")
        XCTAssertTrue(second.ok, second.message)
        XCTAssertEqual(second.hostKeyFingerprint, expected)

        // A local folder has no host key.
        try await engine.saveDestination(DestinationSettings(id: "cold", kind: .local, path: h.cold.path), secret: nil)
        let local = try await engine.testDestination(id: "cold")
        XCTAssertNil(local.hostKeyFingerprint)
    }

    // MARK: - Remote folder rule

    func testRemoteFolderUsesTheCaptureTimeZone() {
        // 1 February 2026, 04:30 UTC is still 31 January at 23:30 in New York (UTC-5).
        let date = Date(timeIntervalSince1970: 1_769_920_200)
        XCTAssertEqual(RemoteLayout.folder(captureDate: date, timeZoneOffsetSeconds: -5 * 3600), "2026/01")
        XCTAssertEqual(RemoteLayout.folder(captureDate: date, timeZoneOffsetSeconds: 0), "2026/02")
        XCTAssertEqual(RemoteLayout.folder(captureDate: date, timeZoneOffsetSeconds: 9 * 3600), "2026/02")
        // The engine's keys use the same rule.
        XCTAssertEqual(RemoteKeys.folder(for: date, offsetSeconds: -5 * 3600), "2026/01")

        XCTAssertEqual(RemoteLayout.folder(ofRemoteKey: "2026/01/0123456789abcdefghjkmnpqrs.age"), "2026/01")
        XCTAssertEqual(RemoteLayout.folder(ofRemoteKey: "2026/01/0123456789abcdefghjkmnpqrs.json.age"), "2026/01")
        XCTAssertNil(RemoteLayout.folder(ofRemoteKey: "keys/daily-identity.age"))
        XCTAssertNil(RemoteLayout.folder(ofRemoteKey: "catalog/roll-20260101-000000-abcd.sqlite.age"))
    }
}

/// `XCTUnwrap` for a value produced by an `await`.
func XCTUnwrapAsync<T>(
    _ expression: @autoclosure () async throws -> T?, file: StaticString = #filePath, line: UInt = #line
) async throws -> T {
    let value = try await expression()
    return try XCTUnwrap(value, file: file, line: line)
}

/// Fix round 1: the card can leave during the backup ("You can remove the card, but do not format it yet").
final class CardRemountStatusTests: XCTestCase {
    func testRemovedAndReinsertedCardKeepsItsImportStatus() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        let card = try h.makeCard(names: ["P1000001.RW2", "P1000002.RW2", "P1000003.RW2"])
        for (name, byte) in [("P1000002.RW2", UInt8(1)), ("P1000003.RW2", UInt8(2))] {
            let handle = try FileHandle(forWritingTo: card.url.appendingPathComponent("DCIM/100_PANA/\(name)"))
            try handle.seekToEnd()
            try handle.write(contentsOf: Data([byte]))
            try handle.close()
        }
        let id = try await h.importCard(card, into: engine) { $0.fileName != "P1000003.RW2" }

        // The card leaves before the backup ends.
        await engine.handleUnmounted(card.url)
        let cards = await engine.cards()
        XCTAssertTrue(cards.isEmpty)
        let away = try await XCTUnwrapAsync(await engine.importStatus(cardID: id))
        XCTAssertEqual(away.kept, 2)
        XCTAssertEqual(away.deletableNow, 0, "nothing on a card that is not there can be deleted")

        // The backup finishes while the card is out, and the status follows.
        try await h.drain(engine)
        let safeAway = try await XCTUnwrapAsync(await engine.importStatus(cardID: id))
        XCTAssertEqual(safeAway.fullyBackedUp, 2)
        XCTAssertTrue(safeAway.everyKeptFileIsSafe)

        // Back in: the same kept files, deletable again; the skipped file stays skipped.
        await engine.handleMountedForTesting(card)
        let back = try await knownStatus(h, engine, id)
        XCTAssertEqual(back, CardImportStatus(
            kept: 2, localVerified: 2, fullyBackedUp: 2, deletableNow: 2, olderBackedUp: 0, olderBackedUpSince: nil,
            onCard: 3, notInAlbum: 1, inAlbumNotSafe: 0))
        let result = try await engine.cleanCard(cardID: id, includeOlderBackedUp: false)
        XCTAssertEqual(result, CleanResult(deleted: 2, refused: 0, skippedNotKept: 1))
    }
}

/// The status once the engine knows its numbers about the whole card: it may have to read files first. Without the mark: it
/// has no value that a test can know.
private func knownStatus(_ h: EngineHarness, _ engine: Engine, _ cardID: String) async throws -> CardImportStatus {
    try await h.wait(timeout: 30, "the numbers of the card") { await engine.importStatus(cardID: cardID)?.onCard != nil }
    let known = await engine.importStatus(cardID: cardID)
    var status = try XCTUnwrap(known)
    XCTAssertNotNil(status.notInAlbumMark)
    status.notInAlbumMark = nil
    return status
}
