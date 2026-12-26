import Foundation
import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import Synchronization
import XCTest

/// A server that counts every call. The folder `album` is there, with one key file.
private final class CountingServer: Destination, HostKeyFetching, RootChecking, FactFinding {
    let id: String
    let settings: DestinationSettings
    let password: String?
    let counter: CallCounter

    init(_ settings: DestinationSettings, password: String?, counter: CallCounter) {
        (self.id, self.settings, self.password, self.counter) = (settings.id, settings, password, counter)
    }

    private func logIn(_ call: String) throws {
        guard settings.hostKey == FakeSFTP.presented else { throw DestinationError.serverNotTrusted }
        counter.add(call)
        guard password == "pw" else { throw DestinationError.authenticationFailed }
        if settings.username == "nobody" { throw DestinationError.unreachable("NIOConnectionError(host: \"10.0.0.4\", port: 23)") }
    }

    func fetchHostKey() async throws -> String { FakeSFTP.presented }
    func rootExists() async throws -> Bool {
        try logIn("rootExists")
        return settings.path == "album"
    }
    func list(prefix: String) async throws -> [RemoteObject] {
        try logIn("list")
        return settings.path == "album" ? [RemoteObject(key: "keys/daily-identity-a.age", size: 3)] : []
    }
    func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
        try logIn("download")
        try Data("key".utf8).write(to: url)
    }
    func verify(_ r: UploadRequest) async throws -> Bool { false }
    // The calls that can write.
    func upload(
        _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws { counter.add("write") }
    func checkConnection() async throws { counter.add("write") }
    func facts(deleteLock: Bool?) async -> PlaceFacts {
        counter.add("write")
        return PlaceFacts()
    }
    func delete(key: String) async throws { counter.add("write") }
}

/// The page "Where is your backup?": it only reads in a place, saves one that works, and can forget it.
final class ConnectPlaceTests: XCTestCase {
    private func settings(_ path: String = "album", username: String = "photos", hostKey: String? = nil) -> DestinationSettings {
        DestinationSettings(id: "hot", kind: .sftp, host: "nas.example.net", port: 22, username: username, path: path, hostKey: hostKey)
    }

    private func newMac(_ counter: CallCounter) throws -> (h: EngineHarness, engine: Engine, vault: KeyVault) {
        let h = try EngineHarness(self, withKeys: false)
        h.config.destinations = []
        let vault = h.ownVault(self)
        let engine = try h.makeEngine(keyVault: vault, destination: { CountingServer($0, password: $1, counter: counter) })
        return (h, engine, vault)
    }

    private func assertNothingSaved(_ h: EngineHarness, _ engine: Engine, _ vault: KeyVault, line: UInt = #line) async throws {
        let places = await engine.setupState().destinations
        XCTAssertEqual(places, [], line: line)
        XCTAssertNil(try vault.secret(account: Engine.secretAccount("hot")), "no password stays", line: line)
        let saved = try? EngineConfig.load(from: h.appSupport.appendingPathComponent("config.json"))
        XCTAssertEqual(saved?.destinations ?? [], [], line: line)
    }

    func testAServerIsOnlyReadAndSavedWhenItWorks() async throws {
        let counter = CallCounter()
        let (h, engine, vault) = try newMac(counter)

        // The first time the server only shows its key.
        let first = try await engine.connectBackupPlace(settings(), secret: "pw")
        XCTAssertTrue(first.needsTrust)
        XCTAssertEqual(first.presentedHostKey, FakeSFTP.presented)
        XCTAssertEqual(counter.count("list") + counter.count("rootExists"), 0, "no login")
        try await assertNothingSaved(h, engine, vault)

        let result = try await engine.connectBackupPlace(settings(hostKey: first.presentedHostKey), secret: "pw")
        XCTAssertEqual(result.message, "Connected.")
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.hostKeyFingerprint, first.hostKeyFingerprint)
        XCTAssertGreaterThan(counter.count("list"), 0)
        XCTAssertGreaterThan(counter.count("download"), 0, "one object that is there is read")
        let places = await engine.setupState().destinations
        XCTAssertEqual(places, [settings(hostKey: FakeSFTP.presented)])
        XCTAssertEqual(try vault.secret(account: Engine.secretAccount("hot")), "pw")

        // The saved password and the trusted key are good for the next test.
        let again = try await engine.connectBackupPlace(settings(), secret: nil)
        XCTAssertTrue(again.ok, again.message)
        XCTAssertEqual(counter.count("write"), 0, "nothing was written")
    }

    func testEachProblemHasItsOwnWords() async throws {
        let counter = CallCounter()
        let (h, engine, vault) = try newMac(counter)
        for (place, secret, words) in [
            (settings("albun", hostKey: FakeSFTP.presented), "pw", "There is no folder with this name. Check the name."),
            (settings(hostKey: FakeSFTP.presented), "wrong", "The server refused the user name or the password. Check both."),
            (settings(username: "nobody", hostKey: FakeSFTP.presented), "pw",
             "The server does not answer. Check its address and your internet connection, then try again."),
        ] {
            let result = try await engine.connectBackupPlace(place, secret: secret)
            XCTAssertFalse(result.ok)
            XCTAssertEqual(result.message, words)
        }
        try await assertNothingSaved(h, engine, vault)
        XCTAssertEqual(counter.count("write"), 0)
    }

    /// A failed test of other details keeps the place that worked.
    func testAPlaceThatWorksStaysSavedWhenAnotherOneFails() async throws {
        let (_, engine, vault) = try newMac(CallCounter())
        _ = try await engine.connectBackupPlace(settings(hostKey: FakeSFTP.presented), secret: "pw")
        let result = try await engine.connectBackupPlace(settings("albun"), secret: "other")
        XCTAssertFalse(result.ok)
        let places = await engine.setupState().destinations
        XCTAssertEqual(places, [settings(hostKey: FakeSFTP.presented)])
        XCTAssertEqual(try vault.secret(account: Engine.secretAccount("hot")), "pw")
    }

    func testAFolderOnADriveIsNeverMade() async throws {
        let h = try EngineHarness(self, withKeys: false)
        h.config.destinations = []
        let drives = try FakeDrives(h)
        try drives.connect("A")
        let engine = try h.makeEngine(
            keyVault: h.ownVault(self), destination: { Engine.defaultDestination($0, $1, volumes: drives) },
            change: { $0.volumes = drives })
        let place = DestinationSettings(id: "hot", kind: .local, path: "Album Backup", volumeID: "A", volumeName: "Photos")
        var result = try await engine.connectBackupPlace(place, secret: nil)
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.message, "There is no folder with this name. Check the name.")
        let folder = drives.folder.appendingPathComponent("Photos/Album Backup", isDirectory: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))

        try FileManager.default.createDirectory(at: folder.appendingPathComponent("keys"), withIntermediateDirectories: true)
        try Data("key".utf8).write(to: folder.appendingPathComponent("keys/daily-identity-a.age"))
        result = try await engine.connectBackupPlace(place, secret: nil)
        XCTAssertTrue(result.ok, result.message)
        XCTAssertEqual(drives.files, ["Photos/Album Backup/keys/daily-identity-a.age"])
        let places = await engine.setupState().destinations
        XCTAssertEqual(places, [place])
    }

    /// A new backup place is refused on such a disk. A backup that is there already can always be read.
    func testABackupOnTheDiskOfTheMacCanBeRead() async throws {
        let h = try EngineHarness(self, withKeys: false)
        h.config.destinations = []
        let drives = try FakeDrives(h)
        try drives.connect("A", isStartupDisk: true)
        drives.images.withLock { _ = $0.insert("A") }
        let folder = drives.folder.appendingPathComponent("Photos/Album Backup", isDirectory: true)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("keys"), withIntermediateDirectories: true)
        try Data("key".utf8).write(to: folder.appendingPathComponent("keys/daily-identity-a.age"))
        let engine = try h.makeEngine(
            keyVault: h.ownVault(self), destination: { Engine.defaultDestination($0, $1, volumes: drives) },
            change: { $0.volumes = drives })
        let place = DestinationSettings(id: "hot", kind: .local, path: "Album Backup", volumeID: "A", volumeName: "Photos")
        let result = try await engine.connectBackupPlace(place, secret: nil)
        XCTAssertTrue(result.ok, result.message)
        XCTAssertEqual(drives.files, ["Photos/Album Backup/keys/daily-identity-a.age"])
    }

    // MARK: Remove

    func testRemoveForgetsThePlaceAndTouchesNothingInIt() async throws {
        let counter = CallCounter()
        let (h, engine, vault) = try newMac(counter)
        _ = try await engine.connectBackupPlace(settings(hostKey: FakeSFTP.presented), secret: "pw")
        try await engine.removeBackupPlace(id: "hot")
        try await assertNothingSaved(h, engine, vault)
        let workers = await engine.workerIDsForTesting()
        XCTAssertEqual(workers, [])
        XCTAssertEqual(counter.count("write"), 0)
        // A place that is not there is no error.
        try await engine.removeBackupPlace(id: "hot")
    }

    /// The library of this Mac needs its places.
    func testAPlaceOfALibraryIsNotRemoved() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine()
        do {
            try await engine.removeBackupPlace(id: "hot")
            XCTFail("this Mac has a library")
        } catch {
            XCTAssertEqual(
                error as? EngineError,
                .invalidDestination("The library on this Mac uses this place. You can change it in Settings."))
        }
        let places = await engine.setupState().destinations.map(\.id)
        XCTAssertEqual(places, ["hot", "cold"])
    }
}
