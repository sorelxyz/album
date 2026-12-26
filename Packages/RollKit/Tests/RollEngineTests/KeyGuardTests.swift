import Foundation
import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import Synchronization
import XCTest

final class KeyGuardTests: XCTestCase {
    private let serviceA = "app.roll.keys.keyguard.a.\(UUID().uuidString)"
    private let serviceB = "app.roll.keys.keyguard.b.\(UUID().uuidString)"
    private let passphrase = "correct horse battery staple"

    override func tearDown() {
        for service in [serviceA, serviceB] {
            let vault = KeyVault(service: service, useDataProtectionKeychain: false)
            try? vault.delete(account: KeyVault.dailyIdentityAccount)
            try? vault.delete(account: Engine.pendingKeysAccount)
        }
        super.tearDown()
    }

    private func vault(_ service: String) -> KeyVault { KeyVault(service: service, useDataProtectionKeychain: false) }

    private func seedKeyFile(in folder: URL, hash: String = "deadbeef", bytes: Data = Data("not a real key".utf8)) throws -> String {
        let name = "keys/daily-identity-\(hash).age"
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url)
        return name
    }

    /// Engine A makes keys, uploads one asset. Returns the kit; engine B (fresh app support, same places) is the second Mac.
    private func makeBackup() async throws -> (a: EngineHarness, kit: RecoveryKit, b: EngineHarness, engineB: Engine) {
        let a = try EngineHarness(self, withKeys: false)
        let engineA = try a.makeEngine(keyVault: vault(serviceA), keyWorkFactor: 10)
        let kit = try await engineA.setupKeys(passphrase: passphrase)
        try await engineA.confirmRecoveryKey(recoveryRecipient: kit.recoveryRecipient)
        let card = try a.makeCard(names: ["P1000001.RW2"])
        try await a.importCard(card, into: engineA)
        try await a.drain(engineA)

        let b = try EngineHarness(self, withKeys: false)
        b.config.destinations = [
            DestinationSettings(id: "hot", kind: .local, path: a.hot.path),
            DestinationSettings(id: "cold", kind: .local, path: a.cold.path),
        ]
        let engineB = try b.makeEngine(keyVault: vault(serviceB), keyWorkFactor: 10)
        return (a, kit, b, engineB)
    }

    func testSetupKeysRefusedWhenDestinationHoldsKeys() async throws {
        let h = try EngineHarness(self, withKeys: false)
        let name = try seedKeyFile(in: h.cold)
        let engine = try h.makeEngine(keyVault: vault(serviceA), keyWorkFactor: 10)

        let found = await engine.existingBackupKeys()
        XCTAssertEqual(found.found, [KeyFileRef(destinationID: "cold", key: name)])
        XCTAssertEqual(found.unreachable, [])

        do {
            _ = try await engine.setupKeys(passphrase: passphrase)
            XCTFail("new keys must be refused")
        } catch {
            XCTAssertEqual(error as? EngineError, .existingBackupFound)
        }
        let state = await engine.setupState()
        XCTAssertFalse(state.hasKeys)
        XCTAssertFalse(state.keysPending)
        let configFile = h.appSupport.appendingPathComponent("config.json")
        if FileManager.default.fileExists(atPath: configFile.path) {
            XCTAssertEqual(try EngineConfig.load(from: configFile).recipients, [])
        }
        XCTAssertNil(try vault(serviceA).secret(account: Engine.pendingKeysAccount))
        XCTAssertEqual(regularFiles(under: h.hot), [])
    }

    func testSetupKeysAllowedOnEmptyDestinations() async throws {
        let h = try EngineHarness(self, withKeys: false)
        let engine = try h.makeEngine(keyVault: vault(serviceA), keyWorkFactor: 10)
        let found = await engine.existingBackupKeys()
        XCTAssertEqual(found, ExistingKeys(found: [], unreachable: []))
        let kit = try await engine.setupKeys(passphrase: passphrase)
        XCTAssertTrue(kit.recoveryIdentityBech32.hasPrefix("AGE-SECRET-KEY-1"))
    }

    func testUnreachableDestinationIsReported() async throws {
        let h = try EngineHarness(self, withKeys: false)
        try FileManager.default.removeItem(at: h.cold)
        let engine = try h.makeEngine(keyVault: vault(serviceA), keyWorkFactor: 10)
        let found = await engine.existingBackupKeys()
        XCTAssertEqual(found.unreachable, ["cold"])
        XCTAssertEqual(found.found, [])
    }

    /// A server whose key nobody trusted yet is never asked: that would send it the password. For new keys it counts as not
    /// checked.
    func testAServerThatIsNotTrustedIsNotAskedForKeys() async throws {
        let h = try EngineHarness(self, withKeys: false)
        let name = try seedKeyFile(in: h.cold)
        h.config.destinations[0] = DestinationSettings(
            id: "hot", kind: .sftp, host: "u1.example.net", port: 23, username: "u1", path: "roll")
        let counter = CallCounter()
        let engine = try h.makeEngine(keyVault: h.ownVault(self), destination: { settings, _ in
            settings.kind == .sftp
                ? CountingSFTP(id: settings.id, counter: counter) as any Destination
                : LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!))
        }, keyWorkFactor: 10)

        var existing = await engine.existingBackupKeys()
        XCTAssertEqual(existing.found, [KeyFileRef(destinationID: "cold", key: name)])
        XCTAssertEqual(existing.unreachable, ["hot"])
        XCTAssertEqual(existing.reasons, ["hot": .serverNotTrusted])
        do {
            try await engine.restoreKeys(
                passphrase: passphrase, recoveryIdentity: AgeIdentity.generate().bech32, allowUnverifiedRecovery: true)
            XCTFail("the key file is not a real one")
        } catch {
            XCTAssertEqual(error as? EngineError, .keyNotChecked(KeyGuard.damagedKeyFile(in: "Drive copy 2")))
        }

        try FileManager.default.removeItem(at: h.cold.appendingPathComponent(name))
        existing = await engine.existingBackupKeys()
        XCTAssertEqual(existing.found, [])
        do {
            _ = try await engine.setupKeys(passphrase: passphrase)
            XCTFail("a place that nobody could look in can hold keys")
        } catch {
            XCTAssertEqual(error as? EngineError, .backupCheckFailed("Cloud copy 1"))
        }
        XCTAssertEqual(counter.count("list") + counter.count("download"), 0, "no call that logs in")
    }

    /// One place that never answers has its own limit, shorter than the app waits for the engine, and hides no other place.
    func testAPlaceThatNeverAnswersHidesNoOtherPlace() async throws {
        let h = try EngineHarness(self, withKeys: false)
        let name = try seedKeyFile(in: h.cold)
        let engine = try h.makeEngine(keyVault: vault(serviceA), destination: { settings, _ in
            settings.id == "hot"
                ? NeverListing(id: settings.id) as any Destination
                : LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!))
        }, watchdog: WatchdogTimings(firstByte: .milliseconds(200), stall: .milliseconds(200), tick: .milliseconds(20)))

        let start = ContinuousClock.now
        let existing = await engine.existingBackupKeys()

        XCTAssertLessThan(ContinuousClock.now - start, .seconds(5))
        XCTAssertEqual(existing.found, [KeyFileRef(destinationID: "cold", key: name)])
        XCTAssertEqual(existing.unreachable, ["hot"])
        XCTAssertLessThan(KeyGuard.placeLimit, .seconds(15), "the app waits 15 s for the whole answer")
    }

    func testRestoreKeysRoundTrip() async throws {
        let (a, kit, b, engineB) = try await makeBackup()
        let found = await engineB.existingBackupKeys()
        XCTAssertEqual(Set(found.found.map(\.destinationID)), ["hot", "cold"])

        try await engineB.restoreKeys(passphrase: passphrase, recoveryIdentity: kit.recoveryIdentityBech32)

        let saved = try EngineConfig.load(from: b.appSupport.appendingPathComponent("config.json"))
        XCTAssertEqual(saved.recipients, [kit.dailyRecipient, kit.recoveryRecipient])
        let state = await engineB.setupState()
        XCTAssertTrue(state.hasKeys)
        XCTAssertFalse(state.keysPending)
        let daily = try XCTUnwrap(try vault(serviceB).dailyIdentity())
        XCTAssertEqual(daily.recipient.bech32, kit.dailyRecipient)

        // B can decrypt a sidecar that A uploaded.
        let sidecar = try XCTUnwrap(regularFiles(under: a.hot).first { $0.hasSuffix(".json.age") })
        let plain = try Age.decrypt(try Data(contentsOf: a.hot.appendingPathComponent(sidecar)), identities: [daily])
        XCTAssertFalse(plain.isEmpty)

        // The recovery identity is nowhere on disk, and the key file was not uploaded again.
        for file in regularFiles(under: b.root) {
            let data = try Data(contentsOf: b.root.appendingPathComponent(file))
            XCTAssertNil(data.range(of: Data(kit.recoveryIdentityBech32.utf8)), file)
        }
        XCTAssertEqual(regularFiles(under: a.hot).filter { $0.hasPrefix("keys/daily-identity") }.count, 1)
        // Keys are restored once.
        do {
            try await engineB.restoreKeys(passphrase: passphrase, recoveryIdentity: kit.recoveryIdentityBech32)
            XCTFail("a second restore must be refused")
        } catch {
            XCTAssertEqual(error as? EngineError, .keysAlreadySetUp)
        }
    }

    func testRestoreKeysRejectsWrongPassphrase() async throws {
        let (_, kit, b, engineB) = try await makeBackup()
        do {
            try await engineB.restoreKeys(passphrase: "wrong passphrase", recoveryIdentity: kit.recoveryIdentityBech32)
            XCTFail("a wrong passphrase must fail")
        } catch {
            XCTAssertEqual(error as? EngineError, .passphraseDoesNotMatch)
        }
        try await assertNothingSaved(b, engine: engineB)
    }

    func testRestoreKeysRejectsWrongRecoveryKey() async throws {
        let (_, _, b, engineB) = try await makeBackup()
        do {
            try await engineB.restoreKeys(passphrase: passphrase, recoveryIdentity: AgeIdentity.generate().bech32)
            XCTFail("a wrong recovery key must fail")
        } catch {
            XCTAssertEqual(error as? EngineError, .recoveryKeyDoesNotMatch)
        }
        do {
            try await engineB.restoreKeys(passphrase: passphrase, recoveryIdentity: "not a key")
            XCTFail("a text that is no key must fail")
        } catch {
            XCTAssertEqual(error as? EngineError, .recoveryKeyDoesNotMatch)
        }
        try await assertNothingSaved(b, engine: engineB)
    }

    private func assertNothingSaved(_ b: EngineHarness, engine: Engine) async throws {
        let state = await engine.setupState()
        XCTAssertFalse(state.hasKeys)
        XCTAssertNil(try vault(serviceB).dailyIdentity())
        let configFile = b.appSupport.appendingPathComponent("config.json")
        if FileManager.default.fileExists(atPath: configFile.path) {
            XCTAssertEqual(try EngineConfig.load(from: configFile).recipients, [])
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.config.wrappedKeyURL.path))
    }

    func testForeignKeyFilePausesDestination() async throws {
        let whole = try Age.encrypt(Data("a key".utf8), passphrase: "theirs", workFactor: 10)
        let foreign = "This place holds a backup made with other keys. Use Restore keys, or choose another folder or bucket."
        // A file that is empty or cut says nothing about keys. Nothing is uploaded next to it either.
        let damaged = "This place has a damaged key file of another backup. Choose another folder or bucket."
        for (bytes, message) in [(whole, foreign), (Data(), damaged), (whole.prefix(60), damaged)] {
            let h = try EngineHarness(self, withKeys: true)
            _ = try seedKeyFile(in: h.cold, hash: "00000000", bytes: bytes)
            let engine = try h.makeEngine(keyVault: vault(serviceA))
            let expected = PauseReason.destinationError(id: "cold", message: message)
            try await h.wait("the cold destination pauses") { await engine.backupProgress().pause == expected }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(regularFiles(under: h.cold), ["keys/daily-identity-00000000.age"])
            await engine.stop()
        }
    }

    /// The list of the place works, but its key file cannot be read, or the read never ends. Then the name decides, and nothing is
    /// uploaded next to the keys of another backup.
    func testAForeignKeyFileThatCannotBeReadPausesDestination() async throws {
        for neverEnds in [true, false] {
            let h = try EngineHarness(self, withKeys: true)
            let foreign = try seedKeyFile(in: h.cold, hash: "00000000")
            let engine = try h.makeEngine(
                keyVault: vault(serviceA),
                destination: { settings, _ in
                    let folder = LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!))
                    return settings.id == "cold" ? UnreadableKeys(inner: folder, neverEnds: neverEnds) as any Destination : folder
                },
                watchdog: WatchdogTimings(firstByte: .seconds(1), stall: .seconds(2), tick: .milliseconds(50)))
            try await h.importCard(h.makeCard(names: ["P1000001.RW2"]), into: engine)
            try await h.wait("the files in the other place") { regularFiles(under: h.hot).contains { $0.hasSuffix(".json.age") } }
            let expected = PauseReason.destinationError(id: "cold", message: KeyGuard.foreignKeysMessage)
            // Until the place decides: it pauses, or it uploads.
            try await h.wait(timeout: 30, "the decision") {
                let pause = await engine.backupProgress().pause
                return pause == expected || regularFiles(under: h.cold).count > 1
            }
            try await Task.sleep(for: .milliseconds(500))
            XCTAssertEqual(regularFiles(under: h.cold), [foreign], "never ends: \(neverEnds)")
            let pause = await engine.backupProgress().pause
            XCTAssertEqual(pause, expected, "never ends: \(neverEnds)")
            await engine.stop()
        }
    }

    /// A place that lists its files and does not give the ones in `keys/`.
    private struct UnreadableKeys: Destination {
        let inner: LocalFolderDestination
        let neverEnds: Bool
        var id: String { inner.id }

        func upload(
            _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
            progress: @escaping @Sendable (TransferProgress) -> Void
        ) async throws { try await inner.upload(r, resume: resume, saveResume: saveResume, progress: progress) }
        func verify(_ r: UploadRequest) async throws -> Bool { try await inner.verify(r) }
        func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
            guard key.hasPrefix(KeyGuard.prefix) else { return try await inner.download(key: key, to: url, progress: progress) }
            if neverEnds { try await Task.sleep(for: .seconds(3600)) }
            throw DestinationError.unreachable("test: no read")
        }
        func list(prefix: String) async throws -> [RemoteObject] { try await inner.list(prefix: prefix) }
        func checkConnection() async throws { try await inner.checkConnection() }
    }

    func testOwnKeyFileDoesNotPause() async throws {
        let h = try EngineHarness(self, withKeys: true)
        let own = RemoteKeys.dailyIdentity(recipient: h.daily.recipient.bech32)
        let url = h.cold.appendingPathComponent(own)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("wrapped".utf8).write(to: url)
        let engine = try h.makeEngine(keyVault: vault(serviceA))
        try await Task.sleep(for: .milliseconds(500))
        let pause = await engine.backupProgress().pause
        if case .destinationError? = pause { XCTFail("an own key file must not pause: \(String(describing: pause))") }
    }

    // MARK: - Fix round 1

    /// A destination that forwards to a folder, records every list prefix and can fail lists outside `keys/`.
    private final class WatchedDestination: Destination, @unchecked Sendable {
        let inner: LocalFolderDestination
        let failOtherLists: Bool
        private let seen = NSLock()
        private var prefixes: [String] = []
        var id: String { inner.id }

        init(_ inner: LocalFolderDestination, failOtherLists: Bool) {
            self.inner = inner
            self.failOtherLists = failOtherLists
        }

        var listedPrefixes: [String] { seen.withLock { prefixes } }

        func upload(
            _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
            progress: @escaping @Sendable (TransferProgress) -> Void
        ) async throws { try await inner.upload(r, resume: resume, saveResume: saveResume, progress: progress) }
        func verify(_ r: UploadRequest) async throws -> Bool { try await inner.verify(r) }
        func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
            try await inner.download(key: key, to: url, progress: progress)
        }
        func list(prefix: String) async throws -> [RemoteObject] {
            seen.withLock { prefixes.append(prefix) }
            if failOtherLists, prefix != "keys/" { throw DestinationError.unreachable("test: listing failed") }
            return try await extra.withLock { $0 }.filter { $0.hasPrefix(prefix) }.map { RemoteObject(key: $0, size: 4) }
                + inner.list(prefix: prefix)
        }
        /// Files that a server lists besides the ones in the folder.
        let extra = Mutex<[String]>([])
        func checkConnection() async throws { try await inner.checkConnection() }
    }

    /// A backup made by hand: a wrapped daily key under its real name, and optionally one sidecar in this
    /// month's folder encrypted to the daily and the recovery key.
    private func handMadeBackup(
        in folder: URL, withSidecar: Bool
    ) throws -> (daily: AgeIdentity, recovery: AgeIdentity) {
        let daily = AgeIdentity.generate()
        let recovery = AgeIdentity.generate()
        let file = "# public key: \(daily.recipient.bech32)\n\(daily.bech32)\n"
        let wrapped = try Age.encrypt(Data(file.utf8), passphrase: passphrase, workFactor: 10)
        let name = RemoteKeys.dailyIdentity(recipient: daily.recipient.bech32)
        try write(wrapped, to: folder.appendingPathComponent(name))
        if withSidecar {
            let sidecar = try Age.encrypt(Data("{}".utf8), recipients: [daily.recipient, recovery.recipient])
            let month = KeyGuard.monthPrefix(from: Date(), back: 0)
            try write(sidecar, to: folder.appendingPathComponent("\(month)ABCDEFGH.json.age"))
        }
        return (daily, recovery)
    }

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private func fresh(
        pointingAt folder: URL, failOtherLists: Bool = false
    ) throws -> (h: EngineHarness, engine: Engine, watched: WatchedDestination) {
        let h = try EngineHarness(self, withKeys: false)
        h.config.destinations = [DestinationSettings(id: "hot", kind: .local, path: folder.path)]
        let watched = WatchedDestination(
            LocalFolderDestination(id: "hot", root: folder), failOtherLists: failOtherLists)
        let engine = try h.makeEngine(keyVault: vault(serviceB), destination: { _, _ in watched }, keyWorkFactor: 10)
        return (h, engine, watched)
    }

    func testEmptyBackupNeedsConfirmationThenRestoresWhenAllowed() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kg-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try handMadeBackup(in: folder, withSidecar: false)
        let (h, engine, _) = try fresh(pointingAt: folder)
        let typed = AgeIdentity.generate()

        do {
            try await engine.restoreKeys(passphrase: passphrase, recoveryIdentity: typed.bech32)
            XCTFail("an unchecked recovery key must not be saved by default")
        } catch {
            XCTAssertEqual(error as? EngineError, .recoveryKeyCannotBeChecked)
        }
        try await assertNothingSaved(h, engine: engine)

        try await engine.restoreKeys(
            passphrase: passphrase, recoveryIdentity: typed.bech32, allowUnverifiedRecovery: true)
        let saved = try EngineConfig.load(from: h.appSupport.appendingPathComponent("config.json"))
        XCTAssertEqual(saved.recipients.count, 2)
        XCTAssertEqual(saved.recipients[1], typed.recipient.bech32)
    }

    func testListingErrorIsNotTakenAsAnEmptyBackup() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kg-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try handMadeBackup(in: folder, withSidecar: false)
        let (h, engine, _) = try fresh(pointingAt: folder, failOtherLists: true)
        for allow in [false, true] {
            do {
                try await engine.restoreKeys(
                    passphrase: passphrase, recoveryIdentity: AgeIdentity.generate().bech32,
                    allowUnverifiedRecovery: allow)
                XCTFail("a failed listing must not commit keys (allow \(allow))")
            } catch {
                XCTAssertEqual(error as? EngineError, .backupCheckFailed("Drive copy 1"))
            }
        }
        try await assertNothingSaved(h, engine: engine)
    }

    /// A server that got its files from an exFAT drive has the `._` files of macOS too. They are no proof of a key.
    func testAFileOfMacOSIsNoProof() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kg-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let (_, recovery) = try handMadeBackup(in: folder, withSidecar: true)
        try write(Data([0, 5, 22, 7]), to: folder.appendingPathComponent("catalog/._roll-20261220-101500.sqlite.age"))
        let (_, engine, watched) = try fresh(pointingAt: folder)
        watched.extra.withLock { $0 = ["catalog/._roll-20261220-101500.sqlite.age"] }
        try await engine.restoreKeys(passphrase: passphrase, recoveryIdentity: recovery.bech32)
    }

    func testProofUsesBoundedListsAndOnlyTheHeader() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kg-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let (daily, recovery) = try handMadeBackup(in: folder, withSidecar: true)
        let (h, engine, watched) = try fresh(pointingAt: folder)

        // A wrong recovery key is caught by the header alone.
        do {
            try await engine.restoreKeys(passphrase: passphrase, recoveryIdentity: AgeIdentity.generate().bech32)
            XCTFail("a wrong recovery key must fail")
        } catch {
            XCTAssertEqual(error as? EngineError, .recoveryKeyDoesNotMatch)
        }
        try await engine.restoreKeys(passphrase: passphrase, recoveryIdentity: recovery.bech32)
        let saved = try EngineConfig.load(from: h.appSupport.appendingPathComponent("config.json"))
        XCTAssertEqual(saved.recipients, [daily.recipient.bech32, recovery.recipient.bech32])

        // Every list is `keys/`, `catalog/` or one `YYYY/MM/`: never a whole year.
        let allowed = try NSRegularExpression(pattern: #"^(keys/|catalog/|\d{4}/\d{2}/)$"#)
        for prefix in watched.listedPrefixes {
            XCTAssertNotNil(
                allowed.firstMatch(in: prefix, range: NSRange(prefix.startIndex..., in: prefix)), "list \(prefix)")
        }
        // No plaintext of a proof object is left in the temporary folder.
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path))?
            .filter { $0.hasPrefix("roll-restore-keys-") } ?? []
        XCTAssertEqual(leftovers, [])
    }

    func testOpensHeaderOnlyForARecipient() throws {
        let a = AgeIdentity.generate()
        let b = AgeIdentity.generate()
        let data = try Age.encrypt(Data(repeating: 7, count: 200_000), recipients: [a.recipient])
        XCTAssertTrue(Age.opensHeader(of: data.prefix(4096), identities: [a]))
        XCTAssertFalse(Age.opensHeader(of: data.prefix(4096), identities: [b]))
        XCTAssertFalse(Age.opensHeader(of: Data("not age".utf8), identities: [a]))
    }

    func testSetupKeysRefusedWhenADestinationCannotBeListed() async throws {
        let h = try EngineHarness(self, withKeys: false)
        try FileManager.default.removeItem(at: h.cold)
        let engine = try h.makeEngine(keyVault: vault(serviceA), keyWorkFactor: 10)
        do {
            _ = try await engine.setupKeys(passphrase: passphrase)
            XCTFail("new keys must be refused when a place cannot be checked")
        } catch {
            XCTAssertEqual(error as? EngineError, .backupCheckFailed("Drive copy 2"))
        }
        let state = await engine.setupState()
        XCTAssertFalse(state.keysPending)
        XCTAssertNil(try vault(serviceA).secret(account: Engine.pendingKeysAccount))
    }

    func testRemovingTheForeignKeyFileEndsThePause() async throws {
        let h = try EngineHarness(self, withKeys: true)
        let foreign = try seedKeyFile(in: h.cold, hash: "00000000")
        var hooks = EngineTestHooks(
            policyFactory: neverPause, idlePoll: .milliseconds(100), keyWorkFactor: 10)
        hooks.blockedRetry = .milliseconds(50)
        let engine = try Engine(
            config: h.config, keyVault: vault(serviceA),
            destinationFactory: { settings, _ in
                LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!))
            },
            clock: Date.init, watchCards: false, testHooks: hooks)
        await engine.start()
        defer { Task { await engine.stop() } }
        try await h.wait("the cold destination pauses") {
            if case .destinationError(id: "cold", message: _)? = await engine.backupProgress().pause { return true }
            return false
        }
        try FileManager.default.removeItem(at: h.cold.appendingPathComponent(foreign))
        try await h.wait(timeout: 30, "the pause ends") {
            if case .destinationError(id: "cold", message: _)? = await engine.backupProgress().pause { return false }
            return true
        }
    }

    /// The app talks to the helper over XPC: `recoveryKeyCannotBeChecked` must arrive as the typed error.
    func testCannotBeCheckedArrivesTypedOverXPC() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kg-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try handMadeBackup(in: folder, withSidecar: false)
        let (h, engine, _) = try fresh(pointingAt: folder)
        let server = XPCEngineServer(engine: engine, listener: .anonymous(), policy: .acceptAll)
        server.resume()
        let client = XPCEngineClient(endpoint: server.endpoint, catalogPath: engine.catalogPath)
        defer { client.invalidate() }
        let typed = AgeIdentity.generate().bech32

        do {
            try await client.restoreKeys(passphrase: passphrase, recoveryIdentity: typed)
            XCTFail("expected recoveryKeyCannotBeChecked")
        } catch {
            XCTAssertEqual(error as? EngineError, .recoveryKeyCannotBeChecked)
        }
        do {
            try await client.restoreKeys(passphrase: "wrong", recoveryIdentity: typed)
            XCTFail("expected passphraseDoesNotMatch")
        } catch {
            XCTAssertEqual(error as? EngineError, .passphraseDoesNotMatch)
        }
        try await assertNothingSaved(h, engine: engine)
        try await client.restoreKeys(passphrase: passphrase, recoveryIdentity: typed, allowUnverifiedRecovery: true)
        let state = await client.setupState()
        XCTAssertTrue(state.hasKeys)
    }
}

/// A place that takes the question and never answers, also not after a cancellation.
final class NeverListing: Destination {
    let id: String
    init(id: String) { self.id = id }
    func upload(
        _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws { throw DestinationError.unreachable("fake") }
    func verify(_ r: UploadRequest) async throws -> Bool { false }
    func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
        throw DestinationError.unreachable("fake")
    }
    func list(prefix: String) async throws -> [RemoteObject] {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().asyncAfter(deadline: .now() + 20) { continuation.resume() }
        }
        return []
    }
    func checkConnection() async throws {}
}
