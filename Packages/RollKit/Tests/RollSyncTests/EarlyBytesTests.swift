import Foundation
import NIOCore
import NIOPosix
import Synchronization
import XCTest
@testable import RollSync

final class EarlyBytesTests: XCTestCase {
    /// Greets when it is added, like the SSH handler, and collects what the other side sent.
    private final class Greeter: ChannelInboundHandler, Sendable {
        typealias InboundIn = ByteBuffer
        let received = Mutex("")
        func handlerAdded(context: ChannelHandlerContext) {
            context.writeAndFlush(NIOAny(ByteBuffer(string: "client")), promise: nil)
        }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            received.withLock { $0 += String(buffer: unwrapInboundIn(data)) }
        }
    }

    /// Says hello at once, and goes on when the client spoke.
    private final class Server: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer
        func channelActive(context: ChannelHandlerContext) {
            context.writeAndFlush(NIOAny(ByteBuffer(string: "hello ")), promise: nil)
        }
        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            context.writeAndFlush(NIOAny(ByteBuffer(string: "again")), promise: nil)
        }
    }

    /// A busy Mac adds the SSH handler late. The greeting of the server must still reach it, before anything else.
    func testAGreetingBeforeTheHandlerIsNotLost() async throws {
        let listener = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(Server()) }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let client = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(EarlyBytes()) }
            }
            .connect(to: listener.localAddress!).get()
        try await Task.sleep(for: .milliseconds(100))
        let greeter = Greeter()
        try await client.pipeline.addHandler(greeter).get()
        try await waitUntil { greeter.received.withLock { $0 } == "hello again" }
        try await client.close()
        try await listener.close()
    }
}
