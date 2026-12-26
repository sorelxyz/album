import Foundation
import os

/// What the Finder service reads (the `Engine`; a fake in tests).
public protocol FinderSource: Sendable {
    func finderChildren(path: String) -> [FinderEntry]
    func finderOriginal(assetID: Int64) async throws -> URL
    func finderChangeToken() -> Int64
    /// Moves a library asset to Recently Deleted (a delete in Finder).
    func finderDelete(assetID: Int64) async throws
}

/// Serves `FinderXPCProtocol` in `RollHelper` on `<team>.app.roll.finder`, for the File Provider extension.
///
/// The exported object lists folders, hands out read-only file handles of originals, and moves one original to
/// Recently Deleted (a delete in Finder, which the user can undo in Roll for 30 days); it has no other method, and it
/// never reaches `RollEngineAPI`. Only the extension signed by the helper's own team may
/// connect (as `XPCEngineServer` accepts only the app of that team); with no team every client is refused.
public final class FinderXPCServer: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    // @unchecked: the listener is configured once in init and only resumed afterwards.
    private let source: (any FinderSource)?
    private let listener: NSXPCListener
    let policy: XPCEngineServer.ClientPolicy
    private static let log = Logger(subsystem: "app.roll.Roll.Helper", category: "finder")

    static let noTeamReason = "RollHelper has no team id in its code signature (an ad-hoc build), so it cannot "
        + "check which program connects to the Finder service. It refuses every client."

    static func policy(teamID: String?) -> XPCEngineServer.ClientPolicy {
        guard let teamID, let requirement = RollFinderXPC.clientRequirement(teamID: teamID) else {
            return .refuseAll(reason: noTeamReason)
        }
        return .requirement(requirement)
    }

    /// Serves `source` on `machServiceName` to the extension signed with `teamID`.
    public convenience init(source: any FinderSource, machServiceName: String, teamID: String?) {
        self.init(source: source, listener: NSXPCListener(machServiceName: machServiceName), policy: Self.policy(teamID: teamID))
    }

    /// A listener that refuses every client (a helper with no team id, or no engine).
    public convenience init(refusingEveryClientOn machServiceName: String) {
        self.init(source: nil, listener: NSXPCListener(machServiceName: machServiceName), policy: .refuseAll(reason: Self.noTeamReason))
    }

    init(source: (any FinderSource)?, listener: NSXPCListener, policy: XPCEngineServer.ClientPolicy) {
        self.source = source
        self.listener = listener
        self.policy = policy
        super.init()
        if case .requirement(let requirement) = policy {
            listener.setConnectionCodeSigningRequirement(requirement)
        }
        listener.delegate = self
    }

    public func resume() {
        switch policy {
        case .refuseAll(let reason): Self.log.fault("\(reason, privacy: .public)")
        case .requirement(let requirement):
            Self.log.notice("Finder service accepts clients that satisfy: \(requirement, privacy: .public)")
        case .acceptAll: break
        }
        listener.resume()
    }

    public func invalidate() { listener.invalidate() }

    /// The endpoint of an anonymous listener (tests).
    var endpoint: NSXPCListenerEndpoint { listener.endpoint }

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        switch policy {
        case .refuseAll(let reason):
            Self.log.error("Refused a Finder client (pid \(connection.processIdentifier, privacy: .public)): \(reason, privacy: .public)")
            return false
        case .requirement(let requirement):
            connection.setCodeSigningRequirement(requirement)
        case .acceptAll:
            break
        }
        guard let source else { return false }
        connection.exportedInterface = RollFinderXPC.interface()
        connection.exportedObject = ExportedFinder(source: source)
        connection.resume()
        return true
    }

    /// The object behind one connection: the read-only calls and the move to Recently Deleted.
    final class ExportedFinder: NSObject, FinderXPCProtocol, @unchecked Sendable {
        // @unchecked: `source` is Sendable and never changes.
        private let source: any FinderSource

        init(source: any FinderSource) { self.source = source }

        func children(ofFolder path: String, reply: @escaping ([FinderEntry]) -> Void) {
            reply(source.finderChildren(path: path))
        }

        func openOriginal(assetID: Int64, reply: @escaping (FileHandle?, String?) -> Void) {
            let reply = UncheckedBox(reply)
            let source = self.source
            Task {
                do {
                    let url = try await source.finderOriginal(assetID: assetID)
                    // Read-only: the extension can copy the bytes, never change the original.
                    let handle = try FileHandle(forReadingFrom: url)
                    reply.value(handle, nil)
                    try? handle.close()
                } catch {
                    FinderXPCServer.log.error("Finder could not open asset \(assetID, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    reply.value(nil, error.localizedDescription)
                }
            }
        }

        func changeToken(reply: @escaping (Int64) -> Void) {
            reply(source.finderChangeToken())
        }

        func moveToRecentlyDeleted(assetID: Int64, reply: @escaping (String?) -> Void) {
            let reply = UncheckedBox(reply)
            let source = self.source
            Task {
                do {
                    try await source.finderDelete(assetID: assetID)
                    FinderXPCServer.log.notice("Finder moved asset \(assetID, privacy: .public) to Recently Deleted.")
                    reply.value(nil)
                } catch {
                    FinderXPCServer.log.error("Finder could not delete asset \(assetID, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    reply.value(error.localizedDescription)
                }
            }
        }
    }
}
