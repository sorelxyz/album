@preconcurrency import Citadel
import Foundation
import NIOCore
import Synchronization

/// The server answered that it cannot make a checksum: it has no `sha256sum`, or it lets nobody run commands.
struct NoRemoteChecksum: Error {}

/// One logged-in SSH connection with an SFTP channel, plus a second SSH connection when commands use another port.
/// One call uses it at a time; `SFTPConnectionPool` keeps it open between the calls.
final class SFTPConnection: @unchecked Sendable {
    let sftp: SFTPClient
    private let ssh: SSHClient
    private let commandSSH: SSHClient?
    /// The TCP channels, to close the connection from any thread.
    private let channels: [any Channel]

    /// A server changes the keys of a connection after about 64 GiB. SwiftNIO SSH refuses data that is sent
    /// during that exchange, so a connection is given up long before.
    static let maxBytesMoved: Int64 = 4 << 30
    /// Citadel never closes the handle of a folder it listed, and a server has a limited number of them.
    static let maxListedFolders = 32
    /// Changed only by the call that has the connection.
    var bytesMoved: Int64 = 0
    var listedFolders = 0

    init(ssh: SSHClient, sftp: SFTPClient, commandSSH: SSHClient?, channels: [any Channel]) {
        self.ssh = ssh
        self.sftp = sftp
        self.commandSSH = commandSSH
        self.channels = channels
    }

    /// False once the server or the network ended any part of it.
    var isOpen: Bool { sftp.isActive && channels.allSatisfy(\.isActive) }

    /// True when another call may use the connection after this one.
    var isReusable: Bool {
        isOpen && bytesMoved < Self.maxBytesMoved && listedFolders < Self.maxListedFolders
    }

    /// What it counts for the limit of its login: its SSH connections.
    var slots: Int { channels.count }

    /// Lets a cancellation of the call that has the connection close it.
    func register(with closer: ChannelCloser) throws { try closer.register(channels) }

    func closeNow() {
        for channel in channels { channel.close(promise: nil) }
    }

    /// Closes the connection and waits until it is closed.
    func close() async {
        closeNow()
        for channel in channels { try? await channel.closeFuture.get() }
    }

    /// Citadel's `executeCommand` waits forever for a server that refuses the command request; its stream reports it.
    func exec(_ command: String) async throws -> String {
        var output = ByteBuffer(), complaint = ByteBuffer()
        for try await piece in try await (commandSSH ?? ssh).executeCommandStream(command) {
            switch piece {
            case .stdout(var bytes): output.writeBuffer(&bytes)
            case .stderr(var bytes): complaint.writeBuffer(&bytes)
            }
            guard output.readableBytes + complaint.readableBytes <= 64 << 10 else { throw CitadelError.commandOutputTooLarge }
        }
        guard complaint.readableBytes == 0 else { throw DestinationError.unreachable(String(buffer: complaint)) }
        return String(buffer: output)
    }

    /// SHA-256 of a remote file through `sha256sum` (Hetzner allows no pipes or redirects).
    /// The caller checks first that the file exists, so a failing command is an error, not a mismatch.
    /// Throws `NoRemoteChecksum` only for the two clear answers: exit code 127 (the shell found no such command) and a
    /// refused command request.
    func sha256(of path: String) async throws -> String {
        let output: String
        do {
            output = try await exec("sha256sum \(path)")
        } catch let failure as SSHClient.CommandFailed where failure.exitCode == 127 {
            throw NoRemoteChecksum()
        } catch CitadelError.channelFailure {
            throw NoRemoteChecksum()
        } catch let failure as SSHClient.CommandFailed {
            throw DestinationError.unreachable("sha256sum failed with exit code \(failure.exitCode).")
        }
        let hex = output.prefix { !$0.isWhitespace }.lowercased()
        guard hex.count == 64, hex.allSatisfy(\.isHexDigit) else {
            throw DestinationError.unreachable("sha256sum returned unexpected output.")
        }
        return hex
    }
}

/// The open connections of one `SFTPDestination` that no call uses now.
///
/// They stay in its `SFTPLogin`, which counts them and may close one when another place on the login needs the room. An old
/// or broken one keeps its slot until it is closed.
final class SFTPConnectionPool: Sendable {
    private let login: SFTPLogin
    private let isReaping = Mutex(false)
    private let idleTimeout: Duration
    private let now: @Sendable () -> ContinuousClock.Instant
    private var owner: ObjectIdentifier { ObjectIdentifier(self) }

    init(login: SFTPLogin, idleTimeout: Duration, now: @escaping @Sendable () -> ContinuousClock.Instant) {
        self.login = login
        self.idleTimeout = idleTimeout
        self.now = now
    }

    deinit { closeAll() }

    /// Connections that are open and not in use. For tests.
    var count: Int { login.count(of: owner) }

    /// The connection used last, and how long nobody used it. Broken and old ones on the way are closed.
    func take() -> (connection: SFTPConnection, idle: Duration)? {
        while let kept = login.takeLast(of: owner) {
            // The clock runs on while the Mac sleeps: a connection from before the sleep is never used again.
            let idle = now() - kept.since
            if kept.connection.isOpen, idle < idleTimeout { return (kept.connection, idle) }
            login.discard(kept.connection)
        }
        return nil
    }

    func put(_ connection: SFTPConnection) {
        login.keep(.init(owner: owner, connection: connection, since: now()))
        let startReaper = isReaping.withLock { isReaping in
            defer { isReaping = true }
            return !isReaping
        }
        guard startReaper else { return }
        Task { [weak self] in
            while let wait = self?.closeOld() { try? await Task.sleep(for: wait) }
        }
    }

    func closeAll() {
        for kept in login.remove(of: owner, where: { _ in true }).removed { login.discard(kept.connection) }
    }

    /// Closes the connections that nobody used for `idleTimeout`. Returns the time until the next one, or nil (and
    /// the reaper ends) when none is left.
    private func closeOld() -> Duration? {
        // Under this lock, so that a connection that comes back meanwhile starts a new reaper or is seen by this one.
        let (old, wait) = isReaping.withLock { isReaping -> ([SFTPLogin.Kept], Duration?) in
            let now = now()
            let (old, next) = login.remove(of: owner) { now - $0.since >= idleTimeout || !$0.connection.isOpen }
            isReaping = next != nil
            return (old, next.map { idleTimeout - (now - $0.since) })
        }
        for kept in old { login.discard(kept.connection) }
        return wait
    }
}
