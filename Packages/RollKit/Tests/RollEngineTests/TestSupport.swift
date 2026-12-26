import CryptoKit
import Foundation
import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import XCTest

enum Fixtures {
    static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures", isDirectory: true)

    static var rw2: URL { directory.appendingPathComponent("P1055415.RW2") }

    /// Returns the fixture URL, or skips the test when the fixture is absent.
    static func require(_ url: URL) throws -> URL {
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: url.path),
            "Fixture \(url.lastPathComponent) is missing; run scripts/fetch-fixtures.sh")
        return url
    }
}

func sha256Hex(of url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    while let block = try handle.read(upToCount: 4 << 20), !block.isEmpty {
        hasher.update(data: block)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// Every regular file under `root`, as paths relative to `root`, sorted.
func regularFiles(under root: URL) -> [String] {
    guard let enumerator = FileManager.default.enumerator(atPath: root.path) else { return [] }
    var result: [String] = []
    while let relative = enumerator.nextObject() as? String {
        if enumerator.fileAttributes?[.type] as? FileAttributeType == .typeRegular {
            result.append(relative)
        }
    }
    return result.sorted()
}

/// Policy probes that never pause.
let neverPause: @Sendable (@escaping @Sendable () -> Bool) -> PowerNetworkPolicy = { keys in
    PowerNetworkPolicy(
        keysPresent: keys,
        network: { .satisfied(expensive: false, constrained: false) },
        battery: { BatteryState(onBattery: false, level: 1) })
}

/// The keychain of a test that saves no key. Its name is new in each run, so nothing of another run is in it: macOS asks the user
/// before it gives a key that another build of the tests saved, and the test waits for the answer.
let emptyVault = KeyVault(service: emptyVaultService, useDataProtectionKeychain: false)
private let emptyVaultService = "app.roll.keys.enginetests.\(UUID().uuidString)"

/// A temporary app-support folder, library, two local destinations (`hot`, `cold`) and card folders.
final class EngineHarness: @unchecked Sendable {
    let root: URL
    let appSupport: URL
    let library: URL
    let hot: URL
    let cold: URL
    let daily = AgeIdentity.generate()
    let recovery = AgeIdentity.generate()
    var config: EngineConfig
    private var engines: [Engine] = []

    init(_ testCase: XCTestCase, withKeys: Bool = true) throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RollEngineTests-\(UUID().uuidString)", isDirectory: true)
        appSupport = root.appendingPathComponent("AppSupport", isDirectory: true)
        library = root.appendingPathComponent("Library", isDirectory: true)
        hot = root.appendingPathComponent("hot", isDirectory: true)
        cold = root.appendingPathComponent("cold", isDirectory: true)
        for url in [appSupport, library, hot, cold] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        config = EngineConfig(
            appSupport: appSupport,
            libraryRoot: library,
            recipients: withKeys ? [daily.recipient.bech32, recovery.recipient.bech32] : [],
            destinations: [
                DestinationSettings(id: "hot", kind: .local, path: hot.path),
                // Plays a bucket with Object Lock.
                DestinationSettings(id: "cold", kind: .local, path: cold.path, deleteLock: true),
            ])
        let root = self.root
        testCase.addTeardownBlock { [self] in
            for engine in self.engines { await engine.stop() }
            DeleteTests.deleteKeychainItems(service: emptyVaultService)
            try? FileManager.default.removeItem(at: root)
        }
    }

    var staging: URL { appSupport.appendingPathComponent("staging", isDirectory: true) }

    /// A card folder with copies of the RW2 fixture as `DCIM/100_PANA/<name>`.
    func makeCard(_ label: String = "card", names: [String]) throws -> MountedVolume {
        let rw2 = try Fixtures.require(Fixtures.rw2)
        let card = root.appendingPathComponent(label, isDirectory: true)
        let dir = card.appendingPathComponent("DCIM/100_PANA", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in names {
            try FileManager.default.copyItem(at: rw2, to: dir.appendingPathComponent(name))
        }
        return MountedVolume(url: card, name: "LUMIX", volumeUUID: nil, isRemovable: true)
    }

    /// A keychain service of its own for a test that saves keys or a password. The teardown removes exactly its items.
    func ownVault(_ testCase: XCTestCase) -> KeyVault {
        let vault = KeyVault(service: "app.roll.keys.enginetests.\(UUID().uuidString)", useDataProtectionKeychain: false)
        testCase.addTeardownBlock {
            for account in [
                KeyVault.dailyIdentityAccount, Engine.pendingKeysAccount, Engine.secretAccount("hot"), Engine.secretAccount("cold"),
            ] { try? vault.delete(account: account) }
        }
        return vault
    }

    func makeEngine(
        keyVault: KeyVault = emptyVault,
        destination: (@Sendable (DestinationSettings, String?) -> any Destination)? = nil,
        clock: @escaping @Sendable () -> Date = Date.init,
        copySinkFactory: (@Sendable (FileHandle) -> any RollIngest.FileSink)? = nil,
        watchdog: WatchdogTimings = .standard,
        keyWorkFactor: Int = 18,
        beforeEncrypt: (@Sendable (URL) -> Void)? = nil,
        sharing: ShareTestHooks = ShareTestHooks(),
        start: Bool = true, change: (inout EngineTestHooks) -> Void = { _ in }
    ) throws -> Engine {
        let factory = destination ?? { settings, _ in
            LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!))
        }
        var hooks = EngineTestHooks(
            copySinkFactory: copySinkFactory, policyFactory: neverPause, watchdog: watchdog,
            idlePoll: .milliseconds(100), keyWorkFactor: keyWorkFactor, beforeEncrypt: beforeEncrypt)
        hooks.sharing = sharing
        change(&hooks)
        let engine = try Engine(
            config: config, keyVault: keyVault, destinationFactory: factory, clock: clock, watchCards: false,
            testHooks: hooks)
        engines.append(engine)
        if start { Task { await engine.start() } }
        return engine
    }

    /// Mounts the card, keeps every item (or the ones `keep` returns true for) and waits for the import.
    @discardableResult
    func importCard(
        _ volume: MountedVolume, into engine: Engine,
        keep: (ReviewItem) -> Bool = { _ in true }, collections: [String] = []
    ) async throws -> String {
        await engine.handleMountedForTesting(volume)
        let cards = await engine.cards()
        let card = try XCTUnwrap(cards.first { $0.volumeName == volume.name && $0.id.contains(volume.url.lastPathComponent) })
        let items = try await engine.reviewItems(cardID: card.id)
        let decisions = items.map { ReviewDecision(itemID: $0.id, keep: keep($0), collections: collections) }
        try await engine.startImport(cardID: card.id, decisions: decisions)
        await engine.waitForImport()
        return card.id
    }

    /// Waits until no upload is pending.
    func drain(_ engine: Engine, timeout: TimeInterval = 120) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await engine.status().pendingUploads == 0 { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        let pending = try engine.catalog.allJobs().filter { $0.status != .verified }
        XCTFail("uploads still pending after \(timeout) s: \(pending.map { "\($0.destinationID) \($0.remoteKey) \($0.status) \($0.lastError ?? "")" })")
    }

    /// Waits until the copies of purged files are gone from cloud copy 1.
    func waitForRemoval(_ engine: Engine) async throws {
        try await wait(timeout: 60, "the removal from cloud copy 1") {
            try engine.catalog.pendingRemoteDeletions(destinationIDs: ["hot"]).isEmpty
        }
    }

    /// Waits until `condition` holds.
    func wait(timeout: TimeInterval = 60, _ what: String, _ condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("timed out waiting for \(what)")
    }

    /// Decrypts an age file with the `age` CLI, or returns nil when it is not installed.
    func ageCLIDecrypt(_ file: URL, identity: AgeIdentity) throws -> URL? {
        let candidates = ["/opt/homebrew/bin/age", "/usr/local/bin/age"]
        guard let age = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        let identityFile = root.appendingPathComponent("id-\(UUID().uuidString).txt")
        try Data((identity.bech32 + "\n").utf8).write(to: identityFile)
        defer { try? FileManager.default.removeItem(at: identityFile) }
        let output = root.appendingPathComponent("cli-\(UUID().uuidString).out")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: age)
        process.arguments = ["-d", "-i", identityFile.path, "-o", output.path, file.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "age -d failed")
        return output
    }
}

/// A sink that fails every write with `ENOSPC`, like a full disk.
struct DiskFullSink: RollIngest.FileSink {
    func write(_ data: UnsafeRawBufferPointer) throws {
        throw POSIXError(.ENOSPC)
    }
}

/// A destination whose calls never return until cancelled, and never report progress.
final class StalledDestination: Destination {
    let id: String
    init(id: String) { self.id = id }

    func upload(
        _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        try await Task.sleep(for: .seconds(3600))
    }

    func verify(_ r: UploadRequest) async throws -> Bool {
        try await Task.sleep(for: .seconds(3600))
        return false
    }

    func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
        try await Task.sleep(for: .seconds(3600))
    }

    func list(prefix: String) async throws -> [RemoteObject] { [] }
    func checkConnection() async throws { try await Task.sleep(for: .seconds(3600)) }
}

extension EngineHarness {
    /// The original is only in the clouds from now on, as after a removal by the space rule.
    func takeAwayOriginal(_ asset: Asset, _ engine: Engine) throws {
        let id = try XCTUnwrap(asset.id)
        XCTAssertTrue(try engine.catalog.isFullyBackedUp(assetID: id, destinationIDs: ["hot", "cold"]))
        try engine.catalog.markLocal(assetID: id, path: nil, verified: false)
        try FileManager.default.removeItem(atPath: try XCTUnwrap(asset.localPath))
    }
}
