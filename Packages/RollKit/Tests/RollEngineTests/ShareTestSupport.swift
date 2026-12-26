import CoreGraphics
import Foundation
import ImageIO
import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollShare
import RollSync
import Synchronization
import UniformTypeIdentifiers
import XCTest

/// A public storage in memory. It outlives an engine, like a real one, and remembers every byte it was ever given.
final class MemoryShareStore: ShareStore {
    struct Object: Equatable {
        var data: Data
        var contentType: String
        var cacheControl: String
    }

    enum Call: Equatable {
        case put(String), list, delete(String)
    }

    private struct State {
        var objects: [String: Object] = [:]
        var calls: [Call] = []
        var everything: [(key: String, data: Data)] = []
        var error: (any Error)?
        var deleteError: (any Error)?
        var listError: (any Error)?
        var emptyLists = 0
        var keepsFiles = false
        /// nil: the bucket keeps no versions.
        var versions: [String]?
    }

    private let state = Mutex(State())
    /// Runs before an object is stored.
    private let gate = Mutex<(@Sendable (String) async throws -> Void)?>(nil)

    var objects: [String: Object] { state.withLock { $0.objects } }
    var keys: Set<String> { Set(objects.keys) }
    var calls: [Call] { state.withLock { $0.calls } }
    var puts: [String] { calls.compactMap { if case .put(let key) = $0 { key } else { nil } } }
    /// Every body that ever arrived, also of deleted objects.
    var everything: [(key: String, data: Data)] { state.withLock { $0.everything } }

    func forgetCalls() { state.withLock { $0.calls = [] } }
    func fail(_ error: (any Error)?) { state.withLock { $0.error = error } }
    func failDeletes(_ error: (any Error)?) { state.withLock { $0.deleteError = error } }
    func failLists(_ error: (any Error)?) { state.withLock { $0.listError = error } }
    /// The next `count` lists say that there is nothing.
    func answerEmptyLists(_ count: Int) { state.withLock { $0.emptyLists = count } }
    /// A delete answers "done" and does nothing.
    func keepFiles(_ keeps: Bool) { state.withLock { $0.keepsFiles = keeps } }
    /// A bucket with versioning, and a key that may delete by name only: a delete hides the file, and its version stays.
    func keepVersions(_ keeps: Bool) { state.withLock { $0.versions = keeps ? [] : nil } }
    func beforePut(_ body: (@Sendable (String) async throws -> Void)?) { gate.withLock { $0 = body } }
    func lose(_ key: String) { state.withLock { $0.objects[key] = nil } }
    func add(_ key: String) {
        state.withLock { $0.objects[key] = Object(data: Data("x".utf8), contentType: "text/plain", cacheControl: "") }
    }

    private func check() throws { if let error = state.withLock({ $0.error }) { throw error } }

    func put(_ upload: ShareUpload) async throws {
        try check()
        let data = switch upload.body {
        case .data(let data): data
        case .file(let url): try Data(contentsOf: url)
        }
        // The storage can have it even when the answer never comes.
        state.withLock {
            $0.everything.append((upload.key, data))
            $0.calls.append(.put(upload.key))
        }
        if let gate = gate.withLock({ $0 }) { try await gate(upload.key) }
        state.withLock {
            $0.objects[upload.key] = Object(data: data, contentType: upload.contentType, cacheControl: upload.cacheControl)
        }
    }

    func list(prefix: String) async throws -> [ShareStoredItem] {
        try check()
        if let error = state.withLock({ $0.listError }) { throw error }
        return state.withLock { state in
            state.calls.append(.list)
            if state.emptyLists > 0 {
                state.emptyLists -= 1
                return []
            }
            return state.objects.keys.filter { $0.hasPrefix(prefix) }.sorted().map { ShareStoredItem(key: $0) }
                + (state.versions ?? []).filter { $0.hasPrefix(prefix) }.map { ShareStoredItem(key: $0, versionID: "v1", isOld: true) }
        }
    }

    func delete(_ items: [ShareStoredItem]) async throws {
        guard !items.isEmpty else { return }
        try check()
        if let error = state.withLock({ $0.deleteError }) { throw error }
        try state.withLock { state in
            for item in items {
                if item.versionID != nil { throw DestinationError.authenticationFailed }
                if state.versions != nil, state.objects[item.key] != nil { state.versions?.append(item.key) }
                state.calls.append(.delete(item.key))
                if !state.keepsFiles { state.objects[item.key] = nil }
            }
        }
    }

    func hasObjects(outside prefix: String) async throws -> Bool {
        try check()
        return state.withLock { $0.objects.keys.contains { !$0.hasPrefix(prefix) } }
    }
}

/// The bucket as a visitor sees it; each mistake is one switch.
struct ShareVisitor: Sendable {
    var store: MemoryShareStore
    var status = 200
    var type: String? = "text/html; charset=utf-8"
    /// The user's own address, when there is one. `status` and the other mistakes are about it, not about the bucket.
    var address: String?
    var isListed = false
    var isListedOnlyAtTheEndpoint = false
    /// What a list request at this host gets, instead of an answer about the bucket.
    var listStatus: (@Sendable (String) throws -> Int?)?
    var leadsAway = false
    var body: Data?
    /// Something on the way adds this to every page.
    var added = Data()
    var cached = false
    /// The address of the bucket itself shows the files.
    var isPublic = true
    var error: URLError?
    /// What the storage says about a file that is not there. Without the right to list, that is "forbidden".
    var missing = 403
    let seen = Seen()

    final class Seen: Sendable { let page = Mutex<Data?>(nil) }

    func read(_ url: URL) throws -> SharePublicAnswer {
        if let error { throw error }
        if url.query()?.contains("list-type") == true {
            if let status = try listStatus?(url.host() ?? "") { return .init(status: status, contentType: nil, body: Data()) }
            let listed = isListed || (isListedOnlyAtTheEndpoint && url.host() == "s3.example.test")
            return .init(status: listed ? 200 : 403, contentType: "application/xml", body: Data((listed ? "<ListBucketResult>" : "<Error>").utf8))
        }
        if url.path() == "/" { return .init(status: 403, contentType: nil, body: Data()) }
        let object = store.objects[String(url.path().dropFirst())]
        if let address, !url.absoluteString.hasPrefix(address), let object {
            return .init(status: isPublic ? 200 : 403, contentType: object.contentType, body: object.data)
        }
        if let object { seen.page.withLock { $0 = object.data } }
        guard let data = object?.data ?? (cached ? seen.page.withLock { $0 } : nil)
        else { return .init(status: missing, contentType: nil, body: Data()) }
        return .init(status: status, contentType: type, body: body ?? data + added, leadsAway: leadsAway)
    }
}

/// A share as a visitor with the link sees it.
struct OpenedShare {
    var list: ShareManifest
    var secret: ShareSecret
    var folder: String
    var store: MemoryShareStore

    func file(_ id: String?) throws -> Data {
        let id = try XCTUnwrap(id)
        let object = try XCTUnwrap(store.objects[folder + "files/\(id)"], "the list names a file that is not there")
        return try ShareCipher.decrypt(data: object.data, fileID: id, secret: secret)
    }
}

extension ShareTestHooks {
    /// A storage in memory, short waits, and no encoder.
    init(quickWith store: MemoryShareStore) {
        self.init()
        self.store = { _, _ in store }
        idle = .milliseconds(20)
        settle = .milliseconds(5)
        retryDelay = { _ in .milliseconds(100) }
        watch = .milliseconds(20)
        patience = .milliseconds(100)
        // Only the tests about it wait for a copy of the library data.
        snapshotDelay = .seconds(600)
        read = { try ShareVisitor(store: store).read($0) }
        makeVideo = { original, copy in try FileManager.default.copyItem(at: original, to: copy) }
        // Whatever the state of the Mac that runs the tests.
        mayEncode = { true }
    }
}

/// An engine with an album, a storage for sharing in memory, and its own keychain service.
final class ShareHarness: @unchecked Sendable {
    let base: EngineHarness
    let store = MemoryShareStore()
    let vault: KeyVault
    let settings = ShareStorageSettings(
        endpoint: "https://s3.example.test", region: "r1", bucket: "album-shares", accessKeyID: "SHAREKEY", isTested: true)
    var hooks = ShareTestHooks()
    var engine: Engine!
    private let mayChange = Mutex(true)

    /// `withBackups` false: there is no backup place, so nothing but the test itself decides when a link goes up.
    init(_ test: XCTestCase, withBackups: Bool = false) throws {
        base = try EngineHarness(test)
        let vault = KeyVault(service: "app.roll.keys.sharetests.\(UUID().uuidString)", useDataProtectionKeychain: false)
        self.vault = vault
        try vault.storeSecret("share-secret-key", account: Engine.shareSecretAccount)
        test.addTeardownBlock { try? vault.delete(account: Engine.shareSecretAccount) }
        if !withBackups { base.config.destinations = [] }
        base.config.shareStorage = settings
        hooks = ShareTestHooks(quickWith: store)
        hooks.mayChange = { [weak self] in self?.mayChange.withLock { $0 } ?? true }
    }

    func setActive(_ active: Bool) { mayChange.withLock { $0 = active } }

    @discardableResult
    func start() throws -> Engine {
        engine = try base.makeEngine(keyVault: vault, destination: { settings, _ -> any Destination in
            // No test here talks to an S3 backup.
            guard let path = settings.path else { return StalledDestination(id: settings.id) }
            return LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: path))
        }, sharing: hooks)
        return engine
    }

    /// The engine stops, as when the Mac shuts down, and another one opens the same library.
    func restart() async throws {
        await engine.stop()
        engine = nil
        if FileManager.default.fileExists(atPath: base.config.configURL.path) {
            base.config = try EngineConfig.load(from: base.config.configURL)
        }
        try start()
    }

    // MARK: Photos

    /// Adds a file to the library and to an album.
    @discardableResult
    func add(
        _ name: String, _ data: Data, kind: MediaKind = .photo, to album: String? = "Rome", size: CGSize = .init(width: 300, height: 200)
    ) throws -> Int64 {
        let url = base.library.appendingPathComponent("\(UUID().uuidString)-\(name)")
        try data.write(to: url)
        let count = try engine.catalog.allAssetCount()
        let asset = Asset(
            contentHash: sha256Hex(data), originalName: name, kind: kind,
            captureDate: Date(timeIntervalSince1970: 1_790_000_000 + Double(count) * 60), timeZoneOffsetSeconds: 7200,
            byteSize: Int64(data.count), pixelWidth: Int(size.width), pixelHeight: Int(size.height),
            durationSeconds: kind == .video ? 1 : nil, remoteID: UUID().uuidString.lowercased(), localPath: url.path)
        return try XCTUnwrap(engine.catalog.insertAsset(asset, subjects: [], collections: album.map { [$0] } ?? []).id)
    }

    /// A photo with a place in it. Each `shade` is another picture.
    static func jpeg(shade: Double, width: Int = 300, height: Int = 200) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: shade, green: 0.4, blue: 0.6, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(red: 0.9, green: shade, blue: 0.2, alpha: 1)
        context.fill(CGRect(x: width / 4, y: height / 4, width: width / 3, height: height / 3))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), [
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 41.9, kCGImagePropertyGPSLatitudeRef: "N",
                kCGImagePropertyGPSLongitude: 12.5, kCGImagePropertyGPSLongitudeRef: "E",
            ],
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    static func properties(_ image: Data) throws -> [CFString: Any] {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(image as CFData, nil))
        return try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
    }

    // MARK: Links

    func share(_ album: String = "Rome", password: String? = nil, allowsRAW: Bool = true) async throws -> ShareSummary {
        let share = try await engine.createShare(collection: album, password: password, allowsRAW: allowsRAW)
        try await waitUntilReady(share.id)
        return try await summary(share.id)
    }

    func summary(_ id: String) async throws -> ShareSummary {
        let shares = try await engine.shares()
        return try XCTUnwrap(shares.first { $0.id == id })
    }

    func waitUntilReady(_ id: String) async throws {
        try await base.wait(timeout: 30, "the link") {
            let shares = try await engine.shares()
            return shares.first { $0.id == id }?.state == .ready
        }
    }

    func waitUntilGone(_ id: String) async throws {
        try await base.wait(timeout: 30, "the end of the link") { try await !engine.shares().contains { $0.id == id } }
    }

    func waitForProblem(_ id: String, _ problem: String) async throws {
        try await base.wait(timeout: 30, "the problem \(problem)") {
            let share = try await engine.shares().first { $0.id == id }
            return share?.problem == problem || share?.state == .failed(problem)
        }
    }

    /// Reads the share only with what the link holds, as the page does.
    func open(_ url: URL, password: String? = nil) throws -> OpenedShare {
        let folder = "s/\(url.pathComponents[url.pathComponents.count - 2])/"
        let open = try JSONDecoder().decode(ShareOpenFile.self, from: XCTUnwrap(store.objects[folder + "share.json"]?.data))
        var key = try XCTUnwrap(url.fragment).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        key += String(repeating: "=", count: (4 - key.count % 4) % 4)
        let secret = try ShareSecret(linkKey: XCTUnwrap(Data(base64Encoded: key)), salt: open.salt, password: password)
        let list = try ShareManifest(stored: XCTUnwrap(store.objects[folder + "list"]?.data), secret: secret)
        return OpenedShare(list: list, secret: secret, folder: folder, store: store)
    }
}

private extension Catalog {
    func allAssetCount() throws -> Int { try database.read { try Asset.fetchCount($0) } }
}

/// Stops whoever waits until it opens.
final class Gate: Sendable {
    private let state = Mutex<(isOpen: Bool, reached: Int)>((false, 0))
    var reached: Int { state.withLock { $0.reached } }
    func open() { state.withLock { $0.isOpen = true } }
    /// Throws when the waiting task is cancelled.
    func wait() async throws {
        state.withLock { $0.reached += 1 }
        while !state.withLock({ $0.isOpen }) { try await Task.sleep(for: .milliseconds(5)) }
    }
    /// Work that does not hear a cancellation.
    func waitInAnyCase() async { await Task.detached { try? await self.wait() }.value }
}

final class LockedList<Element: Sendable>: Sendable {
    private let state = Mutex<[Element]>([])
    var values: [Element] { state.withLock { $0 } }
    func append(_ element: Element) { state.withLock { $0.append(element) } }
}
