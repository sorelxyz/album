import Foundation
import RollCore
import RollEngine
import XCTest
@testable import Roll

/// Task 9a: every setup and safety text comes from the engine.
final class SetupCheckTests: XCTestCase {
    private let both = [
        DestinationSettings(id: "hot", kind: .sftp, host: "h", port: 23, username: "u"),
        DestinationSettings(id: "cold", kind: .s3, endpoint: "e", region: "r", bucket: "b", accessKeyID: "k"),
    ]

    func testFirstRunFollowsTheEngineSetupState() {
        // Not loaded yet: never flash the first run.
        XCTAssertFalse(SetupCheck.needsFirstRun(setup: nil, keysState: .none))

        let nothing = SetupState(hasKeys: false, destinations: [])
        XCTAssertTrue(SetupCheck.keysMissing(setup: nothing, keysState: .none))
        XCTAssertTrue(SetupCheck.destinationsMissing(nothing))
        XCTAssertTrue(SetupCheck.needsFirstRun(setup: nothing, keysState: .none))

        // Keys made elsewhere (another app build, the helper) count: no UserDefaults guess.
        let ready = SetupState(hasKeys: true, destinations: both)
        XCTAssertFalse(SetupCheck.needsFirstRun(setup: ready, keysState: .none))
        XCTAssertFalse(SetupCheck.needsFirstRun(setup: ready, keysState: .confirmed))
        // A recovery key that this app showed but the user never confirmed: the engine has keys and
        // refuses new ones, so this is a warning, not the first run.
        XCTAssertFalse(SetupCheck.keysMissing(setup: ready, keysState: .unconfirmed))
        XCTAssertTrue(SetupCheck.recoveryUnconfirmed(setup: ready, keysState: .unconfirmed))
        XCTAssertFalse(SetupCheck.needsFirstRun(setup: ready, keysState: .unconfirmed))
        XCTAssertFalse(SetupCheck.recoveryUnconfirmed(setup: ready, keysState: .confirmed))
        XCTAssertFalse(SetupCheck.recoveryUnconfirmed(setup: nil, keysState: .unconfirmed))
        // No keys in the engine: the old unconfirmed state just means "make keys".
        XCTAssertTrue(SetupCheck.keysMissing(setup: nothing, keysState: .unconfirmed))
        XCTAssertFalse(SetupCheck.recoveryUnconfirmed(setup: nothing, keysState: .unconfirmed))

        let hotOnly = SetupState(hasKeys: true, destinations: [both[0]])
        // One place is enough to start.
        XCTAssertFalse(SetupCheck.destinationsMissing(hotOnly))
        XCTAssertFalse(SetupCheck.needsFirstRun(setup: hotOnly, keysState: .confirmed))
        XCTAssertTrue(SetupCheck.destinationsMissing(SetupState(hasKeys: true, destinations: [])))
        XCTAssertFalse(SetupCheck.keysMissing(setup: hotOnly, keysState: .confirmed))
        XCTAssertEqual(SetupCheck.settings("hot", in: hotOnly), both[0])
        XCTAssertNil(SetupCheck.settings("cold", in: hotOnly))
    }
}

final class BackupTruthTests: XCTestCase {
    private func status(kept: Int, local: Int, safe: Int, deletable: Int = 0, older: Int = 0, since: Date? = nil) -> CardImportStatus {
        CardImportStatus(
            kept: kept, localVerified: local, fullyBackedUp: safe, deletableNow: deletable, olderBackedUp: older,
            olderBackedUpSince: since)
    }

    func testAFileIsSafeOnlyWhenTheEngineVerifiedIt() {
        // Every bar at 100 %, but not verified yet: not safe.
        let uploaded = FileBackupState(assetID: 1, fileName: "P1.RW2", local: 1, hot: 1, cold: 1, note: nil)
        XCTAssertFalse(BackupTexts.isSafe(uploaded))
        var verified = uploaded
        verified.fullyBackedUp = true
        XCTAssertTrue(BackupTexts.isSafe(verified))
        // The engine's flag alone decides, whatever the bars show.
        let flagged = FileBackupState(assetID: 2, fileName: "P2.RW2", local: 1, hot: 0.4, cold: 0, note: nil, fullyBackedUp: true)
        XCTAssertTrue(BackupTexts.isSafe(flagged))
        // An upload error shows while the file is not safe.
        var stuck = uploaded
        stuck.note = "The server closed the connection."
        XCTAssertEqual(BackupTexts.stuckFiles([uploaded, verified, stuck]), [stuck])
        stuck.fullyBackedUp = true
        XCTAssertEqual(BackupTexts.stuckFiles([stuck]), [])
    }

    func testAPlaceRestsOnlyWhenTheEngineSaysSo() {
        // Without work: a backup place is done only when the engine calls the library safe, or everything is in the only place.
        XCTAssertTrue(BackupTexts.isResting(.copy1, .idle, health: .safe, copying: false))
        XCTAssertTrue(BackupTexts.isResting(.copy1, .idle, health: .onePlace, copying: false))
        XCTAssertFalse(BackupTexts.isResting(.copy1, .idle, health: .backingUp, copying: false))
        XCTAssertFalse(BackupTexts.isResting(.copy2, .idle, health: .attention("x"), copying: false))
        XCTAssertFalse(BackupTexts.isResting(.copy2, .idle, health: nil, copying: false))
        // This Mac has nothing to copy, unless an import starts.
        XCTAssertTrue(BackupTexts.isResting(.mac, .idle, health: .backingUp, copying: false))
        XCTAssertFalse(BackupTexts.isResting(.mac, .idle, health: .backingUp, copying: true))
        XCTAssertFalse(BackupTexts.isResting(.mac, .idle, health: nil, copying: false))
        let half = StageProgress(done: 1, total: 2, bytesDone: 1, bytesTotal: 2, bytesPerSecond: 0)
        XCTAssertFalse(BackupTexts.isResting(.copy1, half, health: .safe, copying: false))
    }

    func testCleanSheetOpensOnlyWhenEveryKeptFileIsSafeAndTheCardIsMounted() {
        let safe = status(kept: 3, local: 3, safe: 3, deletable: 3)
        XCTAssertTrue(BackupTexts.asksToClean(status: safe, cardMounted: true))
        XCTAssertFalse(BackupTexts.asksToClean(status: safe, cardMounted: false))
        XCTAssertFalse(BackupTexts.asksToClean(status: status(kept: 3, local: 3, safe: 2), cardMounted: true))
        XCTAssertFalse(BackupTexts.asksToClean(status: status(kept: 0, local: 0, safe: 0), cardMounted: true))
        XCTAssertFalse(BackupTexts.asksToClean(status: nil, cardMounted: true))
    }

    func testFinishedStagesStayDoneAfterTheEngineGoesIdle() {
        let safe = status(kept: 3, local: 3, safe: 3)
        let done = BackupTexts.settled(.idle, status: safe, keptBytes: 300)
        XCTAssertEqual(BackupTexts.stageLine(done), "Done and checked")
        XCTAssertEqual(BackupTexts.fraction(done), 1)
        // Not every file safe: the engine's numbers stay as they are.
        XCTAssertEqual(BackupTexts.settled(.idle, status: status(kept: 3, local: 3, safe: 2), keptBytes: 300), .idle)
        XCTAssertEqual(BackupTexts.settled(.idle, status: nil, keptBytes: 300), .idle)
    }

    func testOnMacBannerNeedsEveryKeptFileOnTheMac() {
        XCTAssertTrue(BackupTexts.onMacOnly(status: status(kept: 3, local: 3, safe: 1)))
        XCTAssertFalse(BackupTexts.onMacOnly(status: status(kept: 3, local: 2, safe: 0)))
        XCTAssertFalse(BackupTexts.onMacOnly(status: status(kept: 3, local: 3, safe: 3)))
        XCTAssertFalse(BackupTexts.onMacOnly(status: nil))
    }

    func testCleanSheetNumbersAndOlderFiles() throws {
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        // 19 December 2026, 10:00 UTC.
        let since = Date(timeIntervalSince1970: 1_797_674_400)
        let card = status(kept: 12, local: 12, safe: 12, deletable: 11, older: 6, since: since)
        XCTAssertEqual(CleanTexts.deleteCount(card, alsoOlder: true), 17)
        XCTAssertEqual(CleanTexts.deleteCount(card, alsoOlder: false), 11)
        XCTAssertEqual(CleanTexts.olderText(card, timeZone: utc), "Also delete 6 older files that were backed up on 19 December")
        var one = card
        one.olderBackedUp = 1
        one.olderBackedUpSince = nil
        XCTAssertEqual(CleanTexts.olderText(one, timeZone: utc), "Also delete 1 older file that was backed up earlier")
        one.olderBackedUpSince = since
        XCTAssertEqual(CleanTexts.olderText(one, timeZone: utc), "Also delete 1 older file that was backed up on 19 December")
        XCTAssertEqual(
            CleanTexts.headline(card, destinationCount: 2),
            "All 12 files are in both backups. Each file was read back and its checksum compared.")
        XCTAssertTrue(CleanTexts.headline(card, destinationCount: 1).contains("in the backup."))
        // Before the setup state arrives, the count comes from the engine status, never "no backup".
        let status = EngineStatus(health: .safe, pendingUploads: 0, lastSnapshotAt: nil, destinations: [
            DestinationStatus(id: "hot", kind: .sftp, reachable: true, verifiedBytes: 1),
            DestinationStatus(id: "cold", kind: .s3, reachable: true, verifiedBytes: 1),
        ])
        XCTAssertEqual(CleanTexts.destinationCount(setup: nil, status: status), 2)
        XCTAssertEqual(
            CleanTexts.destinationCount(setup: SetupState(hasKeys: true, destinations: [DestinationSettings(id: "hot", kind: .sftp)]), status: status),
            1)
        XCTAssertEqual(
            CleanTexts.checkLines(places, status: card, alsoOlder: true),
            ["On this Mac, checked", "Cloud copy 1, checked", "Cloud copy 2, checked"])
    }

    private let places = [DestinationSettings(id: "hot", kind: .sftp), DestinationSettings(id: "cold", kind: .s3)]

    /// An original can be only in the backup. Then this Mac did not check it.
    func testTheSheetSaysOnThisMacOnlyWhenItIsTrue() {
        func line(_ card: CardImportStatus, alsoOlder: Bool) -> String? {
            CleanTexts.checkLines(places, status: card, alsoOlder: alsoOlder).first
        }
        var card = status(kept: 12, local: 12, safe: 12, deletable: 12, older: 6)
        card.olderOnlyInBackup = 6
        XCTAssertEqual(line(card, alsoOlder: false), "On this Mac, checked", "the older ones stay on the card")
        XCTAssertEqual(line(card, alsoOlder: true), "12 of 18 on this Mac, checked")
        card.deletableOnlyInBackup = 1
        XCTAssertEqual(line(card, alsoOlder: false), "11 of 12 on this Mac, checked")
        card.deletableOnlyInBackup = 12
        XCTAssertEqual(line(card, alsoOlder: false), "Cloud copy 1, checked", "none is on this Mac")
        XCTAssertEqual(line(card, alsoOlder: true), "Cloud copy 1, checked")
        // Nothing is left on the card: the sheet still speaks of the kept files.
        XCTAssertEqual(line(status(kept: 12, local: 12, safe: 12), alsoOlder: false), "On this Mac, checked")
        XCTAssertEqual(line(status(kept: 12, local: 5, safe: 12), alsoOlder: false), "5 of 12 on this Mac, checked")
        XCTAssertEqual(line(status(kept: 12, local: 0, safe: 12), alsoOlder: false), "Cloud copy 1, checked")
    }
}

final class DrawerBackupPathTests: XCTestCase {
    /// 1 February 2026, 04:30 UTC: still 31 January, 23:30 in New York (UTC-5).
    private let nearMidnight = Date(timeIntervalSince1970: 1_769_920_200)

    private func details(offset: Int?, jobKeys: [(String, UploadStatus)] = []) -> PhotoDetails {
        let asset = Asset(
            id: 7, contentHash: "ab", originalName: "P1000001.RW2", kind: .photo, captureDate: nearMidnight,
            timeZoneOffsetSeconds: offset, byteSize: 10, remoteID: "0123456789abcdefghjkmnpqrs",
            localPath: nil, localVerified: false, importedAt: nearMidnight)
        let jobs = jobKeys.enumerated().map { index, entry in
            UploadJob(
                id: Int64(index + 1), assetID: 7, role: .original, destinationID: "hot", remoteKey: entry.0,
                localFile: "/tmp/x", byteCount: 10, sha256Hex: "00", crc64: 0, status: entry.1,
                updatedAt: nearMidnight)
        }
        return PhotoDetails(
            asset: asset, subjects: [], people: [], collections: [], jobs: jobs, personCovers: [:], collectionCovers: [:])
    }

    func testPathUsesTheEngineRuleInTheCaptureTimeZone() {
        // No job yet: the engine's rule, in the capture's time zone, whatever this Mac's zone is.
        XCTAssertEqual(details(offset: -5 * 3600).backupPath, "2026 / 01 / P1000001.RW2")
        XCTAssertEqual(details(offset: 9 * 3600).backupPath, "2026 / 02 / P1000001.RW2")
        XCTAssertEqual(
            RemoteLayout.folder(captureDate: nearMidnight, timeZoneOffsetSeconds: -5 * 3600), "2026/01",
            "the same rule names the remote objects")
        // Unknown zone: the engine and the app both use this Mac's zone.
        let local = RemoteLayout.folder(captureDate: nearMidnight, timeZoneOffsetSeconds: nil)
        XCTAssertEqual(details(offset: nil).backupPath, local.replacingOccurrences(of: "/", with: " / ") + " / P1000001.RW2")
    }

    func testPathFollowsTheOriginalJobKey() {
        // The key on the destination is the truth (a verified key wins over a pending one).
        let path = details(offset: 9 * 3600, jobKeys: [
            ("2026/02/pendingpendingpendingpendi.age", .pending),
            ("2026/01/0123456789abcdefghjkmnpqrs.age", .verified),
        ]).backupPath
        XCTAssertEqual(path, "2026 / 01 / P1000001.RW2")
        // A retired key is never shown.
        XCTAssertEqual(
            details(offset: -5 * 3600, jobKeys: [("2025/12/0123456789abcdefghjkmnpqrs.age", .retired)]).backupPath,
            "2026 / 01 / P1000001.RW2")
    }
}

final class EngineSelectionTests: XCTestCase {
    func testTeamNeedsTheSameTeamInInfoPlistAndSignature() {
        XCTAssertEqual(EngineSelection.team(infoPlistTeamID: "ABCDE12345", signatureTeamID: "ABCDE12345"), "ABCDE12345")
        XCTAssertNil(EngineSelection.team(infoPlistTeamID: "", signatureTeamID: nil))
        XCTAssertNil(EngineSelection.team(infoPlistTeamID: nil, signatureTeamID: "ABCDE12345"))
        // Info.plist says a team, but the build is signed ad hoc.
        XCTAssertNil(EngineSelection.team(infoPlistTeamID: "ABCDE12345", signatureTeamID: nil))
        XCTAssertNil(EngineSelection.team(infoPlistTeamID: "ABCDE12345", signatureTeamID: "ZZZZZ99999"))
        XCTAssertNil(EngineSelection.team(infoPlistTeamID: "$(DEVELOPMENT_TEAM)", signatureTeamID: nil))
    }

    func testThisBuildHasNoTeamAndRunsTheEngineInTheApp() throws {
        // The test host is this machine's ad-hoc Debug build: RollTeamID may name the team, but the
        // signature has none, so the engine runs in the app.
        let declared = Bundle.main.object(forInfoDictionaryKey: EngineSelection.teamIDInfoKey) as? String
        XCTAssertNotNil(declared, "DEVELOPMENT_TEAM is injected into Info.plist as RollTeamID")
        try XCTSkipIf(RollXPC.ownTeamID() != nil, "this build is signed with a team")
        let team = EngineSelection.team(infoPlistTeamID: declared, signatureTeamID: RollXPC.ownTeamID())
        XCTAssertNil(team)
        XCTAssertEqual(EngineSelection.mode(environment: [:], isDebug: true, team: team, helper: .enabled), .inProcess)
    }

    func testModeRules() {
        let team = "ABCDE12345"
        let preview = ["ROLL_PREVIEW": "1"]
        XCTAssertEqual(EngineSelection.mode(environment: preview, isDebug: true, team: team, helper: .enabled), .preview)
        XCTAssertEqual(EngineSelection.mode(environment: preview, isDebug: true, team: nil, helper: .notRegistered), .preview)
        // A Release build never shows the fake preview data.
        XCTAssertEqual(EngineSelection.mode(environment: preview, isDebug: false, team: nil, helper: .notRegistered), .inProcess)
        XCTAssertEqual(EngineSelection.mode(environment: preview, isDebug: false, team: team, helper: .enabled), .helper)
        XCTAssertEqual(EngineSelection.mode(environment: [:], isDebug: true, team: nil, helper: .notRegistered), .inProcess)
        XCTAssertEqual(EngineSelection.mode(environment: [:], isDebug: true, team: team, helper: .enabled), .helper)
        // Waiting for approval: the helper still, never a second engine in the app.
        XCTAssertEqual(EngineSelection.mode(environment: [:], isDebug: true, team: team, helper: .requiresApproval), .helper)
        XCTAssertEqual(EngineSelection.mode(environment: [:], isDebug: true, team: team, helper: .notRegistered), .inProcess)
        XCTAssertEqual(EngineSelection.mode(environment: [:], isDebug: true, team: team, helper: .unavailable), .inProcess)
    }

    /// An engine that cannot start never turns into fake data: it reports the reason and offers nothing.
    @MainActor
    func testUnreadableConfigGivesAnEngineThatOnlyReportsTheFailure() async throws {
        // `make()` registers or removes the real helper in a team-signed build: only the ad-hoc build runs it.
        try XCTSkipIf(RollXPC.ownTeamID() != nil, "this build is signed with a team: make() would use the real helper")
        // The in-process path unregisters a registered helper: never touch the installed app's helper.
        try XCTSkipIf(
            [.enabled, .requiresApproval].contains(EngineSelection.helperState()),
            "the installed Album's helper is registered: make() would unregister it")
        let folder = FileManager.default.temporaryDirectory.appending(path: "roll-bad-config-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("not json".utf8).write(to: folder.appending(path: "config.json"))

        let choice = await EngineSelection.make(environment: ["ROLL_APP_SUPPORT": folder.path])

        XCTAssertEqual(choice.mode, .unavailable)
        XCTAssertFalse(choice.engine is PreviewEngine)
        XCTAssertNil(choice.devDataFolder, "no dev switches on a failed engine")
        let engine = try XCTUnwrap(choice.engine as? UnavailableEngine)
        XCTAssertTrue(engine.reason.hasPrefix("Album could not start its backup engine"), engine.reason)
        let status = await engine.status()
        XCTAssertEqual(status.health, .attention(engine.reason))
        XCTAssertTrue(status.destinations.isEmpty)
        let cards = await engine.cards()
        XCTAssertTrue(cards.isEmpty)
        let cardStatus = await engine.importStatus(cardID: "any")
        XCTAssertNil(cardStatus)
        let progress = await engine.backupProgress()
        XCTAssertEqual(progress, .idle)
        do {
            _ = try await engine.cleanCard(cardID: "any", includeOlderBackedUp: true)
            XCTFail("a failed engine cleaned a card")
        } catch {}
        do {
            _ = try await engine.setupKeys(passphrase: "correct horse battery")
            XCTFail("a failed engine made keys")
        } catch {}
        // The config file was not replaced.
        XCTAssertEqual(try String(contentsOf: folder.appending(path: "config.json"), encoding: .utf8), "not json")

        // The window shows the reason and no first run.
        let app = AppEnvironment(
            engine: engine, paths: LibraryPaths(catalog: folder.appending(path: "none.sqlite"), thumbnails: folder),
            mode: choice.mode)
        XCTAssertEqual(app.engineFailure, engine.reason)
        XCTAssertFalse(app.mayShowFirstRun)
        XCTAssertTrue(AppEnvironment(paths: app.paths).mayShowFirstRun)
    }

    func testDevDataFolderOnlyInDebug() {
        let environment = ["ROLL_APP_SUPPORT": "/tmp/roll-e2e/app"]
        XCTAssertNil(EngineSelection.devAppSupport(environment: environment, isDebug: false))
        XCTAssertEqual(EngineSelection.devAppSupport(environment: environment, isDebug: true)?.path, "/tmp/roll-e2e/app")
        XCTAssertNil(EngineSelection.devAppSupport(environment: [:], isDebug: true))
        XCTAssertNil(EngineSelection.devAppSupport(environment: ["ROLL_APP_SUPPORT": ""], isDebug: true))
    }
}

@MainActor
final class AppEnvironmentTruthTests: XCTestCase {
    private func environment(_ engine: StubEngine) -> AppEnvironment {
        let folder = FileManager.default.temporaryDirectory.appending(path: "roll-env-\(UUID().uuidString)")
        return AppEnvironment(
            engine: engine, paths: LibraryPaths(catalog: folder.appending(path: "catalog.sqlite"), thumbnails: folder))
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timed out waiting for \(what)")
    }

    func testImportStatusRefreshesOnEngineEvents() async {
        let engine = StubEngine()
        let app = environment(engine)
        app.start()
        engine.state.withLock {
            $0.importStatus["card"] = CardImportStatus(
                kept: 3, localVerified: 3, fullyBackedUp: 1, deletableNow: 1, olderBackedUp: 0, olderBackedUpSince: nil)
        }
        app.beginImport(ImportSession(cardID: "card", cardName: "LUMIX", keptCount: 3, keptBytes: 3, skippedCount: 0))
        await waitUntil("the first status") { app.importStatus?.fullyBackedUp == 1 }

        engine.state.withLock {
            $0.importStatus["card"] = CardImportStatus(
                kept: 3, localVerified: 3, fullyBackedUp: 3, deletableNow: 3, olderBackedUp: 0, olderBackedUpSince: nil)
        }
        engine.send(.backupProgress(.idle))
        await waitUntil("the status after the event") { app.importStatus?.fullyBackedUp == 3 }
        XCTAssertTrue(app.importStatus?.everyKeptFileIsSafe == true)
        // Without a mounted card the sheet does not open.
        XCTAssertFalse(BackupTexts.asksToClean(status: app.importStatus, cardMounted: app.sessionCardIsMounted))
        engine.send(.cardInserted(CardSummary(
            id: "card", volumeName: "LUMIX", cameraModel: "DC-S5M2X", cameraSerial: nil, newCount: 0, newBytes: 0,
            alreadyBackedUpCount: 3)))
        await waitUntil("the card") { app.sessionCardIsMounted }
        XCTAssertTrue(BackupTexts.asksToClean(status: app.importStatus, cardMounted: app.sessionCardIsMounted))
        app.stop()
    }

    func testCardStatusIsKeptWhileTheCardIsOut() async {
        let engine = StubEngine()
        let app = environment(engine)
        let card = CardSummary(
            id: "card", volumeName: "LUMIX", cameraModel: "DC-S5M2X", cameraSerial: nil, newCount: 0, newBytes: 0,
            alreadyBackedUpCount: 0)
        let safe = CardImportStatus(
            kept: 3, localVerified: 3, fullyBackedUp: 3, deletableNow: 3, olderBackedUp: 0, olderBackedUpSince: nil)
        engine.state.withLock {
            $0.importStatus["card"] = safe
            $0.cards = [card]
        }
        app.start()
        await waitUntil("the subscription") { engine.isSubscribed }
        app.beginImport(ImportSession(cardID: "card", cardName: "LUMIX", keptCount: 3, keptBytes: 3, skippedCount: 0))
        await waitUntil("the status") { app.importStatus == safe && app.sessionCardIsMounted }

        // An engine that no longer knows the card while it is out: the last status stays.
        engine.state.withLock { $0.importStatus["card"] = nil }
        engine.send(.cardRemoved(id: "card"))
        await waitUntil("the card to leave") { !app.sessionCardIsMounted }
        let callsAfterRemoval = engine.state.withLock { $0.importStatusCalls }
        engine.send(.backupProgress(.idle))
        await waitUntil("another refresh") { engine.state.withLock { $0.importStatusCalls } > callsAfterRemoval }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(app.importStatus, safe)
        XCTAssertEqual(app.importStatus?.everyKeptFileIsSafe, true)
        XCTAssertFalse(BackupTexts.asksToClean(status: app.importStatus, cardMounted: app.sessionCardIsMounted))

        // Back in: the sheet may ask again.
        engine.state.withLock { $0.importStatus["card"] = safe }
        engine.send(.cardInserted(card))
        await waitUntil("the card to return") { app.sessionCardIsMounted }
        XCTAssertTrue(BackupTexts.asksToClean(status: app.importStatus, cardMounted: app.sessionCardIsMounted))
        app.stop()
    }

    func testSetupRefreshesWhenTheStatusChanges() async {
        let engine = StubEngine()
        engine.state.withLock { $0.setup = SetupState(hasKeys: false, destinations: []) }
        let app = environment(engine)
        app.start()
        await waitUntil("the first setup") { app.setup != nil }
        XCTAssertTrue(SetupCheck.needsFirstRun(setup: app.setup, keysState: .none))

        let hot = DestinationSettings(id: "hot", kind: .sftp, host: "h", port: 23, username: "u")
        let cold = DestinationSettings(id: "cold", kind: .s3, endpoint: "e", region: "r", bucket: "b", accessKeyID: "k")
        engine.state.withLock { $0.setup = SetupState(hasKeys: true, destinations: [hot, cold]) }
        engine.send(.statusChanged(EngineStatus(health: .safe, pendingUploads: 0, lastSnapshotAt: nil, destinations: [])))
        await waitUntil("the new setup") { app.setup?.hasKeys == true }
        XCTAssertFalse(SetupCheck.needsFirstRun(setup: app.setup, keysState: .none))
        app.stop()
    }
}

@MainActor
final class DestinationFormTests: XCTestCase {
    static let hostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFakeHostKeyForTests"

    func testFormsOpenFilledFromTheEngine() throws {
        let saved = DestinationSettings(
            id: "hot", kind: .sftp, host: "u1.your-storagebox.de", port: 23, username: "u1", path: "roll",
            hostKey: Self.hostKey)
        let form = DestinationForm.hot(saved)
        XCTAssertEqual(form.host, "u1.your-storagebox.de")
        XCTAssertEqual(form.port, "23")
        XCTAssertEqual(form.username, "u1")
        XCTAssertEqual(form.path, "roll")
        XCTAssertTrue(form.isSaved)
        XCTAssertTrue(form.hasSavedSecret, "the engine keeps the password: an empty field keeps it")
        XCTAssertNil(form.problem)
        let fingerprint = try XCTUnwrap(HostKeyFingerprint.sha256(openSSHPublicKey: Self.hostKey))
        XCTAssertEqual(form.pinnedFingerprint, fingerprint)
        XCTAssertEqual(form.trustLine, "Server key \(fingerprint) is trusted. Album stops if this key changes.")

        // Saved but never tested: the engine waits for a trusted key.
        var untrusted = saved
        untrusted.hostKey = nil
        XCTAssertEqual(DestinationForm.hot(untrusted).trustLine, DestinationForm.trustFirst)
        // Not saved: empty, and the secret is needed.
        let fresh = DestinationForm.hot()
        XCTAssertFalse(fresh.isSaved)
        XCTAssertNil(fresh.trustLine)
        XCTAssertEqual(fresh.problem, "Type the host.")
    }

    func testLocalFolderDestinationKeepsItsKind() {
        let form = DestinationForm.cold(DestinationSettings(id: "cold", kind: .local, path: "/tmp/roll-cold"))
        XCTAssertEqual(form.kind, .local)
        XCTAssertEqual(form.settings, DestinationSettings(id: "cold", kind: .local, path: "/tmp/roll-cold"))
        XCTAssertNil(form.problem)
        XCTAssertFalse(form.hasSavedSecret)
    }

    /// The first test only shows the key; "Trust this server" pins it for the tested settings, then
    /// tests again (final review I5).
    func testTrustThisServerPinsTheShownKey() async throws {
        let engine = StubEngine()
        engine.state.withLock {
            $0.testResult = DestinationTestResult(
                ok: false, message: "Check the key.", hostKeyFingerprint: "SHA256:abc", presentedHostKey: Self.hostKey)
        }
        let form = DestinationForm.hot()
        form.host = "h"
        form.username = "u"
        form.secret = "pw"
        form.test(engine: engine)
        for _ in 0..<200 where !form.needsTrust { try await Task.sleep(for: .milliseconds(10)) }
        let tested = DestinationSettings(id: "hot", kind: .sftp, host: "h", port: 22, username: "u")
        XCTAssertEqual(form.phase, .needsTrust(message: "Check the key.", fingerprint: "SHA256:abc", key: Self.hostKey, tested: tested))
        XCTAssertNil(form.pinnedFingerprint, "nothing is trusted yet")
        XCTAssertEqual(engine.state.withLock { $0.saved.map(\.0.hostKey) }, [nil])

        // The fields changed after the test: the key is not pinned to other settings.
        form.host = "other"
        form.trust(engine: engine)
        XCTAssertEqual(form.phase, .failed(DestinationForm.settingsChanged))
        XCTAssertEqual(engine.state.withLock { $0.saved.count }, 1)

        form.host = "h"
        form.test(engine: engine)
        for _ in 0..<200 where !form.needsTrust { try await Task.sleep(for: .milliseconds(10)) }
        engine.state.withLock {
            $0.testResult = DestinationTestResult(ok: true, message: "Connected.", hostKeyFingerprint: "SHA256:abc")
        }
        form.trust(engine: engine)
        for _ in 0..<200 where form.phase == .working || form.needsTrust { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(form.phase, .connected(message: "Connected.", fingerprint: "SHA256:abc"))
        XCTAssertEqual(form.pinnedFingerprint, "SHA256:abc")
        let last = try XCTUnwrap(engine.state.withLock { $0.saved.last })
        XCTAssertEqual(last.0.hostKey, Self.hostKey)
        XCTAssertNil(last.1, "trusting sends no secret again")
    }

    func testConnectionTestShowsTheEnginesFingerprint() async throws {
        let engine = StubEngine()
        engine.state.withLock {
            $0.testResult = DestinationTestResult(ok: true, message: "Connected.", hostKeyFingerprint: "SHA256:abc")
        }
        let form = DestinationForm.hot()
        form.host = "h"
        form.username = "u"
        form.secret = "pw"
        var savedCalls = 0
        form.test(engine: engine) { savedCalls += 1 }
        for _ in 0..<200 where form.phase == .working || form.phase == .idle {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(form.phase, .connected(message: "Connected.", fingerprint: "SHA256:abc"))
        XCTAssertEqual(form.pinnedFingerprint, "SHA256:abc")
        XCTAssertEqual(form.secret, "", "the secret field is cleared after the engine stored it")
        XCTAssertEqual(engine.state.withLock { $0.saved.first?.1 }, "pw")
        XCTAssertGreaterThan(savedCalls, 0)
    }
}
