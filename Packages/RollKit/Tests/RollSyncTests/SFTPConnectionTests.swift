@preconcurrency import Citadel
import Crypto
import Foundation
import NIOCore
import NIOPosix
@preconcurrency import NIOSSH
import Synchronization
import XCTest
@testable import RollSync

/// SFTP connection behaviour against local servers: host-key checks (a Citadel SSH server that refuses every
/// password), cancellation of a hung connection, and the connection limit (a TCP server that never answers).
final class SFTPConnectionTests: XCTestCase {
    // MARK: Host key

    func testFetchHostKeyReturnsThePresentedKeyEvenWithAWrongPassword() async throws {
        let server = try await RefusingSSHServer.start()
        defer { server.stop() }
        let destination = SFTPDestination(id: "sftp", settings: server.settings(hostKey: nil), password: "wrong")

        let key = try await destination.fetchHostKey()
        XCTAssertEqual(key, server.hostKeyLine)
        XCTAssertTrue(key.hasPrefix("ssh-ed25519 "))
    }

    /// The first contact with a server that nobody trusted yet ends after the key exchange: the password
    /// never goes to it (final review I5).
    func testFetchHostKeySendsNoPassword() async throws {
        let server = try await RefusingSSHServer.start()
        defer { server.stop() }
        let destination = SFTPDestination(
            id: "sftp", settings: server.settings(hostKey: nil), password: "the-real-password")

        let key = try await destination.fetchHostKey()

        XCTAssertEqual(key, server.hostKeyLine)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(server.authenticationRequests, [], "no user name or password reached the server")

        // With the key pinned, the password is sent (and refused by this server).
        let pinned = SFTPDestination(
            id: "sftp", settings: server.settings(hostKey: key), password: "the-real-password")
        do {
            try await pinned.checkConnection()
            XCTFail("the server refuses every password")
        } catch let error as DestinationError {
            XCTAssertEqual(error, .authenticationFailed)
        }
        XCTAssertTrue(server.authenticationRequests.contains("the-real-password"))
    }

    /// No call sends a password to a server whose key nobody trusted yet, or that shows another key than the trusted one.
    func testNoCallSendsThePasswordToAServerThatIsNotTrusted() async throws {
        let server = try await RefusingSSHServer.start()
        defer { server.stop() }
        let otherKey = String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: .init()).publicKey)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("roll-untrusted-\(UUID().uuidString)")
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let request = UploadRequest(localFile: file, key: "keys/a.age", byteCount: 1, sha256Hex: "00", crc64: 0)
        let calls: [(name: String, run: @Sendable (SFTPDestination) async throws -> Void)] = [
            ("list", { _ = try await $0.list(prefix: "keys/") }),
            ("checkConnection", { try await $0.checkConnection() }),
            ("rootExists", { _ = try await $0.rootExists() }),
            ("realPath", { _ = try await $0.realPath(of: "roll") }),
            ("download", { try await $0.download(key: "keys/a.age", to: file, progress: { _ in }) }),
            ("verify", { _ = try await $0.verify(request) }),
            ("upload", { try await $0.upload(request, resume: nil, saveResume: { _ in }, progress: { _ in }) }),
            ("delete", { try await $0.delete(key: "keys/a.age") }),
        ]
        for (hostKey, expected) in [(nil, DestinationError.serverNotTrusted), (otherKey, .serverKeyChanged)] {
            let destination = SFTPDestination(
                id: "sftp", settings: server.settings(hostKey: hostKey), password: "the-real-password")
            for call in calls {
                do {
                    try await call.run(destination)
                    XCTFail("\(call.name) must fail")
                } catch {
                    XCTAssertEqual(error as? DestinationError, expected, call.name)
                }
            }
            _ = await destination.facts(deleteLock: nil)
        }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(server.authenticationRequests, [], "no user name or password reached the server")
    }

    func testMatchingHostKeyGetsToAuthentication() async throws {
        let server = try await RefusingSSHServer.start()
        defer { server.stop() }
        let destination = SFTPDestination(
            id: "sftp", settings: server.settings(hostKey: server.hostKeyLine), password: "wrong")

        do {
            try await destination.checkConnection()
            XCTFail("the server refuses every password")
        } catch let error as DestinationError {
            XCTAssertEqual(error, .authenticationFailed)
        }
    }

    func testInvalidSavedHostKeyIsMisconfigured() async throws {
        let settings = SFTPSettings(host: "127.0.0.1", username: "u", rootPath: "roll", hostPublicKey: "not a key")
        let destination = SFTPDestination(id: "sftp", settings: settings, password: "p")
        do {
            try await destination.checkConnection()
            XCTFail("an invalid saved key must fail")
        } catch let error as DestinationError {
            guard case .misconfigured = error else { return XCTFail("unexpected error \(error)") }
        }
    }

    // MARK: Cancellation and connection limit

    func testCancellationInterruptsAHungConnectionAndOnlySixConnect() async throws {
        let server = try await SilentTCPServer.start()
        defer { server.stop() }
        let settings = SFTPSettings(
            host: "127.0.0.1", sftpPort: server.port, sshPort: server.port, username: "u", rootPath: "roll",
            hostPublicKey: String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: .init()).publicKey))
        let destination = SFTPDestination(id: "sftp", settings: settings, password: "p")

        // Nine calls at once; the server never answers the SSH banner.
        let calls = (0..<9).map { _ in Task { try await destination.checkConnection() } }
        try await waitUntil { server.openConnections == 6 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(server.openConnections, 6, "one destination holds at most 6 SSH connections")
        XCTAssertEqual(destination.connectionLimit.queuedForTests, 3)

        let start = ContinuousClock.now
        for call in calls { call.cancel() }
        for call in calls {
            do {
                try await call.value
                XCTFail("a cancelled call must throw")
            } catch is CancellationError {
            } catch {
                XCTFail("expected CancellationError, got \(error)")
            }
        }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2), "cancellation must not wait for a timeout")
        XCTAssertEqual(destination.connectionLimit.available, 6)
        try await waitUntil { server.openConnections == 0 }
    }
}

// MARK: - Local servers

/// A Citadel SSH server with a fresh Ed25519 host key that refuses every password.
final class RefusingSSHServer: @unchecked Sendable {
    let port: Int
    let hostKeyLine: String
    private let server: SSHServer
    private let refuser: RefuseAll

    private init(port: Int, hostKeyLine: String, server: SSHServer, refuser: RefuseAll) {
        self.port = port
        self.hostKeyLine = hostKeyLine
        self.server = server
        self.refuser = refuser
    }

    static func start() async throws -> RefusingSSHServer {
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        let port = try freeTCPPort()
        let refuser = RefuseAll()
        let server = try await SSHServer.host(
            host: "127.0.0.1", port: port, hostKeys: [hostKey],
            authenticationDelegate: refuser, group: .singleton)
        return RefusingSSHServer(
            port: port, hostKeyLine: String(openSSHPublicKey: hostKey.publicKey), server: server, refuser: refuser)
    }

    /// Every user authentication request the server received: the password, or the method name.
    var authenticationRequests: [String] { refuser.requests.withLock { $0 } }

    func settings(hostKey: String?) -> SFTPSettings {
        SFTPSettings(host: "127.0.0.1", sftpPort: port, sshPort: port, username: "u", rootPath: "roll", hostPublicKey: hostKey)
    }

    func stop() {
        let server = self.server
        Task { try? await server.close() }
    }

    private final class RefuseAll: NIOSSHServerUserAuthenticationDelegate, Sendable {
        let requests = Mutex<[String]>([])
        var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods { .password }
        func requestReceived(
            request: NIOSSHUserAuthenticationRequest,
            responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
        ) {
            let entry: String
            switch request.request {
            case .password(let password): entry = password.password
            case .none: entry = "none"
            default: entry = "other"
            }
            requests.withLock { $0.append(entry) }
            responsePromise.succeed(.failure)
        }
    }
}

/// A TCP server that accepts connections and never sends a byte. Counts open connections.
final class SilentTCPServer: Sendable {
    let port: Int
    private let channel: Channel
    private let counter: Counter

    final class Counter: Sendable {
        private let value = Mutex(0)
        var current: Int { value.withLock { $0 } }
        func add(_ delta: Int) { value.withLock { $0 += delta } }
    }

    private final class CountingHandler: ChannelInboundHandler, Sendable {
        typealias InboundIn = ByteBuffer
        let counter: Counter
        init(counter: Counter) { self.counter = counter }
        func channelActive(context: ChannelHandlerContext) { counter.add(1) }
        func channelInactive(context: ChannelHandlerContext) { counter.add(-1) }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {}
    }

    private init(port: Int, channel: Channel, counter: Counter) {
        self.port = port
        self.channel = channel
        self.counter = counter
    }

    var openConnections: Int { counter.current }

    static func start() async throws -> SilentTCPServer {
        let counter = Counter()
        let channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(CountingHandler(counter: counter))
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        return SilentTCPServer(port: channel.localAddress!.port!, channel: channel, counter: counter)
    }

    func stop() {
        channel.close(promise: nil)
    }
}

/// Asks the kernel for a free port on 127.0.0.1.
func freeTCPPort() throws -> Int {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw POSIXError(.EIO) }
    defer { close(fd) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = 0
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafeMutablePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer -> Int32 in
            guard bind(fd, pointer, length) == 0 else { return -1 }
            return getsockname(fd, pointer, &length)
        }
    }
    guard bound == 0 else { throw POSIXError(.EADDRINUSE) }
    return Int(UInt16(bigEndian: address.sin_port))
}
