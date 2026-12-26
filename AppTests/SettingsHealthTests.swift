import RollEngine
import XCTest
@testable import Roll

/// The sentence of the page "Settings" and the states of its rows.
@MainActor
final class SettingsHealthTests: XCTestCase {
    private typealias Facts = SettingsHealth.Facts

    private let server = DestinationSettings(id: "hot", kind: .sftp, host: "nas.example.test", port: 22, username: "u", path: "album")
    private let bucket = DestinationSettings(id: "cold", kind: .s3, endpoint: "https://s3.example.test", region: "r", bucket: "b")

    private func test(ok: Bool = true, daysAgo: Double = 1, ending: RecoveryTestResult.Ending? = nil, found: Int = 410) -> RecoveryTestResult {
        RecoveryTestResult(
            ok: ok, date: Date(timeIntervalSinceNow: -daysAgo * 86_400), photosInCatalog: 410, photosFound: ["hot": found, "cold": 410],
            filesChecked: 3, keyKind: .passphrase, problems: [], ending: ending)
    }

    private func keys(_ result: RecoveryTestResult?, _ reason: RecoveryTestReason? = nil, isThisMac: Bool = true) -> KeysStatus {
        KeysStatus(
            passphraseSetAt: .now, lastTest: result, testReason: reason, activeMac: .init(isThisMac: isThisMac, name: isThisMac ? nil : "Studio"),
            passphraseInBackup: true)
    }

    private func status(_ health: Health, _ places: [DestinationStatus]? = nil, paused: Bool = false, pending: Int = 0) -> EngineStatus {
        EngineStatus(
            health: health, pendingUploads: pending, lastSnapshotAt: nil,
            destinations: places ?? [place(), place("cold", .s3)], uploadsPaused: paused)
    }

    private func place(
        _ id: String = "hot", _ kind: DestinationKind = .sftp, reachable: Bool? = true, away: String? = nil, unchecked: Bool = false,
        sharesDisk: Bool = false, risky: RiskyDisk? = nil
    ) -> DestinationStatus {
        DestinationStatus(
            id: id, kind: kind, reachable: reachable, verifiedBytes: 0, missingDrive: away, isUnchecked: unchecked, sharesDisk: sharesDisk,
            riskyDisk: risky)
    }

    /// Two places, tested yesterday, 410 photos.
    private func facts(_ change: (inout Facts) -> Void = { _ in }) -> Facts {
        var facts = Facts()
        facts.setup = SetupState(hasKeys: true, destinations: [server, bucket])
        facts.status = status(.safe)
        facts.keys = keys(test())
        facts.libraryCount = 410
        change(&facts)
        return facts
    }

    private func assert(
        _ change: (inout Facts) -> Void, says sentence: String, _ title: String? = nil, _ action: SettingsHealth.Action = .tryAgain,
        line: UInt = #line
    ) {
        XCTAssertEqual(SettingsHealth.make(facts(change)), SettingsHealth(sentence, title, action), line: line)
    }

    private func assert(
        _ part: SettingsPart, _ change: (inout Facts) -> Void = { _ in }, shows text: String?, warns: Bool = false, line: UInt = #line
    ) {
        XCTAssertEqual(
            SettingsHealth.state(of: part, facts(change)), text.map { SettingsHealth.State(text: $0, warns: warns) }, line: line)
    }

    // MARK: All well, and what nobody knows

    func testAllWellWithTwoPlaces() {
        assert({ _ in }, says: "Everything is backed up in two places.")
        assert(.places, shows: "Two places")
        assert(.keys, shows: "Tested yesterday")
    }

    /// The good sentence needs the word of the engine for each of its parts.
    func testNothingIsPromisedThatNobodyKnows() {
        let changes: [(inout Facts) -> Void] = [
            { $0.setup = nil }, { $0.status = nil },
            { $0.status = self.status(.safe, [self.place(), self.place("cold", .s3, unchecked: true)]) },
            { $0.status = self.status(.backingUp, pending: 3) }, { $0.status = self.status(.onePlace) },
            { $0.status = self.status(.attention("No.")) }, { $0.setup?.destinations = [self.server] },
            { $0.recovery = RecoveryStatus(phase: .fillingIn(done: 1, total: 410)) },
            { $0.recovery = RecoveryStatus(phase: .idle, waiting: [WaitingPhoto(assetID: 1, name: "a", date: .now, reason: .missing)]) },
            { $0.trouble = .noAnswer }, { $0.trouble = .notRunning }, { $0.needsApproval = true },
            { $0.keys = self.keys(self.test(found: 400)) }, { $0.keys = self.keys(self.test(), isThisMac: false) },
        ]
        for (index, change) in changes.enumerated() {
            let sentence = SettingsHealth.make(facts(change)).sentence
            XCTAssertFalse(sentence.contains(SettingsHealth.allWell), "\(index): \(sentence)")
            XCTAssertFalse(sentence.isEmpty)
        }
        assert({ $0.setup = nil }, says: "Album is getting ready.")
        assert({ $0.status = nil }, says: "Looking at your backup…")
        assert(.places, { $0.setup = nil }, shows: nil)
        assert(.keys, { $0.keys = nil }, shows: nil)
    }

    func testAnEmptyLibrary() {
        assert({ $0.libraryCount = 0 }, says: "Your backup is ready. New photos go to both places.")
    }

    // MARK: The places

    func testNothingIsSetUp() {
        assert({
            $0.setup = SetupState(hasKeys: false, destinations: [])
            $0.status = self.status(.attention("Set up a backup place."), [])
            $0.keys = nil
        }, says: "Nothing is backed up yet. Choose where your copies go.", "Add a backup place", .open(.places))
        assert(.places, { $0.setup?.destinations = [] }, shows: "Not set up", warns: true)
    }

    func testOnePlaceOnly() {
        assert({
            $0.setup?.destinations = [self.server]
            $0.status = self.status(.onePlace, [self.place()])
        }, says: "You have one backup place. With a second one, your photos are safe when the first one breaks.",
            "Add a second place", .open(.places))
        assert(.places, { $0.setup?.destinations = [self.server] }, shows: "One of two", warns: true)
    }

    func testAPlaceThatDoesNotAnswer() {
        let silent: (inout Facts) -> Void = { $0.status = self.status(.backingUp, [self.place(), self.place("cold", .s3, reachable: false)]) }
        assert(silent, says: "Cloud copy 2 does not answer.", "Try again", .tryAgain)
        assert(.places, silent, shows: "Cloud copy 2 does not answer", warns: true)
        // Also when everything was there the last time.
        assert({ $0.status = self.status(.safe, [self.place(reachable: false), self.place("cold", .s3)]) },
               says: "Cloud copy 1 does not answer.", "Try again", .tryAgain)
        // The engine has a reason.
        let refused: (inout Facts) -> Void = {
            $0.status = self.status(.backingUp)
            $0.progress.pause = .destinationError(id: "cold", message: "The access key is wrong.")
        }
        assert(refused, says: "Cloud copy 2: The access key is wrong.", "Try again", .tryAgain)
        assert(.places, refused, shows: "Cloud copy 2 has a problem", warns: true)
    }

    func testADriveThatIsAway() {
        let drive = DestinationSettings(id: "hot", kind: .local, path: "Album Backup", volumeID: "V", volumeName: "Photos")
        let away = place("hot", .local, reachable: nil, away: "Photos")
        func set(_ facts: inout Facts, _ health: Health, _ place: DestinationStatus) {
            facts.setup?.destinations = [drive, self.bucket]
            facts.status = self.status(health, [place, self.place("cold", .s3)])
        }
        assert({ set(&$0, .backingUp, away) }, says: "Connect Photos. New photos wait for it.")
        // It has everything: a drive in a drawer is no problem.
        assert({ set(&$0, .safe, away) }, says: SettingsHealth.allWell)
        assert(.places, { set(&$0, .safe, away) }, shows: "Connect Photos")
        let unchecked = place("hot", .local, reachable: nil, away: "Photos", unchecked: true)
        assert({ set(&$0, .safe, unchecked) }, says: "Connect Photos, so that Album can look at the files on it.")
    }

    func testTwoPlacesOnOneDisk() {
        assert({ $0.status = self.status(.safe, [self.place(sharesDisk: true), self.place("cold", .local, sharesDisk: true)]) },
               says: BackupTexts.oneDisk, "See backup places", .open(.places))
        assert(.places, { $0.status = self.status(.safe, [self.place("hot", .local, risky: .library), self.place("cold", .s3)]) },
               shows: "Not on a disk of its own", warns: true)
    }

    // MARK: The keys

    func testKeysAreNotMade() {
        for pending in [false, true] {
            assert({
                $0.setup = SetupState(hasKeys: false, destinations: [self.server], keysPending: pending)
                $0.status = self.status(.attention("Set up the encryption keys to start backups."), [self.place()])
                $0.keys = nil
            }, says: "Your backup has no keys yet, so nothing is backed up.", "Set up keys", .open(.keys))
        }
        assert(.keys, { $0.setup?.hasKeys = false }, shows: "Not set up", warns: true)
    }

    func testThePaperKeyIsNotConfirmed() {
        assert({ $0.keysState = .unconfirmed },
               says: "Your paper key is not confirmed. Without it, a forgotten passphrase closes your backup for good.",
               "Check paper key", .checkPaperKey)
        assert(.keys, { $0.keysState = .unconfirmed }, shows: "Paper key not confirmed", warns: true)
    }

    func testAPlaceThatNoPassphraseOpens() {
        assert({ $0.keys?.placesWithoutPassphrase = ["Cloud copy 2"] },
               says: "Your passphrase does not open your backup in Cloud copy 2.", "Set a new one", .open(.keys))
    }

    func testTheRecoveryTest() {
        assert({ $0.keys = self.keys(nil, .neverTested) },
               says: "\(SettingsHealth.allWell) Test once that it can come back.", "Test recovery", .testRecovery)
        assert(.keys, { $0.keys = self.keys(nil, .neverTested) }, shows: "Never tested", warns: true)
        // Without a place there is nothing to test yet.
        assert(.keys, { ($0.keys, $0.setup) = (self.keys(nil, .neverTested), SetupState(hasKeys: true, destinations: [])) }, shows: "Never tested")
        assert({ $0.keys = self.keys(self.test(daysAgo: 300), .tooOld) },
               says: "\(SettingsHealth.allWell) \(RecoveryTestReason.tooOld.message)", "Test recovery", .testRecovery)
        assert(.keys, { $0.keys = self.keys(self.test(daysAgo: 300), .tooOld) }, shows: "Test it again", warns: true)
        for result in [test(ok: false), test(found: 400)] {
            assert({ $0.keys = self.keys(result) }, says: "Your last recovery test found a problem.", "See what it found", .open(.keys))
            assert(.keys, { $0.keys = self.keys(result) }, shows: "The last test found a problem", warns: true)
        }
        // The network went away: nothing was found.
        assert({ $0.keys = self.keys(self.test(ok: false, ending: .stopped), .lastTestStopped) },
               says: "\(SettingsHealth.allWell) The last recovery test was not complete.", "Test recovery", .testRecovery)
    }

    func testAMacThatOnlyShowsTheLibrary() {
        assert({ $0.keys = self.keys(nil, isThisMac: false) },
               says: Engine.lateClaimMessage(name: "Studio", hasNewerWork: false))
        assert({
            $0.keys = self.keys(nil, isThisMac: false)
            $0.keys?.movedFromAnotherMac = true
            $0.status = self.status(.attention("This library came from another Mac."))
        }, says: "This library came from another Mac.", "Type your key", .typeKey)
    }

    // MARK: The engine

    func testTheEngineIsNotRunning() {
        assert({ $0.trouble = .notRunning }, says: "The backup is not running, so nothing new is backed up now.")
        assert({ $0.trouble = .noAnswer }, says: "The backup does not answer, so Album cannot say how it is.")
        assert({ $0.needsApproval = true }, says: "The backup has not started. Allow Album in Login Items first.")
        for part in [SettingsPart.places, .keys, .sharing, .space] {
            assert(part, { $0.trouble = .notRunning }, shows: "Not available now", warns: true)
        }
        assert(.finder, { $0.trouble = .notRunning }, shows: "On")
    }

    func testTheBackupNeedsThePerson() {
        assert({ $0.status = self.status(.attention("3 uploads need attention")) },
               says: "3 uploads need attention.", "Try again", .tryAgain)
        assert({ $0.status = self.status(.safe, paused: true) },
               says: "The backup is paused, so new photos are only on this Mac.", "Go on", .goOn)
        assert({ $0.recovery = RecoveryStatus(phase: .idle, waiting: [WaitingPhoto(assetID: 1, name: "a", date: .now, reason: .archived)]) },
               says: "1 photo waits for its file.", "Open the Backup page", .openBackup)
    }

    func testTheBackupIsAtWork() {
        assert({
            $0.status = self.status(.backingUp, pending: 3)
            ($0.progress.filesTotal, $0.progress.filesSafe) = (312, 98)
        }, says: "98 of 312 backed up.")
        assert({ $0.recovery = RecoveryStatus(phase: .fillingIn(done: 124, total: 410)) },
               says: "Bringing back 124 of 410. You can use Album now.")
    }

    /// One thing after the other gets well: the next serious one shows.
    func testTheMostSeriousThingIsSaidFirst() {
        var facts = facts {
            $0.trouble = .notRunning
            $0.setup = SetupState(hasKeys: false, destinations: [])
            $0.status = self.status(.attention("The disk is full"), [self.place(sharesDisk: true, risky: .mac)], paused: true)
            $0.keys = self.keys(self.test(ok: false))
            $0.keysState = .unconfirmed
        }
        var said: [String] = []
        func say() { said.append(SettingsHealth.make(facts).sentence) }
        say()
        facts.trouble = nil
        say()
        facts.setup?.destinations = [server]
        say()
        facts.setup?.hasKeys = true
        say()
        facts.status?.health = .onePlace
        say()
        facts.keys = keys(test())
        say()
        facts.keysState = .confirmed
        say()
        facts.status?.destinations = [place()]
        say()
        facts.status?.uploadsPaused = false
        say()
        facts.setup?.destinations.append(bucket)
        facts.status = status(.safe)
        say()
        XCTAssertEqual(said, [
            "The backup is not running, so nothing new is backed up now.",
            "Nothing is backed up yet. Choose where your copies go.",
            "Your backup has no keys yet, so nothing is backed up.",
            "The disk is full.",
            "Your last recovery test found a problem.",
            "Your paper key is not confirmed. Without it, a forgotten passphrase closes your backup for good.",
            BackupTexts.oneDisk,
            "The backup is paused, so new photos are only on this Mac.",
            "You have one backup place. With a second one, your photos are safe when the first one breaks.",
            SettingsHealth.allWell,
        ])
    }

    // MARK: The other rows

    func testTheRowsWithoutABackup() {
        assert(.sharing, shows: nil)
        assert(.sharing, { $0.sharing.isLoaded = true }, shows: "Not set up")
        assert(.sharing, { $0.sharing = .init(isLoaded: true, lostStorage: true) }, shows: "Set up the storage again", warns: true)
        assert(.sharing, { $0.sharing = .init(isLoaded: true, hasStorage: true) }, shows: "Not tested", warns: true)
        assert(.sharing, { $0.sharing = .init(isLoaded: true, hasStorage: true, canShare: true) }, shows: "Ready")
        assert(.sharing, { $0.sharing = .init(isLoaded: true, hasStorage: true, canShare: true, links: 3) }, shows: "3 links")
        assert(.sharing, { $0.sharing = .init(isLoaded: true, hasProblem: true) }, shows: "No answer", warns: true)
        assert(.space, shows: nil)
        assert(.space, { $0.space = SpaceStatus(usedBytes: 1) }, shows: "All originals are here")
        assert(.space, { $0.space = SpaceStatus(usedBytes: 41_000_000_000, limitBytes: 50_000_000_000) },
               shows: "\(Formats.bytes(41_000_000_000)) of \(Formats.bytes(50_000_000_000))")
        assert(.space, { $0.space = SpaceStatus(limitBytes: 1, blockedReason: "Test the recovery first.") }, shows: "Nothing leaves yet", warns: true)
        assert(.ai, shows: nil)
        assert(.ai, { $0.hasAIKey = true }, shows: "On")
        assert(.ai, { $0.hasAIKey = false }, shows: "Not set up")
        assert(.finder, shows: "On")
        assert(.finder, { $0.finderProblem = FinderDomain.disabledMessage }, shows: "Turned off", warns: true)
        assert(.finder, { $0.finderProblem = FinderDomain.openFailed }, shows: "Does not work", warns: true)
        assert(.finder, { $0.hasFinderFolder = false }, shows: "Not available")
        assert(.mac, shows: nil)
        assert(.mac, { $0.cacheSize = 1_200_000_000 }, shows: "Cache: \(Formats.bytes(1_200_000_000))")
    }
}
