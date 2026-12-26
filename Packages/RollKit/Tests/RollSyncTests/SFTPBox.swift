import Crypto
import Foundation
import NIOCore
import NIOPosix
@preconcurrency import NIOSSH
import Synchronization
@testable import RollSync

/// An SSH server with SFTP and `sha256sum` that behaves like a Storage Box: a missing file gets "no such file", a
/// rename never replaces a file, and the files are real files in a temporary folder. It counts connections and
/// logins, and a test can delay, refuse, swallow or cut off any request (`onRequest`).
final class SFTPBox: @unchecked Sendable {
    struct Request: Sendable {
        enum Kind: String, Sendable {
            case open, close, read, write, stat, setSize, mkdir, remove, rename, list, exec, other
        }
        var kind: Kind
        /// The path, or the command of an `exec`.
        var path = ""
        var offset: UInt64 = 0
        /// The number of the TCP connection, from 1.
        var connection = 0
    }

    enum Answer: Sendable {
        case normal
        /// Does nothing and says nothing.
        case silence
        /// Does the request and says nothing.
        case doInSilence
        /// Closes the TCP connection without doing the request.
        case cut
        /// Does the request, but closes the TCP connection instead of the reply.
        case doAndCut
        /// SFTP status code, or the exit code of a command.
        case fail(UInt32)
        /// The server allows no commands: it refuses the request itself. Only for `exec`.
        case refuse
    }

    struct Log: Sendable {
        var connections = 0
        var open = 0
        var mostOpen = 0
        var logins = 0
        var refusedLogins = 0
        var requests: [Request] = []
        /// The most bytes of writes on one connection that had no reply yet.
        var mostUnanswered = 0
    }

    let port: Int
    let root: URL
    let hostKeyLine: String
    private let listener: any Channel
    private let shared: Shared
    /// The connections as the destinations see them. The server hears of a close a moment later, so `log.mostOpen` can be too high.
    let client = ClientChannels()

    fileprivate final class Shared: Sendable {
        struct State {
            var log = Log()
            var channels: [Int: any Channel] = [:]
            var answer: @Sendable (Request) -> Answer = { _ in .normal }
            var delay: TimeAmount = .zero
            var password = "pw"
            var home: String?
        }
        let root: URL
        let state = Mutex(State())
        init(root: URL) { self.root = root }

        func note(_ request: Request) -> (Answer, TimeAmount) {
            let answer = state.withLock { state -> @Sendable (Request) -> Answer in
                state.log.requests.append(request)
                return state.answer
            }
            return (answer(request), state.withLock { $0.delay })
        }
    }

    private init(port: Int, root: URL, hostKey: NIOSSHPrivateKey, listener: any Channel, shared: Shared) {
        self.port = port
        self.root = root
        hostKeyLine = String(openSSHPublicKey: hostKey.publicKey)
        self.listener = listener
        self.shared = shared
    }

    static func start() async throws -> SFTPBox {
        let root = try TestFiles.makeTempDirectory()
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        let shared = Shared(root: root)
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let number = shared.state.withLock { state -> Int in
                        state.log.connections += 1
                        state.log.open += 1
                        state.log.mostOpen = max(state.log.mostOpen, state.log.open)
                        state.channels[state.log.connections] = channel
                        return state.log.connections
                    }
                    channel.closeFuture.whenComplete { _ in
                        shared.state.withLock { state in
                            state.log.open -= 1
                            state.channels[number] = nil
                        }
                    }
                    var configuration = SSHServerConfiguration(hostKeys: [hostKey], userAuthDelegate: Login(shared))
                    // The channel window of OpenSSH.
                    configuration.maximumPacketSize = 2 << 20
                    let ssh = NIOSSHHandler(role: .server(configuration), allocator: channel.allocator) { child, _ in
                        child.eventLoop.makeCompletedFuture {
                            try child.pipeline.syncOperations.addHandler(
                                Session(shared: shared, connection: number, tcp: channel))
                        }
                    }
                    try channel.pipeline.syncOperations.addHandlers([ssh, IgnoreErrors()])
                }
            }
            .bind(host: "127.0.0.1", port: 0)
            .get()
        return SFTPBox(port: listener.localAddress!.port!, root: root, hostKey: hostKey, listener: listener, shared: shared)
    }

    // MARK: What a test does

    var log: Log { shared.state.withLock { $0.log } }
    func count(_ kind: Request.Kind) -> Int { log.requests.filter { $0.kind == kind }.count }
    func onRequest(_ answer: @escaping @Sendable (Request) -> Answer) { shared.state.withLock { $0.answer = answer } }
    /// Every reply comes this much later (the way to the server and back).
    func setDelay(_ delay: TimeAmount) { shared.state.withLock { $0.delay = delay } }
    func setPassword(_ password: String) { shared.state.withLock { $0.password = password } }
    /// From now on the server says the full path of a folder, below this one. Before, it repeats the question.
    func setHome(_ home: String) { shared.state.withLock { $0.home = home } }
    /// Cuts every connection, like a network that goes away.
    func cutAll() {
        let channels = shared.state.withLock { Array($0.channels.values) }
        for channel in channels { Self.cut(channel) }
    }

    /// Ends the sending side first. A close with unread bytes sends only a reset, and the loopback of macOS loses it now
    /// and then: the client then waits on a connection that is gone. (The watchdog of the engine ends such a call.)
    fileprivate static func cut(_ channel: any Channel) {
        channel.close(mode: .output, promise: nil)
        channel.eventLoop.scheduleTask(in: .milliseconds(100)) { channel.close(promise: nil) }
    }

    /// A login of its own for each box, because the places of one login share their limit.
    func settings() -> SFTPSettings {
        SFTPSettings(
            host: "127.0.0.1", sftpPort: port, sshPort: port, username: "u\(port)", rootPath: "roll", hostPublicKey: hostKeyLine)
    }

    func destination(id: String = "sftp", timings: SFTPDestination.ConnectionTimings = .init()) -> SFTPDestination {
        var timings = timings
        timings.onChannel = { [client] in client.add($0) }
        return SFTPDestination(id: id, settings: settings(), password: "pw", timings: timings)
    }

    /// The local file behind an object key.
    func file(_ key: String) -> URL { root.appendingPathComponent("roll/" + key) }

    func stop() {
        listener.close(promise: nil)
        cutAll()
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Server parts

    private final class Login: NIOSSHServerUserAuthenticationDelegate, Sendable {
        let shared: Shared
        init(_ shared: Shared) { self.shared = shared }
        var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods { .password }
        func requestReceived(
            request: NIOSSHUserAuthenticationRequest, responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
        ) {
            guard case .password(let offered) = request.request else { return responsePromise.succeed(.failure) }
            let ok = shared.state.withLock { state -> Bool in
                let ok = offered.password == state.password
                if ok { state.log.logins += 1 } else { state.log.refusedLogins += 1 }
                return ok
            }
            responsePromise.succeed(ok ? .success : .failure)
        }
    }

    private final class IgnoreErrors: ChannelInboundHandler {
        typealias InboundIn = Any
        func errorCaught(context: ChannelHandlerContext, error: any Error) { context.close(promise: nil) }
    }

    /// One SSH channel: the SFTP subsystem or one command. Runs on the event loop of its connection.
    private final class Session: ChannelInboundHandler {
        typealias InboundIn = SSHChannelData
        typealias OutboundOut = SSHChannelData

        let shared: Shared
        let connection: Int
        let tcp: any Channel
        var input = ByteBuffer()
        var handles: [UInt32: (path: String, fd: Int32, listing: [String]?)] = [:]
        var nextHandle: UInt32 = 0
        var unanswered = 0

        init(shared: Shared, connection: Int, tcp: any Channel) {
            self.shared = shared
            self.connection = connection
            self.tcp = tcp
        }

        func handlerRemoved(context: ChannelHandlerContext) {
            for handle in handles.values where handle.fd >= 0 { Darwin.close(handle.fd) }
            handles = [:]
        }

        func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
            switch event {
            case is SSHChannelRequestEvent.SubsystemRequest:
                context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
            case let request as SSHChannelRequestEvent.ExecRequest:
                run(request.command, context: context)
            case let event as ChannelEvent where event == .inputClosed:
                context.close(promise: nil)
            default:
                break
            }
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            guard case .byteBuffer(var buffer) = unwrapInboundIn(data).data else { return }
            input.writeBuffer(&buffer)
            while let length = input.getInteger(at: input.readerIndex, as: UInt32.self),
                  input.readableBytes >= 4 + Int(length) {
                input.moveReaderIndex(forwardBy: 4)
                var packet = input.readSlice(length: Int(length))!
                handle(&packet, context: context)
            }
            input.discardReadBytes()
        }

        private func run(_ command: String, context: ChannelHandlerContext) {
            let (answer, delay) = shared.note(Request(kind: .exec, path: command, connection: connection))
            let path = command.split(separator: " ").last.map(String.init) ?? ""
            var output: String?
            var code = 0
            if case .refuse = answer {
                context.triggerUserOutboundEvent(ChannelFailureEvent(), promise: nil)
                return context.flush()
            }
            context.triggerUserOutboundEvent(ChannelSuccessEvent(), promise: nil)
            switch answer {
            case .refuse: return
            case .silence, .doInSilence: return
            case .cut, .doAndCut: return SFTPBox.cut(tcp)
            case .fail(let status): code = Int(status)
            case .normal:
                if command.hasPrefix("sha256sum "), let data = try? Data(contentsOf: local(path)) {
                    output = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() + "  \(path)\n"
                } else {
                    code = 1
                }
            }
            let bound = NIOLoopBound(context, eventLoop: context.eventLoop)
            context.eventLoop.scheduleTask(in: delay) { [output, code] in
                let context = bound.value
                guard context.channel.isActive else { return }
                if let output {
                    let data = SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(string: output)))
                    context.writeAndFlush(NIOAny(data), promise: nil)
                }
                context.triggerUserOutboundEvent(SSHChannelRequestEvent.ExitStatus(exitStatus: code), promise: nil)
                context.close(promise: nil)
            }
        }

        private func local(_ path: String) -> URL { shared.root.appendingPathComponent(path) }

        // MARK: SFTP, version 3

        private func handle(_ packet: inout ByteBuffer, context: ChannelHandlerContext) {
            let type = packet.readInteger(as: UInt8.self)!
            if type == 1 {
                var body = ByteBuffer()
                body.writeInteger(UInt32(3))
                return send(2, id: nil, body, context: context, delay: .zero)
            }
            let id = packet.readInteger(as: UInt32.self)!
            var request = Request(kind: .other, connection: connection)
            var work: () -> (UInt8, ByteBuffer) = { Self.status(8) }
            var size = 0
            switch type {
            case 3:  // open
                let path = packet.sftpString(), flags = packet.readInteger(as: UInt32.self)!
                (request.kind, request.path) = (.open, path)
                work = { self.open(path, flags: flags) }
            case 4:  // close
                let handle = packet.sftpHandle()
                (request.kind, request.path) = (.close, handles[handle]?.path ?? "")
                work = {
                    if let old = self.handles.removeValue(forKey: handle), old.fd >= 0 { Darwin.close(old.fd) }
                    return Self.status(0)
                }
            case 5:  // read
                let handle = packet.sftpHandle(), offset = packet.readInteger(as: UInt64.self)!
                let length = Int(packet.readInteger(as: UInt32.self)!)
                (request.kind, request.path, request.offset) = (.read, handles[handle]?.path ?? "", offset)
                work = {
                    guard let fd = self.handles[handle]?.fd else { return Self.status(4) }
                    var bytes = [UInt8](repeating: 0, count: length)
                    let count = pread(fd, &bytes, length, off_t(offset))
                    guard count > 0 else { return Self.status(1) }
                    var body = ByteBuffer()
                    body.writeInteger(UInt32(count))
                    body.writeBytes(bytes.prefix(count))
                    return (103, body)
                }
            case 6:  // write
                let handle = packet.sftpHandle(), offset = packet.readInteger(as: UInt64.self)!
                let length = Int(packet.readInteger(as: UInt32.self)!)
                let bytes = packet.readBytes(length: length)!
                size = length
                (request.kind, request.path, request.offset) = (.write, handles[handle]?.path ?? "", offset)
                work = {
                    guard let fd = self.handles[handle]?.fd else { return Self.status(4) }
                    return Self.status(pwrite(fd, bytes, length, off_t(offset)) == length ? 0 : 4)
                }
            case 7, 17:  // lstat, stat
                let path = packet.sftpString()
                (request.kind, request.path) = (.stat, path)
                work = { self.answerStat(path) }
            case 10:  // fsetstat (only the size)
                let handle = packet.sftpHandle(), flags = packet.readInteger(as: UInt32.self)!
                let newSize = flags & 1 == 1 ? packet.readInteger(as: UInt64.self)! : 0
                (request.kind, request.path, request.offset) = (.setSize, handles[handle]?.path ?? "", newSize)
                work = { Self.status(ftruncate(self.handles[handle]?.fd ?? -1, off_t(newSize)) == 0 ? 0 : 4) }
            case 11:  // opendir
                let path = packet.sftpString()
                (request.kind, request.path) = (.list, path)
                work = {
                    guard let names = try? FileManager.default.contentsOfDirectory(atPath: self.local(path).path) else {
                        return Self.status(2)
                    }
                    return self.newHandle((path, -1, names.sorted()))
                }
            case 12:  // readdir
                let handle = packet.sftpHandle()
                (request.kind, request.path) = (.other, handles[handle]?.path ?? "")
                work = { self.readFolder(handle) }
            case 13:  // remove
                let path = packet.sftpString()
                (request.kind, request.path) = (.remove, path)
                work = { Self.status(unlink(self.local(path).path) == 0 ? 0 : errno == ENOENT ? 2 : 4) }
            case 14:  // mkdir
                let path = packet.sftpString()
                (request.kind, request.path) = (.mkdir, path)
                work = { Self.status(Darwin.mkdir(self.local(path).path, 0o755) == 0 ? 0 : errno == ENOENT ? 2 : 4) }
            case 16:  // realpath
                let path = packet.sftpString()
                request.path = path
                work = {
                    var body = ByteBuffer()
                    body.writeInteger(UInt32(1))
                    let home = self.shared.state.withLock { $0.home }
                    let full = home.map { path.hasPrefix("/") ? path : path == "." ? $0 : $0 + "/" + path } ?? path
                    body.writeSFTPString(full)
                    body.writeSFTPString(full)
                    body.writeInteger(UInt32(0))
                    return (104, body)
                }
            case 18:  // rename
                let from = packet.sftpString(), to = packet.sftpString()
                (request.kind, request.path) = (.rename, from)
                work = {
                    let (old, new) = (self.local(from).path, self.local(to).path)
                    guard access(old, F_OK) == 0 else { return Self.status(2) }
                    guard access(new, F_OK) != 0 else { return Self.status(4) }
                    return Self.status(Darwin.rename(old, new) == 0 ? 0 : 4)
                }
            default:
                break
            }

            let (answer, delay) = shared.note(request)
            unanswered += size
            shared.state.withLock { $0.log.mostUnanswered = max($0.log.mostUnanswered, unanswered) }
            switch answer {
            case .silence: return
            case .doInSilence:
                _ = work()
                return
            case .cut: return SFTPBox.cut(tcp)
            case .doAndCut:
                _ = work()
                return SFTPBox.cut(tcp)
            case .refuse:
                let (type, body) = Self.status(8)
                send(type, id: id, body, context: context, delay: delay, size: size)
            case .fail(let code):
                let (type, body) = Self.status(code)
                send(type, id: id, body, context: context, delay: delay, size: size)
            case .normal:
                let (type, body) = work()
                send(type, id: id, body, context: context, delay: delay, size: size)
            }
        }

        private func send(
            _ type: UInt8, id: UInt32?, _ body: ByteBuffer, context: ChannelHandlerContext, delay: TimeAmount, size: Int = 0
        ) {
            var packet = ByteBuffer()
            packet.writeInteger(UInt32(1 + (id == nil ? 0 : 4) + body.readableBytes))
            packet.writeInteger(type)
            if let id { packet.writeInteger(id) }
            packet.writeImmutableBuffer(body)
            let bound = NIOLoopBound((self, context), eventLoop: context.eventLoop)
            let reply = packet
            @Sendable func write() {
                let (session, context) = bound.value
                session.unanswered -= size
                guard context.channel.isActive else { return }
                context.writeAndFlush(NIOAny(SSHChannelData(type: .channel, data: .byteBuffer(reply))), promise: nil)
            }
            if delay == .zero { write() } else { context.eventLoop.scheduleTask(in: delay) { write() } }
        }

        private func newHandle(_ entry: (path: String, fd: Int32, listing: [String]?)) -> (UInt8, ByteBuffer) {
            nextHandle += 1
            handles[nextHandle] = entry
            var body = ByteBuffer()
            body.writeInteger(UInt32(4))
            body.writeInteger(nextHandle)
            return (102, body)
        }

        private func open(_ path: String, flags: UInt32) -> (UInt8, ByteBuffer) {
            var mode: Int32 = flags & 2 != 0 ? O_RDWR : O_RDONLY
            if flags & 8 != 0 { mode |= O_CREAT }
            if flags & 16 != 0 { mode |= O_TRUNC }
            let fd = Darwin.open(local(path).path, mode | O_CLOEXEC, 0o644)
            guard fd >= 0 else { return Self.status(errno == ENOENT ? 2 : 4) }
            return newHandle((path, fd, nil))
        }

        private func answerStat(_ path: String) -> (UInt8, ByteBuffer) {
            guard let attributes = attributes(path) else { return Self.status(2) }
            return (105, attributes)
        }

        /// Size and permissions.
        private func attributes(_ path: String) -> ByteBuffer? {
            var info = Darwin.stat()
            guard lstat(local(path).path, &info) == 0 else { return nil }
            var body = ByteBuffer()
            body.writeInteger(UInt32(1 | 4))
            body.writeInteger(UInt64(info.st_size))
            body.writeInteger(UInt32(info.st_mode))
            return body
        }

        private func readFolder(_ handle: UInt32) -> (UInt8, ByteBuffer) {
            guard let entry = handles[handle], let names = entry.listing, !names.isEmpty else { return Self.status(1) }
            handles[handle]?.listing = []
            var body = ByteBuffer()
            body.writeInteger(UInt32(names.count))
            for name in names {
                body.writeSFTPString(name)
                body.writeSFTPString(name)
                if let attributes = attributes(entry.path + "/" + name) {
                    body.writeImmutableBuffer(attributes)
                } else {
                    body.writeInteger(UInt32(0))
                }
            }
            return (104, body)
        }

        private static func status(_ code: UInt32) -> (UInt8, ByteBuffer) {
            var body = ByteBuffer()
            body.writeInteger(code)
            body.writeSFTPString("status \(code)")
            body.writeSFTPString("en")
            return (101, body)
        }
    }
}

private extension ByteBuffer {
    mutating func sftpString() -> String {
        let length = Int(readInteger(as: UInt32.self)!)
        return readString(length: length)!
    }
    mutating func sftpHandle() -> UInt32 {
        _ = readInteger(as: UInt32.self)
        return readInteger(as: UInt32.self) ?? 0
    }
    mutating func writeSFTPString(_ text: String) {
        writeInteger(UInt32(text.utf8.count))
        writeString(text)
    }
}

/// Counts the TCP channels that are open on this side, and can make their connect and their close slow.
final class ClientChannels: Sendable {
    private struct State {
        var open = 0
        var mostOpen = 0
        var connectDelay: TimeAmount = .zero
        var closeDelay: TimeAmount = .zero
    }
    private let state = Mutex(State())

    var open: Int { state.withLock { $0.open } }
    var mostOpen: Int { state.withLock { $0.mostOpen } }
    func setDelays(connect: TimeAmount = .zero, close: TimeAmount = .zero) {
        state.withLock { ($0.connectDelay, $0.closeDelay) = (connect, close) }
    }

    func add(_ channel: any Channel) {
        state.withLock { state in
            state.open += 1
            state.mostOpen = max(state.mostOpen, state.open)
        }
        channel.closeFuture.whenComplete { _ in self.state.withLock { $0.open -= 1 } }
        try? channel.pipeline.syncOperations.addHandler(Slow(self))
    }

    private final class Slow: ChannelOutboundHandler {
        typealias OutboundIn = Any
        let channels: ClientChannels
        init(_ channels: ClientChannels) { self.channels = channels }

        func connect(context: ChannelHandlerContext, to address: SocketAddress, promise: EventLoopPromise<Void>?) {
            after(channels.state.withLock { $0.connectDelay }, context) { $0.connect(to: address, promise: promise) }
        }

        func close(context: ChannelHandlerContext, mode: CloseMode, promise: EventLoopPromise<Void>?) {
            after(channels.state.withLock { $0.closeDelay }, context) { $0.close(mode: mode, promise: promise) }
        }

        private func after(_ delay: TimeAmount, _ context: ChannelHandlerContext, _ body: @escaping (ChannelHandlerContext) -> Void) {
            guard delay > .zero else { return body(context) }
            context.eventLoop.assumeIsolated().scheduleTask(in: delay) { body(context) }
        }
    }
}
