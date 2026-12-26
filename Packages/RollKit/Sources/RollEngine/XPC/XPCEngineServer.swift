import Foundation
import os
import Synchronization

/// Serves a `RollEngineAPI` over XPC (in `RollHelper`, on the Mach service `app.roll.Roll.Helper`).
public final class XPCEngineServer: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    // @unchecked: the listener is configured once in init and only resumed afterwards.
    /// Nil for a server that refuses every client.
    private let engine: (any RollEngineAPI)?
    private let listener: NSXPCListener
    let policy: ClientPolicy
    private static let log = Logger(subsystem: "app.roll.Roll.Helper", category: "xpc")

    /// Who may connect.
    enum ClientPolicy: Equatable, Sendable {
        /// Clients whose code signature satisfies this requirement (the app, signed by our team).
        case requirement(String)
        /// Nobody: the helper has no team id to check clients against.
        case refuseAll(reason: String)
        /// Anybody (tests on an anonymous listener only).
        case acceptAll
    }

    static let noTeamReason = "RollHelper has no team id in its code signature (an ad-hoc build), so it cannot "
        + "check which program connects. It refuses every client. Set DEVELOPMENT_TEAM in project.yml and "
        + "sign the app with that team to use the helper."

    /// The policy for a helper whose own signature has `teamID` (nil for ad-hoc code).
    static func policy(teamID: String?) -> ClientPolicy {
        guard let teamID, let requirement = RollXPC.clientRequirement(teamID: teamID) else {
            return .refuseAll(reason: noTeamReason)
        }
        return .requirement(requirement)
    }

    /// Serves `engine` on the Mach service. Only the app signed with `teamID` (the helper's own team,
    /// `RollXPC.ownTeamID()`) may connect; with no team every client is refused, and the reason is logged.
    public convenience init(engine: any RollEngineAPI, machServiceName: String = RollXPC.machServiceName, teamID: String?) {
        self.init(
            engine: engine, listener: NSXPCListener(machServiceName: machServiceName), policy: Self.policy(teamID: teamID))
    }

    /// A listener without an engine that refuses every client and logs why (a helper with no team id).
    public convenience init(refusingEveryClientOn machServiceName: String = RollXPC.machServiceName) {
        self.init(
            engine: nil, listener: NSXPCListener(machServiceName: machServiceName),
            policy: .refuseAll(reason: Self.noTeamReason))
    }

    init(engine: (any RollEngineAPI)?, listener: NSXPCListener, policy: ClientPolicy) {
        self.engine = engine
        self.listener = listener
        self.policy = policy
        super.init()
        if case .requirement(let requirement) = policy {
            // Checked by the system before a connection reaches the delegate, and again per connection.
            listener.setConnectionCodeSigningRequirement(requirement)
        }
        listener.delegate = self
    }

    public func resume() {
        switch policy {
        case .refuseAll(let reason):
            Self.log.fault("\(reason, privacy: .public)")
        case .requirement(let requirement):
            Self.log.notice("Accepting clients that satisfy: \(requirement, privacy: .public)")
        case .acceptAll:
            break
        }
        listener.resume()
    }

    public func invalidate() { listener.invalidate() }

    /// The endpoint of an anonymous listener.
    var endpoint: NSXPCListenerEndpoint { listener.endpoint }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        switch policy {
        case .refuseAll(let reason):
            Self.log.error("Refused a client (pid \(connection.processIdentifier, privacy: .public)): \(reason, privacy: .public)")
            return false
        case .requirement(let requirement):
            connection.setCodeSigningRequirement(requirement)
        case .acceptAll:
            break
        }
        guard let engine else { return false }
        let exported = ExportedEngine(engine: engine)
        connection.exportedInterface = RollXPC.serverInterface()
        connection.exportedObject = exported
        connection.invalidationHandler = { exported.endSubscriptions() }
        connection.interruptionHandler = { exported.endSubscriptions() }
        connection.resume()
        return true
    }

    /// The object behind one connection.
    final class ExportedEngine: NSObject, RollXPCProtocol, @unchecked Sendable {
        // @unchecked: `subscriptions` is guarded by its mutex; `engine` is Sendable.
        private let engine: any RollEngineAPI
        private let subscriptions = Mutex<[Task<Void, Never>]>([])
        /// The running calls that the app can take back.
        private let running = Mutex<[String: Task<Void, Never>]>([:])

        init(engine: any RollEngineAPI) {
            self.engine = engine
        }

        func call(_ request: Data, reply: @escaping (Data?, String?) -> Void) {
            let reply = UncheckedBox(reply)
            let tag = try? JSONDecoder().decode(CancellableCall.self, from: request)
            if let id = tag?.cancel {
                running.withLock { $0[id] }?.cancel()
                return reply.value(nil, nil)
            }
            guard let id = tag?.id else {
                Task { await self.answer(request, reply) }
                return
            }
            running.withLock { running in
                running[id] = Task {
                    await self.answer(request, reply)
                    self.running.withLock { $0[id] = nil }
                }
            }
        }

        private func answer(_ request: Data, _ reply: UncheckedBox<(Data?, String?) -> Void>) async {
            do {
                let decoded = try JSONDecoder().decode(EngineRequest.self, from: request)
                let response = try await decoded.perform(on: engine)
                reply.value(try JSONEncoder().encode(response), nil)
            } catch {
                XPCEngineServer.log.error("XPC call failed: \(error.localizedDescription, privacy: .public)")
                reply.value(nil, XPCErrorWire.encode(error))
            }
        }

        func subscribe(_ client: RollXPCClientProtocol) {
            let client = UncheckedBox(client)
            let stream = engine.events()
            let task = Task {
                let encoder = JSONEncoder()
                for await event in stream {
                    guard let data = try? encoder.encode(event) else { continue }
                    client.value.event(data)
                }
            }
            subscriptions.withLock { $0.append(task) }
        }

        func endSubscriptions() {
            for task in subscriptions.withLock({ s in defer { s = [] }; return s }) { task.cancel() }
        }
    }
}

/// Carries a non-Sendable XPC value (a reply block or a remote proxy) into a task. XPC reply blocks and
/// proxies may be used from any thread.
struct UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

// MARK: - Key guard

/// An `EngineError` crosses XPC as a typed value, so the app can tell `recoveryKeyCannotBeChecked` from other
/// failures, and so does an `EditError`: after `thumbnailsFailed` the edit is saved. The reply message holds the marker and
/// the JSON; any other error is its plain description.
enum XPCErrorWire {
    static let marker = "roll.engine-error:"
    static let editMarker = "roll.edit-error:"

    static func encode(_ error: any Error) -> String {
        func typed(_ error: some Encodable, _ marker: String) -> String? {
            (try? JSONEncoder().encode(error)).map { marker + String(decoding: $0, as: UTF8.self) }
        }
        return (error as? EngineError).flatMap { typed($0, marker) } ?? (error as? EditError).flatMap { typed($0, editMarker) }
            ?? error.localizedDescription
    }

    /// The error for a reply message: the typed `EngineError` or `EditError`, or `XPCEngineError.remote`.
    static func decode(_ message: String) -> any Error {
        func typed<E: Error & Decodable>(_ type: E.Type, _ marker: String) -> E? {
            guard message.hasPrefix(marker) else { return nil }
            return try? JSONDecoder().decode(type, from: Data(message.dropFirst(marker.count).utf8))
        }
        if let error = typed(EngineError.self, marker) { return error }
        if let error = typed(EditError.self, editMarker) { return error }
        return XPCEngineError.remote(message)
    }
}
