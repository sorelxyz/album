import RollEngine
import XCTest
@testable import Roll

/// "Where is your backup?": the forms of a recovery only read, and "Continue" looks where the user typed.
@MainActor
final class ConnectPageTests: XCTestCase {
    private let engine = StubEngine()
    private let saved = DestinationSettings(
        id: "hot", kind: .sftp, host: "nas.example.net", port: 22, username: "photos", path: "album", hostKey: "ssh-ed25519 AAAA")

    private func wait(_ form: DestinationForm) async throws {
        for _ in 0..<500 where form.phase == .working { try await Task.sleep(for: .milliseconds(2)) }
    }

    private func typed() -> DestinationForm {
        let form = DestinationForm.hot(readsOnly: true)
        (form.host, form.username, form.path, form.secret) = ("nas.example.net", "photos", "album", "pw")
        return form
    }

    // MARK: The test

    /// The protecting rule: the full test can make a folder and a file in the place. Here only `connectBackupPlace` runs.
    func testTheTestOnlyReads() async throws {
        let form = typed()
        engine.state.withLock {
            $0.recovery.connection = .success(DestinationTestResult(
                ok: false, message: "Check the key.", hostKeyFingerprint: "SHA256:abc", presentedHostKey: "ssh-ed25519 AAAA"))
        }
        var timesSaved = 0
        form.test(engine: engine) { timesSaved += 1 }
        try await wait(form)
        XCTAssertTrue(form.needsTrust)
        XCTAssertFalse(form.isSaved)
        XCTAssertEqual(form.secret, "pw", "it is needed again after the question")

        engine.state.withLock {
            $0.recovery.connection = .success(DestinationTestResult(ok: true, message: "Connected.", hostKeyFingerprint: "SHA256:abc"))
        }
        form.trust(engine: engine) { timesSaved += 1 }
        try await wait(form)
        XCTAssertEqual(form.phase, .connected(message: "Connected.", fingerprint: "SHA256:abc"))
        XCTAssertTrue(form.isSaved)
        XCTAssertEqual(form.secret, "", "it is not kept")
        XCTAssertGreaterThan(timesSaved, 0)
        let state = engine.state.withLock { $0 }
        XCTAssertEqual(state.recovery.connected.map(\.0.hostKey), [nil, "ssh-ed25519 AAAA"])
        XCTAssertEqual(state.recovery.connected.map(\.1), ["pw", "pw"])
        XCTAssertEqual(state.saved.count, 0, "saveDestination makes a folder on a drive")
    }

    /// The word of the row is about the saved place, as the engine saw it last. It never stands above a text that says the opposite.
    func testTheRowSaysConnectedOnlyWhenNothingSaysOtherwise() async throws {
        let form = DestinationForm.hot(readsOnly: true)
        let status = DestinationStatus(id: "hot", kind: .sftp, reachable: true, verifiedBytes: 0)
        XCTAssertNil(DestinationsView.state(of: form, status: status, failed: false)?.text)
        form.fill(from: saved)
        XCTAssertEqual(DestinationsView.state(of: form, status: status, failed: false)?.text, "Connected")
        XCTAssertNil(DestinationsView.state(of: form, status: status, failed: true)?.text, "Continue got no answer")
        form.path = "albun"
        XCTAssertNil(DestinationsView.state(of: form, status: status, failed: false)?.text, "the form shows another place")

        let flow = RecoveryFlow(engine: engine)
        engine.state.withLock { $0.existing = ExistingKeys(found: [], unreachable: ["hot"], reasons: ["hot": .loginRefused]) }
        await flow.lookInPlaces()
        XCTAssertEqual(flow.failedPlaces, ["hot"])
        engine.state.withLock { $0.existing = ExistingKeys(found: [], unreachable: []) }
        await flow.lookInPlaces()
        XCTAssertEqual(flow.failedPlaces, [])
    }

    /// The settings: the engine saves what its test finds out about a place, so that is no change of the user.
    func testWhatATestFindsOutIsSaved() async throws {
        func check(_ form: DestinationForm, finds result: DestinationTestResult, line: UInt = #line) async throws {
            engine.state.withLock { $0.testResult = result }
            form.test(engine: engine)
            try await wait(form)
            XCTAssertFalse(form.isChanged, line: line)
            let status = DestinationStatus(id: form.id, kind: form.kind, reachable: true, verifiedBytes: 0)
            XCTAssertEqual(DestinationsView.state(of: form, status: status, failed: false)?.text, "Connected", line: line)
        }
        let bucket = DestinationForm.cold()
        (bucket.bucket, bucket.accessKeyID, bucket.secret) = ("album", "key", "secret")
        try await check(bucket, finds: DestinationTestResult(ok: true, message: "Connected.", deleteLock: true))
        XCTAssertEqual(bucket.settings.deleteLock, true)
        let server = DestinationForm.hot(saved)
        try await check(server, finds: DestinationTestResult(
            ok: true, message: "Connected.", hostKeyFingerprint: "SHA256:abc", verifiesByReading: true))
        XCTAssertTrue(server.readsFilesBack)
        // What the user changes after it is a change.
        server.readsFilesBack = false
        XCTAssertTrue(server.isChanged)
    }

    func testAFailedTestSavesNothing() async throws {
        let form = typed()
        engine.state.withLock {
            $0.recovery.connection = .success(DestinationTestResult(ok: false, message: "There is no folder with this name. Check the name."))
        }
        form.test(engine: engine)
        try await wait(form)
        XCTAssertEqual(form.phase, .failed("There is no folder with this name. Check the name."))
        XCTAssertFalse(form.isSaved)
        XCTAssertEqual(form.secret, "pw")
    }

    // MARK: Remove

    func testRemoveEmptiesTheForm() async throws {
        let form = DestinationForm.hot(saved, readsOnly: true)
        engine.state.withLock { $0.recovery.removeFailure = EngineError.invalidDestination("The library on this Mac uses this place.") }
        form.remove(engine: engine)
        try await wait(form)
        XCTAssertEqual(form.phase, .failed("The library on this Mac uses this place."))
        XCTAssertTrue(form.isSaved)

        engine.state.withLock { $0.recovery.removeFailure = nil }
        var removed = 0
        form.remove(engine: engine) { removed += 1 }
        try await wait(form)
        XCTAssertEqual(engine.state.withLock { $0.recovery.removedPlaces }, ["hot"])
        XCTAssertEqual(removed, 1)
        XCTAssertFalse(form.isSaved)
        XCTAssertFalse(form.isChanged)
        XCTAssertEqual(form.settings, DestinationForm.hot().settings)
        XCTAssertNil(form.pinnedFingerprint)
    }

    /// The app hears a moment later, or not at all, that the engine forgot the place. Until then it does not come back into its form.
    func testARemovedPlaceDoesNotComeBack() async throws {
        let form = DestinationForm.hot(saved, readsOnly: true), before = SetupState(hasKeys: false, destinations: [saved])
        form.remove(engine: engine)
        try await wait(form)
        form.fillIfEmpty(from: before)
        form.fillIfEmpty(from: nil)
        form.fillIfEmpty(from: before)
        XCTAssertFalse(form.isSaved)
        XCTAssertFalse(form.isChanged)
        // The engine forgot it, and then got it again.
        form.fillIfEmpty(from: SetupState(hasKeys: false, destinations: []))
        form.fillIfEmpty(from: before)
        XCTAssertTrue(form.isSaved)
    }

    /// The answer of a test belongs to the page where it was asked.
    func testBackWaitsForTheTest() {
        let first = DestinationForm.hot(readsOnly: true), second = DestinationForm.cold(readsOnly: true)
        XCTAssertTrue(ConnectPage.canGoBack([first, second]))
        for form in [first, second] {
            form.phase = .working
            XCTAssertFalse(ConnectPage.canGoBack([first, second]))
            form.phase = .failed("No.")
            XCTAssertTrue(ConnectPage.canGoBack([first, second]))
        }
    }

    // MARK: Continue

    func testContinueWaitsForTheTest() {
        let first = DestinationForm.hot(readsOnly: true), second = DestinationForm.cold(readsOnly: true)
        XCTAssertEqual(ConnectPage([first, second]), ConnectPage(canContinue: false, hint: nil), "nothing is typed yet")
        first.host = "nas.example.net"
        XCTAssertEqual(
            ConnectPage([first, second]), ConnectPage(canContinue: false, hint: "Test the connection of Cloud copy 1 first."))
        first.fill(from: saved)
        XCTAssertEqual(ConnectPage([first, second]), ConnectPage(canContinue: true, hint: nil))

        // Another folder, or another password: "Continue" would look in the saved one.
        first.path = "album-2"
        XCTAssertEqual(
            ConnectPage([first, second]), ConnectPage(canContinue: false, hint: "Test the connection of Cloud copy 1 first."))
        first.path = "album"
        XCTAssertTrue(ConnectPage([first, second]).canContinue)
        first.secret = "pw"
        XCTAssertFalse(ConnectPage([first, second]).canContinue)
        first.secret = ""

        // The second place is empty, whatever kind it shows; with something typed it waits too.
        second.choose(DestinationKind.sftp)
        second.choose(DestinationKind.s3)
        second.choose(DestinationForm.Provider.aws)
        XCTAssertTrue(ConnectPage([first, second]).canContinue)
        second.bucket = "album"
        XCTAssertFalse(ConnectPage([first, second]).canContinue)
    }

    /// The first place works. The second one is typed, does not work, and the user closes it: one place is enough.
    func testCloseForgetsAPlaceThatWasNeverSaved() async throws {
        let first = DestinationForm.hot(saved, readsOnly: true), second = DestinationForm.cold(readsOnly: true)
        second.choose(DestinationForm.Provider.aws)
        (second.bucket, second.accessKeyID, second.secret) = ("album", "key", "secret")
        engine.state.withLock {
            $0.recovery.connection = .success(DestinationTestResult(ok: false, message: "This bucket does not exist."))
        }
        second.test(engine: engine)
        try await wait(second)
        XCTAssertEqual(second.phase, .failed("This bucket does not exist."))
        XCTAssertEqual(
            ConnectPage([first, second]), ConnectPage(canContinue: false, hint: "Test the connection of Cloud copy 2 first."))

        second.close(saved: nil)
        XCTAssertFalse(second.isChanged)
        XCTAssertEqual(second.settings, DestinationForm.cold().settings)
        XCTAssertEqual(second.secret, "")
        XCTAssertTrue(second.canFold)
        XCTAssertEqual(ConnectPage([first, second]), ConnectPage(canContinue: true, hint: nil))
    }

    /// Both are typed, and the first one is tested first: what is typed in the second one stays in sight.
    func testAFormWithTypedTextDoesNotFold() async throws {
        let first = typed(), second = DestinationForm.cold(readsOnly: true)
        XCTAssertTrue(second.canFold)
        second.bucket = "album"
        engine.state.withLock {
            $0.recovery.connection = .success(DestinationTestResult(ok: true, message: "Connected.", hostKeyFingerprint: "SHA256:abc"))
        }
        first.test(engine: engine)
        try await wait(first)
        XCTAssertTrue(first.isSaved)
        XCTAssertFalse(second.canFold)
        XCTAssertEqual(ConnectPage([first, second]).hint, "Test the connection of Cloud copy 2 first.")
        second.close(saved: nil)
        XCTAssertTrue(second.canFold)
        XCTAssertTrue(ConnectPage([first, second]).canContinue)
    }

    /// An address that the user typed counts, and one that Album filled in does not.
    func testATypedAddressCounts() {
        let form = DestinationForm.cold(readsOnly: true)
        for provider in DestinationForm.Provider.allCases {
            form.choose(provider)
            XCTAssertFalse(form.isChanged, provider.title)
        }
        form.endpoint = "https://minio.example.net"
        XCTAssertTrue(form.isChanged)
        XCTAssertFalse(form.canFold)
        form.endpoint = ""
        form.region = "home"
        XCTAssertTrue(form.isChanged)
        form.close(saved: nil)
        XCTAssertFalse(form.isChanged)
        form.region = "eu-west-gra"
        XCTAssertTrue(form.isChanged, "another region of OVHcloud")
        form.close(saved: nil)
        form.choose(DestinationKind.sftp)
        XCTAssertFalse(form.isChanged)
        form.port = "2222"
        XCTAssertTrue(form.isChanged)
        form.close(saved: nil)
        XCTAssertTrue(form.canFold)
    }

    func testCloseGoesBackToTheSavedPlace() {
        let form = DestinationForm.hot(saved, readsOnly: true)
        (form.path, form.secret, form.phase) = ("albun", "pw", .failed("There is no folder with this name. Check the name."))
        form.close(saved: nil)
        XCTAssertTrue(form.isSaved, "the settings of the engine can come later")
        XCTAssertEqual(form.path, "album")
        XCTAssertFalse(form.isChanged)
        XCTAssertTrue(form.canFold)
    }

    /// A drive has "Save" and no "Test connection".
    func testTheHintNamesTheButtonOfADrive() {
        let form = DestinationForm.hot(DestinationSettings(id: "hot", kind: .local, path: "Album Backup", volumeID: "A", volumeName: "Photos"), readsOnly: true)
        form.path = "Album"
        XCTAssertEqual(ConnectPage([form]).hint, "Save Drive copy 1 first.")
    }

    /// "Save" is off until the user chose a folder, so the hint does not send them there.
    func testTheHintOfADriveWithoutAFolder() {
        let first = DestinationForm.hot(saved, readsOnly: true), second = DestinationForm.cold(readsOnly: true)
        second.bucket = "album"
        second.choose(DestinationKind.local)
        XCTAssertNotNil(second.problem)
        XCTAssertEqual(ConnectPage([first, second]).hint, "Choose a folder on Drive copy 2, or close it.")
        // Without a saved place no form has "Close".
        XCTAssertEqual(ConnectPage([DestinationForm.hot(readsOnly: true), second]).hint, "Choose a folder on Drive copy 2 first.")
    }

    func testAServerThatIsNotTrustedIsNoPlaceYet() {
        var untrusted = saved
        untrusted.hostKey = nil
        XCTAssertFalse(ConnectPage([DestinationForm.hot(untrusted, readsOnly: true)]).canContinue)
        let archive = DestinationSettings(
            id: "cold", kind: .s3, endpoint: DestinationForm.ovhEndpoint, region: "eu-west-par", bucket: "album", accessKeyID: "key",
            storageClass: "DEEP_ARCHIVE")
        XCTAssertFalse(ConnectPage([DestinationForm.cold(archive, readsOnly: true)]).canContinue, "it takes hours")
        XCTAssertTrue(ConnectPage([DestinationForm.hot(saved, readsOnly: true), DestinationForm.cold(archive, readsOnly: true)]).canContinue)
    }
}
