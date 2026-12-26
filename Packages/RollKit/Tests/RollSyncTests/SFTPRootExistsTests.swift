@preconcurrency import Citadel
import Crypto
import Foundation
import NIOCore
@preconcurrency import NIOSSH
import Synchronization
import XCTest
@testable import RollSync

/// `SFTPDestination.rootExists()` against a local Citadel SFTP server that accepts one password and serves
/// `stat` from a fixed table. It records every call that could create something.
///
/// Limit of the test server: Citadel's server sends no reply when its `stat` delegate throws, so a missing path
/// cannot be answered with "no such file" here. The missing-root case is covered by `testMissingRootCreatesNothing`
/// (cancellable, nothing created); the "no such file" → `false` mapping is the shared `SFTPDestination.stat`
/// helper that every other call uses.
final class SFTPRootExistsTests: XCTestCase {
    func testExistingRootFolderIsReportedAndNothingIsCreated() async throws {
        let server = try await AcceptingSFTPServer.start(paths: ["roll": .directory])
        defer { server.stop() }
        let destination = SFTPDestination(id: "sftp", settings: server.settings(root: "roll"), password: "pw")

        let exists = try await destination.rootExists()

        XCTAssertTrue(exists)
        XCTAssertEqual(server.creatingCalls, [], "rootExists never creates or writes")
        XCTAssertEqual(destination.connectionLimit.available, SFTPDestination.maxConnections)
    }

    func testRootThatIsAFileIsNotAFolder() async throws {
        let server = try await AcceptingSFTPServer.start(paths: ["roll": .file])
        defer { server.stop() }
        let destination = SFTPDestination(id: "sftp", settings: server.settings(root: "roll"), password: "pw")

        let exists = try await destination.rootExists()

        XCTAssertFalse(exists)
        XCTAssertEqual(server.creatingCalls, [])
    }

    func testMissingRootCreatesNothing() async throws {
        let server = try await AcceptingSFTPServer.start(paths: [:])
        defer { server.stop() }
        let destination = SFTPDestination(id: "sftp", settings: server.settings(root: "rol"), password: "pw")

        // The test server never answers a `stat` of a missing path (see the type comment); cancel the call.
        let call = Task { try await destination.rootExists() }
        try await waitUntil { server.statCalls.contains("rol") }
        call.cancel()
        do {
            _ = try await call.value
            XCTFail("a cancelled call must throw")
        } catch is CancellationError {}
        XCTAssertEqual(server.creatingCalls, [], "a mistyped root must never be created")
        XCTAssertEqual(destination.connectionLimit.available, SFTPDestination.maxConnections)
    }

    func testRootExistsChecksTheHostKeyAndPassword() async throws {
        let server = try await AcceptingSFTPServer.start(paths: ["roll": .directory])
        defer { server.stop() }
        let otherKey = String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: .init()).publicKey)

        var settings = server.settings(root: "roll")
        settings.hostPublicKey = otherKey
        do {
            _ = try await SFTPDestination(id: "sftp", settings: settings, password: "pw").rootExists()
            XCTFail("a changed host key must fail")
        } catch let error as DestinationError {
            XCTAssertEqual(error, .serverKeyChanged)
        }

        do {
            _ = try await SFTPDestination(id: "sftp", settings: server.settings(root: "roll"), password: "wrong").rootExists()
            XCTFail("a wrong password must fail")
        } catch let error as DestinationError {
            XCTAssertEqual(error, .authenticationFailed)
        }
        XCTAssertEqual(server.statCalls, [])
    }
}

/// A Citadel SSH server with SFTP that accepts the password "pw" and knows a fixed set of paths.
final class AcceptingSFTPServer: @unchecked Sendable {
    enum Entry: Sendable { case directory, file }

    let port: Int
    let hostKeyLine: String
    private let server: SSHServer
    private let delegate: TableDelegate

    var statCalls: [String] { delegate.log.withLock { $0.stats } }
    var creatingCalls: [String] { delegate.log.withLock { $0.creating } }

    private init(port: Int, hostKeyLine: String, server: SSHServer, delegate: TableDelegate) {
        self.port = port
        self.hostKeyLine = hostKeyLine
        self.server = server
        self.delegate = delegate
    }

    static func start(paths: [String: Entry]) async throws -> AcceptingSFTPServer {
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        let port = try freeTCPPort()
        let server = try await SSHServer.host(
            host: "127.0.0.1", port: port, hostKeys: [hostKey],
            authenticationDelegate: PasswordIs("pw"), group: .singleton)
        let delegate = TableDelegate(paths: paths)
        server.enableSFTP(withDelegate: delegate)
        return AcceptingSFTPServer(
            port: port, hostKeyLine: String(openSSHPublicKey: hostKey.publicKey), server: server, delegate: delegate)
    }

    func settings(root: String) -> SFTPSettings {
        SFTPSettings(
            host: "127.0.0.1", sftpPort: port, sshPort: port, username: "u", rootPath: root, hostPublicKey: hostKeyLine)
    }

    func stop() {
        let server = self.server
        Task { try? await server.close() }
    }

    private final class PasswordIs: NIOSSHServerUserAuthenticationDelegate, Sendable {
        let password: String
        init(_ password: String) { self.password = password }
        var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods { .password }
        func requestReceived(
            request: NIOSSHUserAuthenticationRequest,
            responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
        ) {
            guard case .password(let offered) = request.request, offered.password == password else {
                return responsePromise.succeed(.failure)
            }
            responsePromise.succeed(.success)
        }
    }

    final class TableDelegate: SFTPDelegate, Sendable {
        struct Log { var stats: [String] = []; var creating: [String] = [] }
        let paths: [String: Entry]
        let log = Mutex(Log())

        init(paths: [String: Entry]) { self.paths = paths }

        private struct Unsupported: Error {}

        func fileAttributes(atPath path: String, context: SSHContext) async throws -> SFTPFileAttributes {
            log.withLock { $0.stats.append(path) }
            guard let entry = paths[path] else {
                // Citadel would send no reply for an error anyway; wait like that, but end on cancellation.
                try await Task.sleep(for: .seconds(30))
                throw Unsupported()
            }
            var attributes = SFTPFileAttributes(size: 0)
            attributes.permissions = entry == .directory ? 0o040755 : 0o100644
            return attributes
        }

        func openFile(
            _ filePath: String, withAttributes: SFTPFileAttributes, flags: SFTPOpenFileFlags, context: SSHContext
        ) async throws -> SFTPFileHandle {
            log.withLock { $0.creating.append("open \(filePath)") }
            throw Unsupported()
        }

        func removeFile(_ filePath: String, context: SSHContext) async throws -> SFTPStatusCode {
            log.withLock { $0.creating.append("remove \(filePath)") }
            return .permissionDenied
        }

        func createDirectory(_ filePath: String, withAttributes: SFTPFileAttributes, context: SSHContext) async throws -> SFTPStatusCode {
            log.withLock { $0.creating.append("mkdir \(filePath)") }
            return .permissionDenied
        }

        func removeDirectory(_ filePath: String, context: SSHContext) async throws -> SFTPStatusCode {
            log.withLock { $0.creating.append("rmdir \(filePath)") }
            return .permissionDenied
        }

        func realPath(for canonicalUrl: String, context: SSHContext) async throws -> [SFTPPathComponent] {
            throw Unsupported()
        }

        func openDirectory(atPath path: String, context: SSHContext) async throws -> SFTPDirectoryHandle {
            throw Unsupported()
        }

        func setFileAttributes(to attributes: SFTPFileAttributes, atPath path: String, context: SSHContext) async throws -> SFTPStatusCode {
            log.withLock { $0.creating.append("setstat \(path)") }
            return .permissionDenied
        }

        func addSymlink(linkPath: String, targetPath: String, context: SSHContext) async throws -> SFTPStatusCode {
            log.withLock { $0.creating.append("symlink \(linkPath)") }
            return .permissionDenied
        }

        func readSymlink(atPath path: String, context: SSHContext) async throws -> [SFTPPathComponent] {
            throw Unsupported()
        }

        func rename(oldPath: String, newPath: String, flags: UInt32, context: SSHContext) async throws -> SFTPStatusCode {
            log.withLock { $0.creating.append("rename \(oldPath)") }
            return .permissionDenied
        }
    }
}
