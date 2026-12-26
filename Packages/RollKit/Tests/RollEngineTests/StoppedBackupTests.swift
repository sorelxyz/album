import Foundation
import RollCore
@testable import RollEngine
import RollIngest
@testable import RollSync
import Synchronization
import XCTest

/// A destination that refuses the login until `accept` is set, then stores in a local folder.
final class LoginDestination: Destination {
    let id: String
    let inner: LocalFolderDestination
    let accept: Flag
    init(id: String, root: URL, accept: Flag) {
        self.id = id
        inner = LocalFolderDestination(id: id, root: root)
        self.accept = accept
    }
    private func login() throws { guard accept.isSet else { throw DestinationError.authenticationFailed } }
    func upload(
        _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        try login()
        try await inner.upload(r, resume: resume, saveResume: saveResume, progress: progress)
    }
    func verify(_ r: UploadRequest) async throws -> Bool { try login(); return try await inner.verify(r) }
    func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
        try login()
        try await inner.download(key: key, to: url, progress: progress)
    }
    func list(prefix: String) async throws -> [RemoteObject] { try login(); return try await inner.list(prefix: prefix) }
    func checkConnection() async throws { try login(); try await inner.checkConnection() }
}

/// Backups that stopped make the health ask for attention (final review I6).
final class StoppedBackupTests: XCTestCase {
    func testARefusedLoginNeedsAttentionUntilItWorks() async throws {
        let h = try EngineHarness(self)
        let accept = Flag(false)
        let engine = try h.makeEngine(destination: { settings, _ in
            settings.id == "hot"
                ? LoginDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!), accept: accept) as any Destination
                : LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!)) as any Destination
        })
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)

        var message = ""
        try await h.wait(timeout: 30, "the login message") {
            guard case .attention(let text) = await engine.status().health else { return false }
            message = text
            return text.hasPrefix("Drive copy 1 refused")
        }
        XCTAssertEqual(
            message,
            Engine.authenticationMessage(
                destinationID: "hot", kind: .local, detail: "The destination refused the user name or password."))

        // The user types the right password: the uploads run again at once and the message goes.
        accept.set(true)
        try await engine.saveDestination(DestinationSettings(id: "hot", kind: .local, path: h.hot.path), secret: nil)
        try await h.drain(engine)
        let health = await engine.status().health
        XCTAssertEqual(health, .safe)
    }

    func testOpenUploadsThatDoNotMoveForSixHoursNeedAttention() async throws {
        let h = try EngineHarness(self)
        let offset = Mutex<TimeInterval>(0)
        let clock: @Sendable () -> Date = { Date().addingTimeInterval(offset.withLock { $0 }) }
        let engine = try h.makeEngine(
            destination: { settings, _ in
                settings.id == "hot"
                    ? FailingDestination(id: settings.id, error: DestinationError.unreachable("connection refused")) as any Destination
                    : LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!)) as any Destination
            },
            clock: clock)
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        let catalog = engine.catalog
        try await h.wait(timeout: 30, "hot to fail and cold to verify") {
            let jobs = try catalog.allJobs().filter { $0.assetID != nil }
            return jobs.contains { $0.destinationID == "hot" && $0.status == .failed }
                && jobs.filter { $0.destinationID == "cold" }.allSatisfy { $0.status == .verified }
        }
        let early = await engine.status().health
        XCTAssertEqual(early, .backingUp)

        offset.withLock { $0 = 5 * 3600 }
        let five = await engine.status().health
        XCTAssertEqual(five, .backingUp, "5 hours is not yet a stop")

        offset.withLock { $0 = 7 * 3600 }
        let health = await engine.status().health
        guard case .attention(let message) = health else { return XCTFail("expected attention, got \(health)") }
        XCTAssertTrue(message.hasPrefix("Backups have not moved for 6 hours: "), message)
        XCTAssertTrue(message.contains("connection refused"), message)

        // The time is kept across launches: a new engine knows the queue has waited for 7 hours.
        await engine.stop()
        let again = try h.makeEngine(
            destination: { settings, _ in
                FailingDestination(id: settings.id, error: DestinationError.unreachable("connection refused"))
            },
            clock: clock, start: false)
        guard case .attention(let restarted) = await again.status().health else { return XCTFail("expected attention") }
        XCTAssertTrue(restarted.hasPrefix("Backups have not moved for 6 hours: "), restarted)
    }
}

/// Fails every call with `error`.
final class FailingDestination: Destination {
    let id: String
    let error: DestinationError
    init(id: String, error: DestinationError) {
        self.id = id
        self.error = error
    }
    func upload(
        _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws { throw error }
    func verify(_ r: UploadRequest) async throws -> Bool { throw error }
    func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws { throw error }
    func list(prefix: String) async throws -> [RemoteObject] { throw error }
    func checkConnection() async throws { throw error }
}
