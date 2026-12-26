@preconcurrency import Citadel
import Darwin
import Foundation
import NIOCore
import NIOPosix
@preconcurrency import NIOSSH
import Synchronization

public struct SFTPSettings: Sendable, Hashable {
    public var host: String
    public var sftpPort: Int = 23
    /// Port for SSH commands (`sha256sum`). On a Hetzner Storage Box both run on port 23.
    public var sshPort: Int = 23
    public var username: String
    /// Folder that holds every object, relative to the login directory (for example `roll`).
    /// The same path is used for SFTP and for SSH commands.
    public var rootPath: String
    /// The server's host key that the user trusts, as an OpenSSH public key line (`ssh-ed25519 AAAA…`). The user name and
    /// the password go only to a server that shows this key. Without it every call throws
    /// `DestinationError.serverNotTrusted`, except `SFTPDestination.fetchHostKey()`, which reads the key for the question to
    /// the user. A server that shows another key: `DestinationError.serverKeyChanged`.
    public var hostPublicKey: String? = nil
    /// The server runs no `sha256sum`: files are read back and compared.
    public var verifiesByReading = false

    public init(
        host: String, sftpPort: Int = 23, sshPort: Int = 23, username: String, rootPath: String,
        hostPublicKey: String? = nil, verifiesByReading: Bool = false
    ) {
        self.host = host
        self.sftpPort = sftpPort
        self.sshPort = sshPort
        self.username = username
        self.rootPath = rootPath
        self.hostPublicKey = hostPublicKey
        self.verifiesByReading = verifiesByReading
    }
}

/// A destination on an SFTP server with SSH commands, built for a Hetzner Storage Box.
///
/// An upload writes `<key>.partial` (opened create, no truncate), pipelines up to 8 MiB of writes on one handle,
/// saves the acknowledged contiguous offset as resume state, checks the SHA-256 of the `.partial` with
/// `sha256sum` over SSH, then renames it to `<key>`. An interrupted `.partial` is resumed, never deleted.
/// Only `delete(key:)` removes a remote file (see `Destination`).
///
/// A server that has no `sha256sum`, or runs no commands at all, has the file read back and hashed on this Mac. Only a
/// clear answer counts ("command not found", or a refused command request); every other error stays an error.
///
/// Several calls can run at the same time. Each has a connection of its own, which stays open for the next call
/// (`SFTPConnectionPool`). After an error or a cancellation it is closed, and the next call opens a new one.
public final class SFTPDestination: Destination, FactFinding, PathResolving {
    public let id: String
    public let settings: SFTPSettings
    private let password: String

    /// Citadel sends each `write` slice of at most 32,000 bytes as one SFTP request (larger buffers are cut into
    /// several requests that wait for each other), so this is the largest write that pipelines cleanly.
    static let writeSize = 32_000
    /// 8 MiB on one handle. A write in flight is in memory at most twice (the data, and its packet until it is
    /// sent), so three uploads hold less than 3 × 16 MiB. The server's channel window (2 MiB with OpenSSH) limits
    /// what is really on the way; the rest waits here, so that the way is never empty.
    static let maxWritesInFlight = (8 << 20) / writeSize
    static let readSize = 64 << 10
    static let maxReadsInFlight = 16
    /// Resume state is saved each time the acknowledged offset grows by this much, and at the end.
    static let saveInterval: Int64 = 4 << 20
    /// The shortest time between two saves of the resume state (each one writes to the catalog).
    static let saveGap: Duration = .seconds(2)

    /// A Storage Box allows 10 connections for a login. All places on it together never hold more than 6, in use, kept
    /// open or closing: three or four uploads, and room for a connection test, a restore and a delete meanwhile.
    static let maxConnections = 6
    private let login: SFTPLogin
    var connectionLimit: AsyncSemaphore { login.calls }
    let pool: SFTPConnectionPool
    private let timings: ConnectionTimings
    /// Folders this destination made or saw, so that an upload does not ask for each of them again.
    private let knownFolders = Mutex<Set<String>>([])
    /// Set by the settings, or once the server said that it has no `sha256sum`.
    private let readsBack: Mutex<Bool>

    /// How long connections are kept, and when a kept one is tried before it is used.
    struct ConnectionTimings: Sendable {
        var idleTimeout: Duration = .seconds(60)
        /// A connection that was not used for this long has to answer first: the network may have gone meanwhile.
        var tryAfter: Duration = .seconds(5)
        var tryTimeout: Duration = .seconds(10)
        /// How long `facts()` waits for the answer to a command.
        var probeTimeout: Duration = .seconds(10)
        /// The clock for the age of a kept connection.
        var now: @Sendable () -> ContinuousClock.Instant = { .now }
        /// Sees each TCP channel before it connects, on its event loop. For tests.
        var onChannel: (@Sendable (any Channel) -> Void)?
    }

    public convenience init(id: String, settings: SFTPSettings, password: String) {
        self.init(id: id, settings: settings, password: password, timings: ConnectionTimings())
    }

    init(id: String, settings: SFTPSettings, password: String, timings: ConnectionTimings) {
        self.id = id
        self.settings = settings
        self.password = password
        self.timings = timings
        readsBack = Mutex(settings.verifiesByReading)
        login = .shared(host: settings.host, username: settings.username)
        pool = SFTPConnectionPool(login: login, idleTimeout: timings.idleTimeout, now: timings.now)
    }

    /// Closes the connections that no call uses now (the destination is changed or stopped).
    public func closeIdleConnections() { pool.closeAll() }

    // MARK: - Destination

    public func upload(
        _ r: UploadRequest,
        resume: Data?,
        saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        try ObjectKey.validate(r.key)
        let finalPath = try path(for: r.key)
        let partialPath = finalPath + ObjectKey.partialSuffix
        let saved = resume.flatMap { try? SFTPResumeState.decode($0) }
        let expectedSHA = r.sha256Hex.lowercased()

        let source = try FileHandle(forReadingFrom: r.localFile)
        defer { try? source.close() }
        let sourceSize = try source.seekToEnd()
        guard sourceSize == UInt64(r.byteCount) else {
            throw DestinationError.misconfigured(
                "\(r.localFile.lastPathComponent) has \(sourceSize) bytes, expected \(r.byteCount).")
        }

        // A read-back keeps saying that everything was sent, so that the caller sees that the call did not hang.
        let allSent: @Sendable (TransferProgress) -> Void = { _ in
            progress(TransferProgress(bytesDone: r.byteCount, bytesTotal: r.byteCount))
        }

        try await withConnection { connection in
            let sftp = connection.sftp

            // A finished object (for example after a lost rename reply) makes this call a no-op.
            if let existing = try await Self.stat(sftp, finalPath) {
                guard existing.size == UInt64(r.byteCount) else { throw DestinationError.remoteFileChanged }
                // Said before the checksum, which takes minutes for a long video: the call did not hang.
                progress(TransferProgress(bytesDone: r.byteCount, bytesTotal: r.byteCount))
                guard try await sha256(of: finalPath, r, on: connection, progress: allSent) == expectedSHA else {
                    throw DestinationError.remoteFileChanged
                }
                return
            }

            let partialSize = try await Self.stat(sftp, partialPath)?.size.map { Int64(clamping: $0) }
            let start = SFTPResumeState.resumeOffset(partialSize: partialSize, saved: saved, byteCount: r.byteCount)

            let file = try await openPartial(sftp, partialPath)
            do {
                connection.bytesMoved += r.byteCount - start
                try await Self.writePipelined(
                    file: file, source: source, start: start, total: r.byteCount,
                    saveResume: saveResume, progress: progress)
                // A `.partial` from an earlier, longer attempt is cut to size; it is ours, so this is no delete.
                if let size = try await file.readAttributes().size, size > UInt64(r.byteCount) {
                    try await file.setAttributes(to: SFTPFileAttributes(size: UInt64(r.byteCount)))
                }
                try await file.close()
            } catch {
                try? await file.close()
                throw error
            }

            guard try await sha256(of: partialPath, r, on: connection, progress: allSent) == expectedSHA else {
                // Write the whole `.partial` again on the next attempt.
                try await saveResume(SFTPResumeState(offset: 0).encoded())
                throw DestinationError.verificationMismatch
            }

            do {
                try await sftp.rename(at: partialPath, to: finalPath)
            } catch {
                // The rename may have happened and only its reply was lost.
                guard let existing = try await Self.stat(sftp, finalPath),
                      existing.size == UInt64(r.byteCount),
                      try await sha256(of: finalPath, r, on: connection, progress: allSent) == expectedSHA
                else { throw error }
            }
            progress(TransferProgress(bytesDone: r.byteCount, bytesTotal: r.byteCount))
        }
    }

    public func verify(_ r: UploadRequest) async throws -> Bool {
        try await verify(r, progress: { _ in })
    }

    public func verify(_ r: UploadRequest, progress: @escaping @Sendable (TransferProgress) -> Void) async throws -> Bool {
        try ObjectKey.validate(r.key)
        let finalPath = try path(for: r.key)
        return try await withConnection { connection in
            guard let attributes = try await Self.stat(connection.sftp, finalPath),
                  attributes.size == UInt64(r.byteCount)
            else { return false }
            return try await sha256(of: finalPath, r, on: connection, progress: progress) == r.sha256Hex.lowercased()
        }
    }

    /// The SHA-256 of a remote file that is known to have the size of `r`: from the server, or of the bytes read back
    /// where the server cannot make one. Nothing is written to this Mac.
    private func sha256(
        of path: String, _ r: UploadRequest, on connection: SFTPConnection,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws -> String {
        if !readsBack.withLock({ $0 }) {
            do {
                return try await connection.sha256(of: path)
            } catch is NoRemoteChecksum {
                readsBack.withLock { $0 = true }
            }
        }
        let file = try await connection.sftp.openFile(filePath: path, flags: .read)
        connection.bytesMoved += r.byteCount
        do {
            var hash = OrderedHash()
            try await Self.readPipelined(file: file, size: r.byteCount) { offset, buffer in
                hash.add(Data(buffer.readableBytesView), at: offset)
                progress(TransferProgress(bytesDone: hash.hashed, bytesTotal: r.byteCount))
            }
            try await file.close()
            return hash.hex()
        } catch {
            try? await file.close()
            throw error
        }
    }

    public func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
        try ObjectKey.validate(key)
        let remotePath = try path(for: key)
        try await withConnection { connection in
            guard let size = try await Self.stat(connection.sftp, remotePath)?.size else {
                throw DestinationError.misconfigured("No object is stored at \(key).")
            }
            let file = try await connection.sftp.openFile(filePath: remotePath, flags: .read)
            connection.bytesMoved += Int64(clamping: size)
            do {
                try await Self.readPipelined(file: file, size: Int64(clamping: size), to: url, progress: progress)
                try await file.close()
            } catch {
                try? await file.close()
                throw error
            }
        }
    }

    public func list(prefix: String) async throws -> [RemoteObject] {
        // Walk only the deepest folder the prefix names fully.
        let folder = prefix.contains("/") ? String(prefix[..<prefix.lastIndex(of: "/")!]) : ""
        try ObjectKey.validateRoot(folder)
        let start = folder.isEmpty ? try rootPath() : try path(for: folder)
        return try await withConnection { connection in
            guard try await Self.stat(connection.sftp, start) != nil else { return [] }
            var objects: [RemoteObject] = []
            var pending: [(path: String, key: String)] = [(start, folder)]
            while let (directory, keyPrefix) = pending.popLast() {
                connection.listedFolders += 1
                for entry in try await connection.sftp.listDirectory(atPath: directory).flatMap(\.components) {
                    let name = entry.filename
                    guard name != ".", name != "..", name != ".zfs" else { continue }
                    let key = keyPrefix.isEmpty ? name : keyPrefix + "/" + name
                    if Self.isDirectory(entry) {
                        if key.hasPrefix(prefix) || prefix.hasPrefix(key + "/") {
                            pending.append((directory + "/" + name, key))
                        }
                    } else if key.hasPrefix(prefix), !name.hasSuffix(ObjectKey.partialSuffix) {
                        objects.append(RemoteObject(key: key, size: Int64(clamping: entry.attributes.size ?? 0)))
                    }
                }
            }
            return objects.sorted { $0.key < $1.key }
        }
    }

    /// Always logs in again: a connection that is still open says nothing about the password.
    public func checkConnection() async throws {
        let root = try rootPath()
        try await withConnection(new: true) { connection in
            // Creates the root folder on first use. SSH commands are not probed here: a probe needs a file
            // that is known to exist, and RollSync never leaves files it cannot remove. `verify` reports a
            // failing `sha256sum` as `DestinationError.unreachable`.
            if try await Self.stat(connection.sftp, root) == nil {
                try await Self.makeParentDirectories(connection.sftp, of: root + "/x")
            }
        }
    }

    /// Whether the server makes checksums: asked for a file of this backup, or for an empty one.
    public func facts(deleteLock: Bool?) async -> PlaceFacts {
        guard let root = try? rootPath() else { return PlaceFacts() }
        let known = try? await list(prefix: probePrefix).first
        let path = known.map { ObjectKey.join(root, $0.key) } ?? "/dev/null"
        // A server that only knows SFTP can take the command and never answer.
        let answer = await withTaskGroup(of: PlaceFacts?.self) { group in
            group.addTask {
                do {
                    return try await self.withConnection { connection in
                        do {
                            _ = try await connection.sha256(of: path)
                            return PlaceFacts(verifiesByReading: false)
                        } catch is NoRemoteChecksum {
                            return PlaceFacts(verifiesByReading: true)
                        }
                    }
                } catch {
                    return nil
                }
            }
            group.addTask {
                try? await Task.sleep(for: self.timings.probeTimeout)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        return answer ?? PlaceFacts(answersNoCommands: true)
    }

    /// True when the root folder exists. Unlike `checkConnection`, it never creates anything, so a mistyped
    /// root reads as missing. Same connection rules as every call: host-key check, cancellable, and inside the
    /// connection limit.
    public func rootExists() async throws -> Bool {
        let root = try rootPath()
        return try await withConnection { connection in
            guard let attributes = try await Self.stat(connection.sftp, root) else { return false }
            guard let permissions = attributes.permissions else { return true }
            return permissions & 0o170000 == 0o040000
        }
    }

    public func realPath(of root: String) async throws -> String? {
        try ObjectKey.validateRoot(root)
        var root = root
        while root.count > 1 && root.hasSuffix("/") { root.removeLast() }
        let path = root.isEmpty ? "." : root
        return try await withConnection { connection in
            // A folder that is not there yet can be an error here.
            if let real = try? await connection.sftp.getRealPath(atPath: path), real.hasPrefix("/") { return real }
            if path.hasPrefix("/") { return path }
            let home = try await connection.sftp.getRealPath(atPath: ".")
            guard home.hasPrefix("/") else { return nil }
            return path == "." ? home : ObjectKey.join(home, path)
        }
    }

    // MARK: - Pause and delete

    /// Removes `<key>` and its `.partial`. A missing file is success; a refused remove throws `.accessDenied`.
    public func delete(key: String) async throws {
        try ObjectKey.validate(key)
        let finalPath = try path(for: key)
        try await withConnection { connection in
            for path in [finalPath, finalPath + ObjectKey.partialSuffix] {
                do {
                    try await connection.sftp.remove(at: path)
                } catch let status as SFTPMessage.Status where status.errorCode == .noSuchFile {
                    continue
                } catch let status as SFTPMessage.Status where status.errorCode == .permissionDenied {
                    throw DestinationError.accessDenied
                }
            }
        }
    }

    // MARK: - Paths

    private func rootPath() throws -> String {
        try ObjectKey.validateRoot(settings.rootPath)
        var root = settings.rootPath
        while root.count > 1 && root.hasSuffix("/") { root.removeLast() }
        return root.isEmpty ? "." : root
    }

    private func path(for key: String) throws -> String {
        ObjectKey.join(try rootPath(), key)
    }

    // MARK: - Connection

    /// Runs `body` with a connection that no other call uses: one that is still open, or a new one.
    ///
    /// - Holds one permit of `connectionLimit` per SSH connection for the whole call (two when `sshPort` differs
    ///   from `sftpPort`), and a slot of the login for each one until it is closed (`SFTPLogin`).
    /// - After a success the connection is kept for the next call. After any error it is closed.
    /// - Citadel requests have no timeout and ignore task cancellation. A cancellation handler therefore closes
    ///   the TCP channels; Citadel then fails every pending request, and the call throws `CancellationError`.
    ///   This makes engine timeouts (task cancellation) work even on a half-open connection.
    /// - `new`: logs in again even when a connection is open.
    private func withConnection<T>(new: Bool = false, _ body: (SFTPConnection) async throws -> T) async throws -> T {
        try await connectionLimit.withPermits(connectionsPerCall) {
            let closer = ChannelCloser()
            var slots = 0
            let (connection, result) = try await withTaskCancellationHandler {
                do {
                    let connection = try await checkOut(new: new, closer: closer, slots: &slots)
                    return (connection, try await body(connection))
                } catch {
                    // Closed before the slot and the permit are free, so the next call never opens one too many.
                    await closer.closeAll()
                    login.free(slots)
                    if Task.isCancelled { throw CancellationError() }
                    throw Self.map(error)
                }
            } onCancel: {
                closer.cancel()
            }
            if connection.isReusable { pool.put(connection) } else {
                await connection.close()
                login.free(slots)
            }
            return result
        }
    }

    private var connectionsPerCall: Int { settings.sshPort == settings.sftpPort ? 1 : 2 }

    /// `slots`: how many slots of the login the call has, also when this throws.
    private func checkOut(new: Bool, closer: ChannelCloser, slots: inout Int) async throws -> SFTPConnection {
        while let (connection, idle) = pool.take() {
            slots = connection.slots
            if !new {
                try connection.register(with: closer)
                if idle < timings.tryAfter { return connection }
                if await answers(connection) { return connection }
            }
            await connection.close()
            login.free(slots)
            slots = 0
            try Task.checkCancellation()
            if new { break }
        }
        try await login.makeRoom(for: connectionsPerCall)
        slots = connectionsPerCall
        return try await open(closer: closer)
    }

    /// True when the server answers on a connection that was not used for a while. Any answer will do.
    private func answers(_ connection: SFTPConnection) async -> Bool {
        let timeout = Task { [timings] in
            try await Task.sleep(for: timings.tryTimeout)
            connection.closeNow()
        }
        defer { timeout.cancel() }
        do {
            _ = try await connection.sftp.getAttributes(at: rootPath())
            return true
        } catch {
            return error is SFTPMessage.Status
        }
    }

    private func open(closer: ChannelCloser) async throws -> SFTPConnection {
        let (ssh, channel) = try await connect(port: settings.sftpPort, closer: closer)
        let sftp = try await ssh.openSFTP()
        guard connectionsPerCall > 1 else {
            return SFTPConnection(ssh: ssh, sftp: sftp, commandSSH: nil, channels: [channel])
        }
        let (commandSSH, commandChannel) = try await connect(port: settings.sshPort, closer: closer)
        return SFTPConnection(ssh: ssh, sftp: sftp, commandSSH: commandSSH, channels: [channel, commandChannel])
    }

    /// Logs in to the server that the user trusts. Every call that needs a password goes through here.
    private func connect(port: Int, closer: ChannelCloser) async throws -> (SSHClient, any Channel) {
        guard let trusted = settings.hostPublicKey else { throw DestinationError.serverNotTrusted }
        return try await connect(port: port, closer: closer, check: HostKeyCheck(trusted: trusted), secret: password)
    }

    /// Connects on a TCP channel that this destination owns, so it can be closed on cancel. The login follows only when
    /// `check` accepts the server.
    private func connect(
        port: Int, closer: ChannelCloser, check: HostKeyCheck, secret: String
    ) async throws -> (SSHClient, any Channel) {
        let clientSettings = SSHClientSettings(
            host: settings.host,
            port: port,
            authenticationMethod: { [username = settings.username] in
                .passwordBased(username: username, password: secret)
            },
            hostKeyValidator: .custom(check))
        do {
            let (host, onChannel) = (settings.host, timings.onChannel)
            // Citadel's handshake ignores a closed channel until its 10 s login timeout, so the connect runs in
            // its own task and the caller stops waiting as soon as it is cancelled. A client that arrives late is
            // closed.
            let client = try await raceCancellation {
                let channel = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
                    .connectTimeout(.seconds(30))
                    .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
                    .channelInitializer { channel in
                        channel.eventLoop.makeCompletedFuture {
                            // From its start: a cancelled call also ends a connect that waits, and nothing connects later.
                            try closer.register([channel])
                            onChannel?(channel)
                            try channel.pipeline.syncOperations.addHandler(EarlyBytes())
                        }
                    }
                    .connect(host: host, port: port)
                    .get()
                // Citadel adds its handlers with `syncOperations`, which must run on the channel's event loop. A
                // task executor preference makes Citadel's nonisolated `connect(on:settings:)` run there.
                return try await withTaskExecutorPreference(EventLoopTaskExecutor(channel.eventLoop)) {
                    UncheckedSendable((try await SSHClient.connect(on: channel, settings: clientSettings), channel))
                }
            } discardLateResult: { late in
                try? await late.value.0.close()
            }
            return client.value
        } catch {
            if Task.isCancelled { throw CancellationError() }
            if check.refusedServer { throw DestinationError.serverKeyChanged }
            throw Self.map(error)
        }
    }

    /// Connects once and returns the server's host key as an OpenSSH public key line (`ssh-ed25519 AAAA…`).
    ///
    /// Use it for trust on first use: show the key, and save it in `SFTPSettings.hostPublicKey` only after
    /// the user trusts it. The connection ends right after the key exchange, before authentication: no user
    /// name or password is sent.
    public func fetchHostKey() async throws -> String {
        let check = HostKeyCheck.onlyReading
        return try await connectionLimit.withPermits(1) {
            try await login.makeRoom(for: 1)
            defer { login.free(1) }
            let channels = ChannelCloser()
            return try await withTaskCancellationHandler {
                do {
                    _ = try await connect(port: settings.sftpPort, closer: channels, check: check, secret: "")
                } catch {
                    await channels.closeAll()
                    if Task.isCancelled { throw CancellationError() }
                    guard check.presentedKey != nil else { throw error }
                }
                await channels.closeAll()
                guard let key = check.presentedKey else {
                    throw DestinationError.unreachable("The SFTP server presented no host key.")
                }
                return key
            } onCancel: {
                channels.cancel()
            }
        }
    }

    static func map(_ error: Error) -> Error {
        switch error {
        case is DestinationError, is CancellationError:
            return error
        case SSHClientError.allAuthenticationOptionsFailed, is AuthenticationFailed:
            return DestinationError.authenticationFailed
        case is InvalidHostKey, is HostKeyMismatch:
            return DestinationError.serverKeyChanged
        case let status as SFTPMessage.Status where status.errorCode == .permissionDenied:
            return DestinationError.misconfigured("The SFTP server denied access: \(status.message)")
        case let status as SFTPMessage.Status:
            return DestinationError.unreachable("SFTP error: \(status.message)")
        default:
            return DestinationError.unreachable(String(describing: error))
        }
    }

    // MARK: - SFTP helpers

    /// `stat`, or `nil` when the path does not exist.
    static func stat(_ sftp: SFTPClient, _ path: String) async throws -> SFTPFileAttributes? {
        do {
            return try await sftp.getAttributes(at: path)
        } catch let status as SFTPMessage.Status where status.errorCode == .noSuchFile {
            return nil
        }
    }

    static func isDirectory(_ entry: SFTPPathComponent) -> Bool {
        if let permissions = entry.attributes.permissions {
            return permissions & 0o170000 == 0o040000
        }
        return entry.longname.hasPrefix("d")
    }

    /// Opens `<key>.partial` for writing, and makes the folders above it first when they are not known. A folder
    /// that somebody removed meanwhile is made again.
    private func openPartial(_ sftp: SFTPClient, _ path: String) async throws -> SFTPFile {
        let folder = path.lastIndex(of: "/").map { String(path[..<$0]) } ?? ""
        func open() async throws -> SFTPFile { try await sftp.openFile(filePath: path, flags: [.write, .create]) }
        if knownFolders.withLock({ $0.contains(folder) }) {
            do {
                return try await open()
            } catch let status as SFTPMessage.Status where status.errorCode == .noSuchFile {
                knownFolders.withLock { $0 = [] }
            }
        }
        try await Self.makeParentDirectories(sftp, of: path)
        let file = try await open()
        knownFolders.withLock { _ = $0.insert(folder) }
        return file
    }

    /// Creates every missing folder above `path`.
    static func makeParentDirectories(_ sftp: SFTPClient, of path: String) async throws {
        let components = path.split(separator: "/").dropLast()
        var current = path.hasPrefix("/") ? "" : "."
        for component in components {
            current = current == "." ? String(component) : current + "/" + component
            if try await stat(sftp, current) != nil { continue }
            do {
                try await sftp.createDirectory(atPath: current)
            } catch {
                // Another upload may have made it in the meantime.
                guard try await stat(sftp, current) != nil else { throw error }
            }
        }
    }

    /// Writes `[start, total)` of `source` with up to `maxWritesInFlight` requests outstanding.
    ///
    /// The window is anchored at the acknowledged contiguous offset, so nothing is ever written beyond
    /// `contiguous + maxWritesInFlight × writeSize`. `SFTPResumeState.resumeOffset` relies on that bound.
    static func writePipelined(
        file: SFTPFile,
        source: FileHandle,
        start: Int64,
        total: Int64,
        saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        let handle = UncheckedSendable(file)
        try source.seek(toOffset: UInt64(start))
        var reader = BlockReader(handle: source)
        let window = Int64(maxWritesInFlight * writeSize)
        progress(TransferProgress(bytesDone: start, bytesTotal: total))

        try await withThrowingTaskGroup(of: (offset: Int64, length: Int).self) { group in
            var next = start
            var contiguous = start
            var lastSaved = start
            var lastSavedAt: ContinuousClock.Instant?
            var finished: [Int64: Int] = [:]
            while contiguous < total {
                while next < total && next < contiguous + window {
                    try Task.checkCancellation()
                    let length = Int(min(Int64(writeSize), total - next))
                    let buffer = ByteBuffer(bytes: try reader.read(exactly: length))
                    let offset = next
                    group.addTask {
                        try await handle.value.write(buffer, at: UInt64(offset))
                        return (offset, length)
                    }
                    next += Int64(length)
                }
                guard let done = try await group.next() else { break }
                finished[done.offset] = done.length
                while let length = finished.removeValue(forKey: contiguous) {
                    contiguous += Int64(length)
                }
                progress(TransferProgress(bytesDone: contiguous, bytesTotal: total))
                let mayWait = lastSavedAt.map { ContinuousClock.now - $0 < saveGap } ?? false
                if (contiguous - lastSaved >= saveInterval && !mayWait) || contiguous == total {
                    try await saveResume(SFTPResumeState(offset: contiguous).encoded())
                    lastSaved = contiguous
                    lastSavedAt = .now
                }
            }
        }
    }

    /// Reads `[0, size)` into `url`.
    static func readPipelined(
        file: SFTPFile, size: Int64, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(fd) }
        var done: Int64 = 0
        try await readPipelined(file: file, size: size) { offset, buffer in
            try buffer.withUnsafeReadableBytes { raw in
                var written = 0
                while written < raw.count {
                    let n = pwrite(fd, raw.baseAddress! + written, raw.count - written, off_t(offset) + off_t(written))
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    written += n
                }
            }
            done += Int64(buffer.readableBytes)
            progress(TransferProgress(bytesDone: done, bytesTotal: size))
        }
        guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    /// Reads `[0, size)` with up to `maxReadsInFlight` requests outstanding. The pieces come in any order, but never
    /// from further than twice that window after the first one that is missing.
    static func readPipelined(
        file: SFTPFile, size: Int64, take: (_ offset: Int64, _ data: ByteBuffer) throws -> Void
    ) async throws {
        let handle = UncheckedSendable(file)
        let window = Int64(2 * maxReadsInFlight * readSize)

        try await withThrowingTaskGroup(of: (offset: Int64, requested: Int, data: ByteBuffer).self) { group in
            var queue: [(offset: Int64, length: Int)] = []
            var next: Int64 = 0
            var inFlight = 0
            /// Everything before this offset came in.
            var contiguous: Int64 = 0
            var ahead: [Int64: Int] = [:]
            func refill() {
                while inFlight < maxReadsInFlight {
                    let request: (offset: Int64, length: Int)
                    if let retry = queue.popLast() {
                        request = retry
                    } else if next < size, next < contiguous + window {
                        request = (next, Int(min(Int64(readSize), size - next)))
                        next += Int64(request.length)
                    } else {
                        return
                    }
                    group.addTask {
                        let data = try await handle.value.read(from: UInt64(request.offset), length: UInt32(request.length))
                        return (request.offset, request.length, data)
                    }
                    inFlight += 1
                }
            }
            refill()
            while let result = try await group.next() {
                inFlight -= 1
                let count = result.data.readableBytes
                guard count > 0 else {
                    throw DestinationError.unreachable("The remote file ended before \(size) bytes.")
                }
                try take(result.offset, result.data)
                ahead[result.offset] = count
                while let length = ahead.removeValue(forKey: contiguous) { contiguous += Int64(length) }
                if count < result.requested {
                    // Servers may return short reads; fetch the rest.
                    queue.append((result.offset + Int64(count), result.requested - count))
                }
                try Task.checkCancellation()
                refill()
            }
        }
    }
}

/// Wraps a value that is safe to share by construction but not marked `Sendable`.
/// `SFTPFile` is used concurrently only through `write`/`read`, which Citadel serialises on the channel's event loop
/// and matches by request id.
struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

/// Reads a file sequentially in 1 MiB blocks and hands out exact-size pieces.
struct BlockReader {
    let handle: FileHandle
    private var buffer = Data()
    private var position = 0

    init(handle: FileHandle) {
        self.handle = handle
    }

    mutating func read(exactly count: Int) throws -> Data {
        if buffer.count - position < count {
            buffer = buffer.subdata(in: position..<buffer.count)
            position = 0
            while buffer.count < count {
                guard let block = try handle.read(upToCount: 1 << 20), !block.isEmpty else {
                    throw DestinationError.misconfigured("The local file ended early.")
                }
                buffer.append(block)
            }
        }
        let piece = buffer.subdata(in: position..<(position + count))
        position += count
        return piece
    }
}

/// Accepts only the server with the trusted key, and records the key that a server shows. There is no check that accepts
/// every server: a login needs a trusted key, and `onlyReading` ends the handshake before the login.
final class HostKeyCheck: NIOSSHClientServerAuthenticationDelegate, Sendable {
    /// Nil: the key is only read.
    private let trusted: NIOSSHPublicKey?
    private let state = Mutex<(presented: String?, refused: Bool)>((nil, false))

    private init(key: NIOSSHPublicKey?) { trusted = key }

    /// Records the key and refuses the server, so nothing can be sent to it.
    static var onlyReading: HostKeyCheck { HostKeyCheck(key: nil) }

    convenience init(trusted line: String) throws {
        do {
            self.init(key: try NIOSSHPublicKey(openSSHPublicKey: line.trimmingCharacters(in: .whitespacesAndNewlines)))
        } catch {
            throw DestinationError.misconfigured("The saved SFTP host key is not a valid OpenSSH public key.")
        }
    }

    /// The key the server presented, as an OpenSSH public key line.
    var presentedKey: String? { state.withLock { $0.presented } }
    /// The server showed another key than the trusted one.
    var refusedServer: Bool { state.withLock { $0.refused } }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let isTrusted = hostKey == trusted
        state.withLock { $0 = (String(openSSHPublicKey: hostKey), trusted != nil && !isTrusted) }
        if isTrusted {
            validationCompletePromise.succeed(())
        } else if trusted == nil {
            validationCompletePromise.fail(HostKeyCaptured())
        } else {
            validationCompletePromise.fail(HostKeyMismatch())
        }
    }
}

/// Ends a handshake on purpose after the host key was recorded (`HostKeyCheck.onlyReading`).
struct HostKeyCaptured: Error {}

/// Runs `operation` in its own task and returns its result, or throws `CancellationError` as soon as the caller
/// is cancelled, without waiting for `operation`. A result that arrives after that goes to `discardLateResult`.
func raceCancellation<T: Sendable>(
    _ operation: @escaping @Sendable () async throws -> T,
    discardLateResult: @escaping @Sendable (T) async -> Void
) async throws -> T {
    let race = Race<T>()
    let task = Task {
        let result: Result<T, Error>
        do { result = .success(try await operation()) } catch { result = .failure(error) }
        if !race.finish(result), case .success(let value) = result {
            await discardLateResult(value)
        }
    }
    return try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { race.install($0) }
    } onCancel: {
        _ = race.finish(.failure(CancellationError()))
        task.cancel()
    }
}

/// The first of a result and a cancellation wins; the continuation is resumed exactly once.
private final class Race<T: Sendable>: Sendable {
    private struct State {
        var continuation: CheckedContinuation<T, Error>?
        var pending: Result<T, Error>?
        var decided = false
    }
    private let state = Mutex(State())

    func install(_ continuation: CheckedContinuation<T, Error>) {
        let ready: Result<T, Error>? = state.withLock { state in
            if let pending = state.pending { return pending }
            state.continuation = continuation
            return nil
        }
        if let ready { continuation.resume(with: ready) }
    }

    /// Returns `false` when another outcome won already.
    func finish(_ result: Result<T, Error>) -> Bool {
        let action: (won: Bool, continuation: CheckedContinuation<T, Error>?) = state.withLock { state in
            guard !state.decided else { return (false, nil) }
            state.decided = true
            if let continuation = state.continuation {
                state.continuation = nil
                return (true, continuation)
            }
            state.pending = result
            return (true, nil)
        }
        action.continuation?.resume(with: result)
        return action.won
    }
}

/// A task executor that runs jobs on one NIO event loop.
final class EventLoopTaskExecutor: TaskExecutor, Sendable {
    private let eventLoop: any EventLoop

    init(_ eventLoop: any EventLoop) {
        self.eventLoop = eventLoop
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        let executor = asUnownedTaskExecutor()
        eventLoop.execute {
            job.runSynchronously(on: executor)
        }
    }
}

/// The error `HostKeyCheck` fails the key exchange with.
struct HostKeyMismatch: Error {}

/// Holds what the server sends before the SSH handler is in the pipeline.
///
/// Citadel adds its handlers after the TCP connect. A server greets at once, and on a busy Mac the greeting can come
/// first: nobody would read it, and the login would wait until it times out. The SSH handler sends its own greeting as
/// soon as it is added, so the first write says that it is there.
final class EarlyBytes: ChannelDuplexHandler {
    typealias InboundIn = ByteBuffer
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    /// Nil once the SSH handler reads for itself.
    private var held: [NIOAny]? = []

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if held != nil { held?.append(data) } else { context.fireChannelRead(data) }
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        context.write(data, promise: promise)
        guard held != nil else { return }
        // Not from inside the write: the SSH handler is still being added.
        let bound = NIOLoopBound((self, context), eventLoop: context.eventLoop)
        context.eventLoop.execute {
            let (handler, context) = bound.value
            handler.release(context)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        release(context)
        context.fireChannelInactive()
    }

    private func release(_ context: ChannelHandlerContext) {
        guard let bytes = held else { return }
        held = nil
        guard !bytes.isEmpty else { return }
        for data in bytes { context.fireChannelRead(data) }
        context.fireChannelReadComplete()
    }
}

/// Holds the TCP channels of one call so a cancellation can close them from any thread.
final class ChannelCloser: Sendable {
    private let state = Mutex<(channels: [Channel], cancelled: Bool)>(([], false))

    /// Adds the channels of a connection. If the call was already cancelled, closes them and throws `CancellationError`.
    func register(_ channels: [Channel]) throws {
        let cancelled = state.withLock { state -> Bool in
            // Also when it is too late: `closeAll` waits for them.
            state.channels += channels
            return state.cancelled
        }
        guard cancelled else { return }
        for channel in channels { channel.close(promise: nil) }
        throw CancellationError()
    }

    func cancel() {
        let channels = state.withLock { state -> [Channel] in
            state.cancelled = true
            return state.channels
        }
        for channel in channels { channel.close(promise: nil) }
    }

    /// Ends the call: closes its channels and waits until they are closed. A channel that comes later is refused.
    func closeAll() async {
        cancel()
        for channel in state.withLock({ $0.channels }) { try? await channel.closeFuture.get() }
    }
}
