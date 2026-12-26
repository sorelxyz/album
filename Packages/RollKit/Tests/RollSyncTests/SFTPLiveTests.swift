import Foundation
import Synchronization
import XCTest
@testable import RollSync

/// Runs against a real SFTP server (a Hetzner Storage Box) only when these are set:
/// `ROLL_TEST_SFTP_HOST`, `ROLL_TEST_SFTP_USER`, `ROLL_TEST_SFTP_PASSWORD`.
/// Optional: `ROLL_TEST_SFTP_PORT` (default 23), `ROLL_TEST_SFTP_ROOT` (default `roll-test`).
final class SFTPLiveTests: XCTestCase {
    func testLiveUploadResumeVerify() async throws {
        let destination = try await liveDestination()

        // The first saved state comes after 4 MiB are acknowledged; the resume keeps at least that much.
        var options = LiveUploadScenario.Options()
        options.minimumResumedBytes = 1 << 20
        try await LiveUploadScenario.run(
            destination: destination, byteCount: 70 << 20, keyPrefix: "live-sftp", options: options)
    }

    /// Measures the speed with random data, and removes its files. Runs only with `ROLL_TEST_SFTP_SPEED` set to
    /// `<MB of the single file>,<number of files>x<MB of each>,<files at a time>`, for example `200,6x40,3`.
    /// Every file is uploaded and then verified, as the engine does it.
    func testLiveUploadSpeed() async throws {
        let env = LiveUploadScenario.env
        guard let plan = env("ROLL_TEST_SFTP_SPEED").flatMap(SpeedPlan.init) else {
            throw XCTSkip("Set ROLL_TEST_SFTP_SPEED (for example 200,6x40,3) to measure the speed.")
        }
        let destination = try await liveDestination()
        let directory = try TestFiles.makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        func request(_ megabytes: Int) throws -> UploadRequest {
            try TestFiles.makeLargeRequest(
                byteCount: megabytes * 1_000_000, in: directory, key: "live-sftp/speed-\(UUID().uuidString.lowercased()).bin")
        }
        let single = plan.single > 0 ? [try request(plan.single)] : []
        let many = try (0..<plan.count).map { _ in try request(plan.each) }

        let connecting = ContinuousClock.now
        try await destination.checkConnection()
        print("SPEED connection test: \(ContinuousClock.now - connecting)")
        let result: Result<Void, any Error>
        do {
            if !single.isEmpty { try await measure("1 file of \(plan.single) MB", single, lanes: 1, on: destination) }
            if !many.isEmpty {
                try await measure("\(plan.count) files of \(plan.each) MB, \(plan.lanes) at a time", many, lanes: plan.lanes, on: destination)
            }
            result = .success(())
        } catch {
            result = .failure(error)
        }
        for request in single + many { try await destination.delete(key: request.key) }
        let left = try await destination.list(prefix: "live-sftp/speed-").map(\.key)
        XCTAssertTrue(Set(left).isDisjoint(with: (single + many).map(\.key)), "the test removes its files")
        try result.get()
    }

    private struct SpeedPlan {
        var single: Int
        var count: Int
        var each: Int
        var lanes: Int
        init?(_ text: String) {
            let parts = text.split(separator: ",").map(String.init)
            let many = parts.count == 3 ? parts[1].split(separator: "x").compactMap { Int($0) } : []
            guard many.count == 2, let single = Int(parts[0]), let lanes = Int(parts[2]) else { return nil }
            (self.single, count, each, self.lanes) = (single, many[0], many[1], lanes)
        }
    }

    private func measure(
        _ what: String, _ requests: [UploadRequest], lanes: Int, on destination: SFTPDestination
    ) async throws {
        let start = ContinuousClock.now
        let sent = SentMark()
        let gate = AsyncSemaphore(limit: lanes)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for request in requests {
                group.addTask {
                    try await gate.withPermits { try await Self.store(request, on: destination, sent: sent) }
                }
            }
            try await group.waitForAll()
        }
        let bytes = Double(requests.reduce(0) { $0 + $1.byteCount })
        func rate(_ duration: Duration) -> String { String(format: "%.2f MB/s", bytes / 1e6 / (duration / .seconds(1))) }
        let total = ContinuousClock.now - start
        var line = "SPEED \(what): \(rate(total)) with login and checks"
        if requests.count == 1, let sent = sent.first { line += ", \(rate(sent - start)) until all was sent" }
        print(line)
    }

    private static func store(_ request: UploadRequest, on destination: SFTPDestination, sent: SentMark) async throws {
        try await destination.upload(request, resume: nil, saveResume: { _ in }, progress: { p in
            if p.bytesDone == p.bytesTotal { sent.set() }
        })
        let verified = try await destination.verify(request)
        XCTAssertTrue(verified)
    }

    /// When the last byte of the first file was acknowledged.
    private final class SentMark: Sendable {
        private let state = Mutex<ContinuousClock.Instant?>(nil)
        var first: ContinuousClock.Instant? { state.withLock { $0 } }
        func set() { state.withLock { $0 = $0 ?? .now } }
    }

    /// The test account has no secrets, so the key that the server shows is trusted at once.
    private func liveDestination() async throws -> SFTPDestination {
        let env = LiveUploadScenario.env
        guard let host = env("ROLL_TEST_SFTP_HOST"),
              let user = env("ROLL_TEST_SFTP_USER"),
              let password = env("ROLL_TEST_SFTP_PASSWORD")
        else {
            throw XCTSkip("Set ROLL_TEST_SFTP_HOST, ROLL_TEST_SFTP_USER and ROLL_TEST_SFTP_PASSWORD to run the live SFTP tests.")
        }
        let port = env("ROLL_TEST_SFTP_PORT").flatMap(Int.init) ?? 23
        var settings = SFTPSettings(
            host: host, sftpPort: port, sshPort: port, username: user,
            rootPath: env("ROLL_TEST_SFTP_ROOT") ?? "roll-test")
        settings.hostPublicKey = try await SFTPDestination(id: "sftp-live", settings: settings, password: "").fetchHostKey()
        return SFTPDestination(id: "sftp-live", settings: settings, password: password)
    }
}
