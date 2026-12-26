import CoreGraphics
import Foundation
import GRDB
import ImageIO
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import Synchronization
import UniformTypeIdentifiers
import XCTest

/// Two cloud copies of one library, as local folders. Macs come and go; the clouds stay.
final class TestClouds: Sendable {
    let root: URL
    let hot: TestCloud
    let cold: TestCloud

    init(_ test: XCTestCase) throws {
        root = RunSteps.folder.appendingPathComponent("RecoveryTests-\(UUID().uuidString)", isDirectory: true)
        hot = try TestCloud(id: "hot", folder: root.appendingPathComponent("hot", isDirectory: true))
        cold = try TestCloud(id: "cold", folder: root.appendingPathComponent("cold", isDirectory: true))
        let root = self.root
        test.addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    }

    var all: [TestCloud] { [hot, cold] }
    subscript(id: String) -> TestCloud { id == "hot" ? hot : cold }
}

/// One cloud copy: what it holds, what happened to it, and the ways in which it fails.
final class TestCloud: Sendable {
    let id: String
    let folder: URL

    private struct State {
        var isDown = false
        /// Object names that no upload may write now.
        var holdsUploads: (@Sendable (String) -> Bool)?
        var refusesDownloads: (@Sendable (String) -> Bool)?
        var refusesLists: (@Sendable (String) -> Bool)?
        /// A server that takes no password, and how often it refused one.
        var refusesLogins = false
        var refusedLogins = 0
        /// Objects that are there and missing in every list.
        var hidesFromLists: (@Sendable (String) -> Bool)?
        var uploadDelay: (@Sendable (String) -> Duration)?
        var listDelay: Duration = .zero
        var refusesChecks: (@Sendable (String) -> Bool)?
        var refusesDeletes = false
        /// Like an SFTP server whose folder is not there: every list is empty.
        var folderIsMissing = false
        /// Lists and checks that never come back while this is set.
        var hangs = false
        var hung = 0
        var uploads: [String] = []
        var downloads: [String] = []
        var deletes: [String] = []
        var lists: [String] = []
        var verifies: [String] = []
        var onVerify: (@Sendable (String) async -> Void)?
        var onDownload: (@Sendable (String) async -> Void)?
        var onDelete: (@Sendable (String) async -> Void)?
        var connectionTests = 0
    }

    private let state = Mutex(State())

    init(id: String, folder: URL) throws {
        self.id = id
        self.folder = folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    /// Every object with a digest of its bytes. The file of an upload that goes on is no object yet.
    func objects() throws -> [String: String] {
        try Dictionary(uniqueKeysWithValues: names().map { ($0, try sha256Hex(of: folder.appendingPathComponent($0))) })
    }

    /// The complete objects, as `list` gives them: not a file that is still being written.
    func names(_ prefix: String = "") -> [String] {
        regularFiles(under: folder).filter { $0.hasPrefix(prefix) && !$0.hasSuffix(ObjectKey.partialSuffix) }
    }
    func file(_ name: String) -> URL { folder.appendingPathComponent(name) }
    func remove(_ name: String) throws { try FileManager.default.removeItem(at: file(name)) }

    func damage(_ name: String) throws {
        var bytes = try Data(contentsOf: file(name))
        for offset in stride(from: bytes.count / 2, to: bytes.count, by: 11) { bytes[offset] ^= 0x5A }
        try bytes.write(to: file(name))
    }

    /// Leaves only the start of the object.
    func cut(_ name: String, to size: Int = 10) throws {
        try Data(contentsOf: file(name)).prefix(size).write(to: file(name))
    }

    var folderIsMissing: Bool {
        get { state.withLock { $0.folderIsMissing } }
        set { state.withLock { $0.folderIsMissing = newValue } }
    }

    /// A server that takes the question and does not answer. `hung` counts the questions.
    var hangs: Bool {
        get { state.withLock { $0.hangs } }
        set { state.withLock { $0.hangs = newValue } }
    }
    var hung: Int { state.withLock { $0.hung } }

    var isDown: Bool {
        get { state.withLock { $0.isDown } }
        set { state.withLock { $0.isDown = newValue } }
    }

    func holdUploads(_ holds: (@Sendable (String) -> Bool)?) { state.withLock { $0.holdsUploads = holds } }
    func refuseDownloads(_ refuses: (@Sendable (String) -> Bool)?) { state.withLock { $0.refusesDownloads = refuses } }

    func refuseLists(_ refuses: (@Sendable (String) -> Bool)?) { state.withLock { $0.refusesLists = refuses } }
    func refuseLogins(_ refuses: Bool) { state.withLock { $0.refusesLogins = refuses } }
    var refusedLogins: Int { state.withLock { $0.refusedLogins } }
    func hideFromLists(_ hides: (@Sendable (String) -> Bool)?) { state.withLock { $0.hidesFromLists = hides } }
    /// How long uploads and lists take.
    func slow(uploads: (@Sendable (String) -> Duration)?, lists: Duration) {
        state.withLock { ($0.uploadDelay, $0.listDelay) = (uploads, lists) }
    }
    func refuseChecks(_ refuses: (@Sendable (String) -> Bool)?) { state.withLock { $0.refusesChecks = refuses } }
    func refuseDeletes(_ refuses: Bool) { state.withLock { $0.refusesDeletes = refuses } }

    var uploads: [String] { state.withLock { $0.uploads } }
    var downloads: [String] { state.withLock { $0.downloads } }
    var deletes: [String] { state.withLock { $0.deletes } }
    var lists: [String] { state.withLock { $0.lists } }
    /// The objects that somebody asked this cloud about.
    var verifies: [String] { state.withLock { $0.verifies } }
    /// How often the full connection test ran.
    var connectionTests: Int { state.withLock { $0.connectionTests } }
    /// Runs before each answer to that question.
    func onVerify(_ work: (@Sendable (String) async -> Void)?) { state.withLock { $0.onVerify = work } }
    /// Runs when a file was downloaded and before its reader gets it.
    func onDownload(_ work: (@Sendable (String) async -> Void)?) { state.withLock { $0.onDownload = work } }
    /// Runs when a file was deleted and before the answer comes.
    func onDelete(_ work: (@Sendable (String) async -> Void)?) { state.withLock { $0.onDelete = work } }
    func forgetLog() { state.withLock { ($0.uploads, $0.downloads, $0.deletes, $0.lists, $0.verifies) = ([], [], [], [], []) } }

    func connect() -> any Destination { Connection(cloud: self) }

    private struct Connection: Destination, RootChecking {
        let cloud: TestCloud
        var id: String { cloud.id }
        var inner: LocalFolderDestination { LocalFolderDestination(id: cloud.id, root: cloud.folder) }

        private func answer() throws {
            if cloud.isDown { throw DestinationError.unreachable("no network") }
            try cloud.state.withLock { state in
                guard state.refusesLogins else { return }
                state.refusedLogins += 1
                throw DestinationError.authenticationFailed
            }
        }

        private func hang() async throws {
            guard cloud.hangs else { return }
            cloud.state.withLock { $0.hung += 1 }
            while cloud.hangs { try await Task.sleep(for: .milliseconds(20)) }
        }

        func upload(
            _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
            progress: @escaping @Sendable (TransferProgress) -> Void
        ) async throws {
            try answer()
            if cloud.state.withLock({ $0.holdsUploads })?(r.key) == true { throw DestinationError.unreachable("held") }
            if let delay = cloud.state.withLock({ $0.uploadDelay })?(r.key), delay > .zero { try await Task.sleep(for: delay) }
            let isNew = !FileManager.default.fileExists(atPath: cloud.file(r.key).path)
            try await inner.upload(r, resume: resume, saveResume: saveResume, progress: progress)
            if isNew { cloud.state.withLock { $0.uploads.append(r.key) } }
        }

        func verify(_ r: UploadRequest) async throws -> Bool {
            try answer()
            try await hang()
            cloud.state.withLock { $0.verifies.append(r.key) }
            await cloud.state.withLock { $0.onVerify }?(r.key)
            if cloud.state.withLock({ $0.refusesChecks })?(r.key) == true { throw DestinationError.unreachable("refused") }
            return try await inner.verify(r)
        }

        func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
            try answer()
            if cloud.state.withLock({ $0.refusesDownloads })?(key) == true { throw DestinationError.unreachable("refused") }
            cloud.state.withLock { $0.downloads.append(key) }
            try await inner.download(key: key, to: url, progress: progress)
            await cloud.state.withLock { $0.onDownload }?(key)
        }

        func list(prefix: String) async throws -> [RemoteObject] {
            try answer()
            try await hang()
            if cloud.state.withLock({ $0.refusesLists })?(prefix) == true { throw DestinationError.unreachable("refused") }
            cloud.state.withLock { $0.lists.append(prefix) }
            let (hides, delay) = cloud.state.withLock { ($0.hidesFromLists, $0.listDelay) }
            if delay > .zero { try await Task.sleep(for: delay) }
            return cloud.folderIsMissing ? [] : try await inner.list(prefix: prefix).filter { hides?($0.key) != true }
        }

        func rootExists() async throws -> Bool {
            try answer()
            return !cloud.folderIsMissing && FileManager.default.fileExists(atPath: cloud.folder.path)
        }

        func checkConnection() async throws {
            try answer()
            cloud.state.withLock { $0.connectionTests += 1 }
            try await inner.checkConnection()
        }

        func delete(key: String) async throws {
            try answer()
            if cloud.state.withLock({ $0.refusesDeletes }) { throw DestinationError.unreachable("refused") }
            cloud.state.withLock { $0.deletes.append(key) }
            try await inner.delete(key: key)
            await cloud.state.withLock { $0.onDelete }?(key)
        }
    }
}

/// A clock that starts when the old library was made and then runs like the real one, so nothing in it becomes too old.
/// One that does not run puts everything into the same second.
final class LibraryClock: Sendable {
    private let start = Date()
    private let base: Mutex<Date>
    private let runs: Bool

    init(_ base: Date = Date(timeIntervalSince1970: 1_798_200_000), runs: Bool = true) {  // 2026-12-25 12:00 UTC
        self.base = Mutex(base)
        self.runs = runs
    }

    var now: @Sendable () -> Date {
        { [self] in base.withLock { $0 }.addingTimeInterval(runs ? Date().timeIntervalSince(start) : 0) }
    }
    func advance(days: Double) { base.withLock { $0 += days * 86_400 } }
}

/// One Mac: its own app folder, library folder, keychain, name and hardware.
final class TestMac: @unchecked Sendable {
    let name: String
    let root: URL
    let clouds: TestClouds
    let clock: LibraryClock
    let vault: KeyVault
    var hardware: String
    var config: EngineConfig
    private(set) var engine: Engine?
    /// Changes how the engine sees a cloud (a drive that comes and goes).
    var wrap: @Sendable (any Destination) -> any Destination = { $0 }

    var appSupport: URL { root.appendingPathComponent("AppSupport", isDirectory: true) }
    var library: URL { root.appendingPathComponent("Library", isDirectory: true) }

    init(
        _ test: XCTestCase, clouds: TestClouds, name: String, clock: LibraryClock = LibraryClock(), places: [String] = ["hot", "cold"]
    ) throws {
        self.name = name
        self.clouds = clouds
        self.clock = clock
        hardware = "hardware of \(name)"
        root = clouds.root.appendingPathComponent("\(name)-\(UUID().uuidString.prefix(6))", isDirectory: true)
        let service = "app.roll.keys.recoverytests.\(UUID().uuidString)"
        vault = KeyVault(service: service, useDataProtectionKeychain: false)
        let support = root.appendingPathComponent("AppSupport", isDirectory: true)
        let library = root.appendingPathComponent("Library", isDirectory: true)
        for folder in [support, library] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        config = EngineConfig(
            appSupport: support, libraryRoot: library, recipients: [], destinations: places.map { Self.place(clouds[$0]) })
        test.addTeardownBlock { [self] in
            await self.quit()
            let vault = KeyVault(service: service, useDataProtectionKeychain: false)
            try? vault.delete(account: KeyVault.dailyIdentityAccount)
            try? vault.delete(account: Engine.pendingKeysAccount)
        }
    }

    static func place(_ cloud: TestCloud) -> DestinationSettings {
        // The kinds of the real clouds: a drive has its own words, and no delete lock.
        cloud.id == "cold"
            ? DestinationSettings(id: cloud.id, kind: .s3, path: cloud.folder.path, endpoint: "https://s3.example.test",
                region: "test", bucket: "album", accessKeyID: "key")
            : DestinationSettings(
                id: cloud.id, kind: .sftp, host: "backup.example.test", username: "album", path: cloud.folder.path,
                hostKey: "ssh-ed25519 AAAA")
    }

    /// Starts Album on this Mac, or starts it again: with what the last run left in the app folder.
    @discardableResult
    func open(start: Bool = true, change: (inout EngineTestHooks) -> Void = { _ in }) async throws -> Engine {
        await quit()
        let saved = config.appSupport.appendingPathComponent("config.json")
        if FileManager.default.fileExists(atPath: saved.path) { config = try EngineConfig.load(from: saved) }
        let (name, hardware, clouds) = (name, hardware, clouds)
        var hooks = EngineTestHooks(
            policyFactory: neverPause, idlePoll: .milliseconds(50), tick: .milliseconds(100), keyWorkFactor: 10)
        hooks.mac = MacIdentity(hardware: { hardware }, name: { name })
        hooks.trashItem = { try FileManager.default.removeItem(at: $0) }
        change(&hooks)
        let wrap = self.wrap
        let engine = try Engine(
            config: config, keyVault: vault, destinationFactory: { settings, _ in wrap(clouds[settings.id].connect()) },
            clock: clock.now,
            watchCards: false, testHooks: hooks)
        self.engine = engine
        if start { await engine.start() }
        return engine
    }

    /// This Mac hears again who is active: it forgets what the clouds told it. Album is closed.
    func forgetTheNews() {
        let file = appSupport.appendingPathComponent("engine-state.json")
        guard var state = (try? JSONSerialization.jsonObject(with: Data(contentsOf: file))) as? [String: Any] else { return }
        state["library"] = nil
        try? JSONSerialization.data(withJSONObject: state).write(to: file)
    }

    func quit() async {
        await engine?.stop()
        engine = nil
    }

    // MARK: - Waiting

    func wait(_ what: String, timeout: TimeInterval = 60, file: StaticString = #filePath, line: UInt = #line, _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        var state = ""
        if let engine {
            let jobs = try engine.catalog.allJobs().filter { $0.isOpen }
            state = " \(await engine.status().health) \(jobs.map { "\($0.destinationID) \($0.remoteKey) \($0.status) \($0.lastError ?? "")" })"
                + " items: \(try engine.catalog.recoveryItems().values)"
        }
        XCTFail("timed out waiting for \(what)\(state)", file: file, line: line)
        throw TimedOut()
    }

    struct TimedOut: Error {}

    /// Waits until this Mac has nothing left to upload, to bring back or to check, and the clouds know which Mac is active.
    func settle(file: StaticString = #filePath, line: UInt = #line) async throws {
        try await wait("\(name) to finish", file: file, line: line) {
            guard let engine else { return true }
            // What makes new uploads is asked first, then whether any are left.
            if await engine.isActiveMac, let row = try engine.catalog.libraryRow(), row.isLoaded,
               await engine.currentDailyRecipient() != nil {
                guard !row.mustClaim, row.claimName == nil, clouds.all.contains(where: { !$0.names("library/").isEmpty }) else {
                    return false
                }
                // A recovered library makes its first catalog copy as soon as its information is in a cloud.
                if row.recoveredAt != nil, try !engine.catalog.allJobs().contains(where: { $0.role == .snapshot }) { return false }
            }
            guard await !engine.isRecovering else { return false }
            return await engine.status().pendingUploads == 0
        }
    }

    func savedConfig() throws -> EngineConfig { try EngineConfig.load(from: config.appSupport.appendingPathComponent("config.json")) }

    // MARK: - Work

    /// Imports files that are dropped on the window.
    func add(_ files: [URL]) async throws {
        let engine = try XCTUnwrap(engine)
        _ = try await engine.startFileImport(urls: files)
        await engine.waitForImport()
    }

    func id(_ name: String) throws -> Int64 { try XCTUnwrap(try asset(name).id) }

    func asset(_ name: String) throws -> Asset {
        try XCTUnwrap(try XCTUnwrap(engine).catalog.allAssets().first { $0.originalName == name }, name)
    }

    func names() throws -> [String] { try XCTUnwrap(engine).catalog.search(SearchQuery()).map(\.originalName).sorted() }
}

// MARK: - The library of Album 2

/// The library in `Tests/OldCatalogs/m5-library` on a Mac of its own, with its clouds.
struct OldLibrary {
    struct Keys: Codable {
        var passphrase: String
        var daily: String
        var recovery: String
    }

    static let source = Fixtures.directory.deletingLastPathComponent().appendingPathComponent("OldCatalogs/m5-library", isDirectory: true)
    /// What the grid shows of it.
    static let names = ["CLIP0001.MP4", "P1010 AI 1.jpg", "P1010.JPG", "P1011.JPG", "P1012.JPG", "P1015.JPG", "P1016.JPG", "P1017.JPG"]

    let clouds: TestClouds
    let mac: TestMac
    let keys: Keys

    var daily: AgeIdentity { get throws { try AgeIdentity(bech32: keys.daily) } }
    var passphrase: RecoveryKey { .passphrase(keys.passphrase) }
    var paperKey: RecoveryKey { .paperKey(keys.recovery) }

    init(_ test: XCTestCase, clock: LibraryClock = LibraryClock()) throws {
        let files = FileManager.default
        clouds = try TestClouds(test)
        for cloud in clouds.all {
            try files.removeItem(at: cloud.folder)
            try files.copyItem(at: Self.source.appendingPathComponent(cloud.id), to: cloud.folder)
        }
        keys = try JSONDecoder().decode(Keys.self, from: Data(contentsOf: Self.source.appendingPathComponent("test-keys.json")))
        mac = try TestMac(test, clouds: clouds, name: "Old Mac", clock: clock)
        try files.removeItem(at: mac.library)
        try files.copyItem(at: Self.source.appendingPathComponent("Library"), to: mac.library)
        for name in ["catalog.sqlite", "engine-state.json", "daily-identity.age"] {
            try files.copyItem(at: Self.source.appendingPathComponent(name), to: mac.appSupport.appendingPathComponent(name))
        }
        let queue = try DatabaseQueue(path: mac.appSupport.appendingPathComponent("catalog.sqlite").path)
        let root = mac.root.path
        try queue.write { db in
            try db.execute(sql: "UPDATE asset SET localPath = replace(localPath, '/OLDROOT', ?)", arguments: [root])
            try db.execute(sql: "UPDATE uploadJob SET localFile = replace(localFile, '/OLDROOT', ?)", arguments: [root])
        }
        try queue.close()
        let daily = try AgeIdentity(bech32: keys.daily)
        mac.config.recipients = [daily.recipient.bech32, try AgeIdentity(bech32: keys.recovery).recipient.bech32]
        try mac.config.save(to: mac.config.configURL)
        try mac.vault.storeDailyIdentity(daily)
    }

    /// Runs the update: the clouds then have the new objects, and Album is closed again. With `copies`, there is also a
    /// catalog copy that this version made.
    func update(copies: Bool = true) async throws {
        try await mac.open()
        try await mac.settle()
        try await mac.wait("the new key object") { clouds.all.allSatisfy { !$0.names(KeyObjects.paperPrefix).isEmpty } }
        if copies { try await copyCatalog() }
        await mac.quit()
    }

    /// A photo in the catalog of the old Mac, while Album is closed there.
    func asset(_ name: String) throws -> Asset {
        try XCTUnwrap(try Catalog.openReadOnly(path: mac.config.catalogURL).allAssets().first { $0.originalName == name }, name)
    }

    /// Makes a catalog copy and waits until it is in both clouds.
    func copyCatalog() async throws { try await mac.copyCatalog() }

    /// A changed copy of the newest catalog copy, in both clouds under a later name.
    func addCopy(from source: String? = nil, minutesLater: Double, _ change: (DatabaseQueue) throws -> Void) throws -> String {
        let newest = try XCTUnwrap(source ?? clouds.hot.names("catalog/").last)
        let date = try XCTUnwrap(RemoteKeys.snapshotDate(newest)).addingTimeInterval(minutesLater * 60)
        let plain = clouds.root.appendingPathComponent("\(UUID().uuidString).sqlite")
        try Age.decrypt(Data(contentsOf: clouds.hot.file(newest)), identities: [daily]).write(to: plain)
        let queue = try DatabaseQueue(path: plain.path)
        try change(queue)
        try queue.close()
        let name = RemoteKeys.snapshot(at: date)
        let data = try Age.encrypt(Data(contentsOf: plain), recipients: [daily.recipient])
        for cloud in clouds.all { try data.write(to: cloud.file(name)) }
        return name
    }

    /// A new Mac that is connected to the clouds.
    func newMac(_ test: XCTestCase, name: String = "New Mac", places: [String] = ["hot", "cold"]) throws -> TestMac {
        try TestMac(test, clouds: clouds, name: name, clock: mac.clock, places: places)
    }
}

extension TestMac {
    func copyCatalog() async throws {
        let engine = try XCTUnwrap(engine)
        try await engine.runCatalogBackup()
        try await settle()
    }

    /// Finds the library with `key` and brings back the suggested copy, or the one that `choose` returns.
    func recover(_ key: RecoveryKey, choose: (FoundLibrary) -> LibraryCopy? = { $0.copies.first }) async throws {
        let engine = try XCTUnwrap(engine)
        let found = try await engine.findLibrary(key: key)
        let copy = try XCTUnwrap(choose(found))
        try await engine.recoverLibrary(foundID: found.id, copyID: copy.id)
    }
}

// MARK: - What a library says

/// Everything in a catalog that a user would miss, without paths, upload states and row ids: a recovery must bring back exactly this.
enum LibraryContent {
    static func of(_ catalog: Catalog) throws -> [String: [String]] { try of(catalog.database) }

    static func of(_ database: any DatabaseReader) throws -> [String: [String]] {
        /// The photo of a row, by what identifies it.
        func photo(_ id: String) -> String {
            "COALESCE((SELECT originalName || '#' || substr(contentHash, 1, 8) FROM asset WHERE id = \(id)), '-')"
        }
        let person = "COALESCE((SELECT COALESCE(p.name, 'no name') || p.hidden || quote(p.createdAt) FROM person p WHERE p.id = "
        func line(_ columns: [String]) -> String { columns.joined(separator: " || '|' || ") }
        let columns = [
            "contentHash", "originalName", "kind", "captureDate", "timeZoneOffsetSeconds", "byteSize", "pixelWidth", "pixelHeight",
            "durationSeconds", "cameraModel", "cameraSerial", "lensModel", "focalLength", "aperture", "shutterSeconds", "iso", "remoteID",
            "importedAt", "purgedAt", "facesScannedAt", "isFavourite", "aiPrompt", "deletedAt IS NOT NULL",
        ]
        let queries = [
            "photos": "SELECT \(line(columns.map { "quote(\($0))" } + [photo("aiSourceID")])) FROM asset",
            "edits": "SELECT \(line([photo("assetID"), "recipe", "updatedAt"])) FROM edit",
            "collections": """
                SELECT \(line(["c.name", photo("link.assetID")])) FROM collection c
                LEFT JOIN assetCollection link ON link.collectionID = c.id
                """,
            "people": """
                SELECT \(line(["COALESCE(name, '')", "hidden", "createdAt", "COALESCE((SELECT quote(embedding) FROM face WHERE id = coverFaceID), '')"]))
                FROM person
                """,
            "faces": """
                SELECT \(line([photo("assetID"), "\(person)personID), '')", "x", "y", "w", "h", "quality", "quote(embedding)", "captureDate"]))
                FROM face
                """,
            "photosOfPeople": "SELECT \(line([photo("assetID"), "\(person)personID), '')"])) FROM assetPerson",
            "subjects": "SELECT \(line([photo("assetID"), "label", "confidence"])) FROM assetSubject",
            "cardFiles": "SELECT \(line(["cameraSerial", "quickKey", "relativePath", "COALESCE(contentHash, '')", photo("assetID"), "firstSeenAt"])) FROM cardFile",
            "removals": "SELECT \(line([photo("assetID"), "destinationID", "remoteKey", "status"])) FROM remoteDeletion",
        ]
        return try database.read { db in
            try queries.mapValues { try String.fetchAll(db, sql: $0).sorted() }
        }
    }
}

func assertSame(
    _ content: [String: [String]], _ wanted: [String: [String]], file: StaticString = #filePath, line: UInt = #line
) {
    XCTAssertEqual(content.keys.sorted(), wanted.keys.sorted(), file: file, line: line)
    for (table, lines) in wanted { XCTAssertEqual(content[table], lines, table, file: file, line: line) }
}

// MARK: - Pictures

enum TestPictures {
    /// A small JPEG with its own content for each `seed`, taken on a day in June 2025.
    static func jpeg(seed: Int, day: Int = 20) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 240, height: 160, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: Double(seed % 5) / 5, green: Double(seed % 3) / 3, blue: Double(seed % 7) / 7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 240, height: 160))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 10 + seed % 150, y: 20, width: 40, height: 60))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        let date = String(format: "2025:06:%02d 10:20:30", day)
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: date, kCGImagePropertyExifOffsetTimeOriginal: "+01:00"],
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// Writes new photos into a folder, ready to be dropped on the window.
    static func files(_ names: [String], seed: Int = 200, in folder: URL) throws -> [URL] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try names.enumerated().map { index, name in
            let file = folder.appendingPathComponent(name)
            try jpeg(seed: seed + index).write(to: file)
            return file
        }
    }
}
