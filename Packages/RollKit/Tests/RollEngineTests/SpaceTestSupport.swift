import Foundation
import GRDB
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import Synchronization
import XCTest

/// Stands in for the encoders: a "copy" is a short text with the content hash. No test here encodes a picture or a video.
final class StandInCopies: Sendable {
    private struct State {
        var made: [String] = []
        /// By content hash. A file on its way back from a cloud has another name.
        var names: [String: String] = [:]
        var failures: [String: any Error & Sendable] = [:]
        var size = 0
        var running = 0
        var mostAtOnce = 0
        var videoTime: Duration = .zero
        var startedVideos = 0
        var endedVideos = 0
        /// Originals whose encode does not come to an end by itself.
        var endless: Set<String> = []
        /// The originals that an encode was started for, in order.
        var started: [String] = []
        /// Another video is encoded now (one of a shared album): the next one waits for its turn.
        var isTurnTaken = false
        var waitingForTurn = 0
    }

    private let state = Mutex(State())

    /// The names of the originals that a copy was made from, in order.
    var made: [String] { state.withLock { $0.made } }
    var mostAtOnce: Int { state.withLock { $0.mostAtOnce } }
    var startedVideos: Int { state.withLock { $0.startedVideos } }
    /// Video encodes that came to their end, also after a cancellation.
    var endedVideos: Int { state.withLock { $0.endedVideos } }
    func know(_ name: String, hash: String) { state.withLock { $0.names[hash] = name } }
    var started: [String] { state.withLock { $0.started } }
    func forget() { state.withLock { ($0.made, $0.started) = ([], []) } }
    func setTurnTaken(_ isTaken: Bool) { state.withLock { $0.isTurnTaken = isTaken } }
    var waitingForTurn: Int { state.withLock { $0.waitingForTurn } }
    func setEndless(_ names: Set<String>) { state.withLock { $0.endless = names } }
    private func isEndless(_ original: URL, _ hash: String) -> Bool {
        state.withLock { state in
            let name = state.names[hash] ?? original.lastPathComponent
            state.started.append(name)
            return state.endless.contains(name)
        }
    }
    func fail(_ name: String, with error: (any Error & Sendable)?) { state.withLock { $0.failures[name] = error } }
    /// From now on copies have this many bytes.
    func setSize(_ bytes: Int) { state.withLock { $0.size = bytes } }
    func setVideoTime(_ time: Duration) { state.withLock { $0.videoTime = time } }

    static func text(_ hash: String) -> String { "small copy of \(hash)" }

    private func make(_ original: URL, _ hash: String, _ copy: URL) throws {
        let (failure, size) = state.withLock { state in
            let name = state.names[hash] ?? original.lastPathComponent
            state.made.append(name)
            state.running += 1
            state.mostAtOnce = max(state.mostAtOnce, state.running)
            return (state.failures[name], state.size)
        }
        defer { state.withLock { $0.running -= 1 } }
        if let failure { throw failure }
        guard try sha256Hex(of: original) == hash else { throw OriginalDamagedError(path: original.path) }
        try (Data(Self.text(hash).utf8) + Data(repeating: 32, count: size)).write(to: copy, options: .atomic)
    }

    static func isCopy(_ url: URL, _ hash: String) -> Bool {
        (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self).hasPrefix(text(hash)) } ?? false
    }

    var maker: CopyMaker {
        CopyMaker(
            makePhoto: { [self] in
                if isEndless($0, $1) {
                    while true {
                        try Task.checkCancellation()
                        Thread.sleep(forTimeInterval: 0.01)
                    }
                }
                try make($0, $1, $2)
            },
            checkPhoto: { Self.isCopy($0, $1) },
            makeVideo: { [self] in
                state.withLock { $0.waitingForTurn += 1 }
                defer { state.withLock { $0.waitingForTurn -= 1 } }
                while state.withLock({ $0.isTurnTaken }) { try await Task.sleep(for: .milliseconds(5)) }
                try $3()
                defer { state.withLock { $0.endedVideos += 1 } }
                let time = state.withLock { state in
                    state.startedVideos += 1
                    return state.videoTime
                }
                if isEndless($0, $1) { try await Task.sleep(for: .seconds(600)) }
                if time > .zero { try await Task.sleep(for: time) }
                try make($0, $1, $2)
            },
            checkVideo: { Self.isCopy($0, $1) },
            thumbnails: { url, tiers, recipe in
                guard recipe?.optics.lensCorrection != false else { return nil }
                return .init(images: Dictionary(uniqueKeysWithValues: tiers.map { ($0, Self.thumbnail(url, recipe)) }), isLikeOriginal: true)
            })
    }

    /// What a thumbnail from a copy with this edit is: no picture, but it says where it comes from.
    static func thumbnail(_ copy: URL, _ recipe: EditRecipe?) -> Data {
        Data("thumbnail of \(copy.lastPathComponent), exposure \(recipe?.light.exposure ?? 0)".utf8)
    }
}

/// A library with a few photos in both clouds, a current recovery test, and small copies: everything that the space rule
/// asks for. Each test takes one thing away.
struct SpaceLibrary {
    static let passphrase = "four quiet words here"

    let clouds: TestClouds
    let mac: TestMac
    let copies: StandInCopies
    let names: [String]
    /// The imported bytes, by name.
    let bytes: [String: Data]
    /// Makes the small copies; the stand-in when nil.
    let maker: CopyMaker

    static func isVideo(_ name: String) -> Bool { name.hasSuffix(".MP4") }

    /// Album is closed afterwards, and a week has passed since the import. A name that ends in `.MP4` is a video.
    /// `sources`: files with one of the names that are imported instead of a generated picture.
    init(
        _ test: XCTestCase, names: [String] = ["A.JPG"], sources: [URL] = [], maker: CopyMaker? = nil,
        clock: LibraryClock = LibraryClock()
    ) async throws {
        self.names = names
        let clouds = try TestClouds(test), copies = StandInCopies(), maker = maker ?? copies.maker
        let mac = try TestMac(test, clouds: clouds, name: "Mac", clock: clock)
        (self.clouds, self.copies, self.mac, self.maker) = (clouds, copies, mac, maker)
        let engine = try await mac.open(change: { $0.copies = maker; $0.mayMakeCopies = { true } })
        let kit = try await engine.setupKeys(passphrase: Self.passphrase)
        try await engine.confirmRecoveryKey(recoveryRecipient: kit.recoveryRecipient)
        let photos = names.filter { !Self.isVideo($0) }
        let given = Set(sources.map(\.lastPathComponent))
        var files = try TestPictures.files(photos.filter { !given.contains($0) }, in: mac.root.appendingPathComponent("Dropped"))
        files += sources
        for (index, name) in names.filter(Self.isVideo).enumerated() {
            files.append(mac.root.appendingPathComponent("Dropped/\(name)"))
            try Self.video(index).write(to: files[files.count - 1])
        }
        bytes = try Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, try Data(contentsOf: $0)) })
        for file in files { copies.know(file.lastPathComponent, hash: try sha256Hex(of: file)) }
        try await mac.add(files)
        try await mac.settle()
        try await mac.wait("the small copies in both clouds") {
            clouds.all.allSatisfy { $0.names().filter { $0.hasSuffix(RemoteKeys.editingEnding) }.count == photos.count }
        }
        try await mac.wait("verified copies") {
            try engine.catalog.allJobs().filter { $0.role == .editing && $0.status == .verified }.count == photos.count * 2
        }
        try await engine.runCatalogBackup()
        try await mac.settle()
        let result = try await engine.testRecovery(key: .passphrase(Self.passphrase))
        XCTAssertTrue(result.ok, "\(result.problems)")
        await mac.quit()
        clock.advance(days: 8)
    }

    /// The same clip with some bytes after its end: each number is its own video.
    private static func video(_ number: Int) throws -> Data {
        let clip = try Data(contentsOf: OldLibrary.source.appendingPathComponent("Library/2026/12/CLIP0001.MP4"))
        return clip + [0, 0, 0, 12] + Data("free".utf8) + [0, 0, 0, UInt8(number)]
    }

    /// One more video, while Album is open.
    func addVideo(_ name: String) async throws {
        let file = mac.root.appendingPathComponent("Dropped/\(name)")
        try Self.video(200).write(to: file)
        try await mac.add([file])
        try await mac.settle()
    }

    /// Opens Album with a limit. Without `start` nothing happens by itself: the test asks for each removal.
    @discardableResult
    func open(
        limit: Int64? = 0, start: Bool = false, asksWhoIsActive: Bool = true, change: (inout EngineTestHooks) -> Void = { _ in }
    ) async throws -> Engine {
        var config = try mac.savedConfig()
        config.originalsLimit = limit
        try config.save(to: mac.config.appSupport.appendingPathComponent("config.json"))
        let engine = try await mac.open(start: start) {
            $0.copies = maker
            $0.mayMakeCopies = { true }
            change(&$0)
        }
        // Nothing leaves before a place said in this run which Mac is the active one.
        if asksWhoIsActive { await engine.readLibraryInformation() }
        return engine
    }

    func path(_ name: String = "A.JPG") throws -> String { try XCTUnwrap(try mac.asset(name).localPath, name) }

    /// The photo has its original: the catalog says so, and the file has every byte.
    func assertStays(_ name: String = "A.JPG", at path: String? = nil, file: StaticString = #filePath, line: UInt = #line) throws {
        let known = try mac.asset(name).localPath
        XCTAssertNotNil(known, "\(name) has no original in the catalog", file: file, line: line)
        guard let known else { return }
        if let path { XCTAssertEqual(known, path, file: file, line: line) }
        XCTAssertEqual(FileManager.default.contents(atPath: known), bytes[name], "\(name) is not the original", file: file, line: line)
    }

    func assertGone(_ name: String = "A.JPG", from path: String, file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertNil(try mac.asset(name).localPath, file: file, line: line)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path), file: file, line: line)
        try assertInBothPlaces(name, file: file, line: line)
    }

    /// Both clouds hold the original and the details file, and they open.
    func assertInBothPlaces(_ name: String = "A.JPG", file: StaticString = #filePath, line: UInt = #line) throws {
        let asset = try mac.asset(name)
        let daily = try XCTUnwrap(try mac.vault.dailyIdentity())
        for cloud in clouds.all {
            let job = try XCTUnwrap(try mac.engine?.catalog.jobs(assetID: try XCTUnwrap(asset.id)).first {
                $0.role == .original && $0.destinationID == cloud.id && $0.status == .verified
            }, file: file, line: line)
            let plain = try Age.decrypt(Data(contentsOf: cloud.file(job.remoteKey)), identities: [daily])
            XCTAssertEqual(plain, bytes[name], "\(name) in \(cloud.id)", file: file, line: line)
        }
    }

    func change(_ sql: String, _ arguments: StatementArguments = []) throws {
        try XCTUnwrap(mac.engine).catalog.database.write { try $0.execute(sql: sql, arguments: arguments) }
    }
}

/// A drive that was just connected: its files are there, and nobody compared them with the catalog yet.
struct NewlyConnectedDrive: Destination, PlaceThatComesAndGoes {
    let inner: any Destination
    var id: String { inner.id }
    let isConnected = true
    let volumeName = "Photos"
    let needsCheck = true
    let visit = 1
    func startVisit() {}
    func checked(visit: Int) {}
    func leaveUnchecked() {}

    func upload(
        _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        try await inner.upload(r, resume: resume, saveResume: saveResume, progress: progress)
    }
    func verify(_ r: UploadRequest) async throws -> Bool { try await inner.verify(r) }
    func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
        try await inner.download(key: key, to: url, progress: progress)
    }
    func list(prefix: String) async throws -> [RemoteObject] { try await inner.list(prefix: prefix) }
    func checkConnection() async throws { try await inner.checkConnection() }
}

/// Holds everybody who arrives until all of them are there.
actor Meeting {
    private let size: Int
    private var arrived = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(of size: Int) { self.size = size }

    var isComplete: Bool { arrived >= size }

    func arrive() async {
        arrived += 1
        guard arrived < size else {
            waiting.forEach { $0.resume() }
            return waiting.removeAll()
        }
        await withCheckedContinuation { waiting.append($0) }
    }
}
