import Foundation
import RollEngine
import Synchronization

// MARK: - Sharing

/// What a `StubEngine` says about links, and what it was asked to do.
struct StubSharing {
    var shares: [ShareSummary] = []
    var storage: ShareStorageSettings?
    var plan: SharePlan?
    var calls: [String] = []
    /// What the next calls that change something throw.
    var failure: EngineError?
    /// False: the helper does not answer.
    var answers = true
    var testResult = DestinationTestResult(ok: true, message: "Sharing works.")
    /// After the link is made and before its answer: it can wait here, or get lost.
    var beforeAnswer: (@Sendable () async throws -> Void)?
    /// Between the moment that an answer of `shares()` is about and its arrival.
    var beforeShares: (@Sendable () async -> Void)?
    /// Before the plan of a new link is there.
    var beforePlan: (@Sendable () async throws -> Void)?
    /// The title of a link that the engine cannot read.
    var unreadable: String?
    /// In the middle of "Test sharing".
    var duringTest: (@Sendable () async throws -> Void)?
}

/// Holds an answer back until the test opens it.
final class Gate: Sendable {
    private let isOpen = Mutex(false)
    func open() { isOpen.withLock { $0 = true } }
    func wait() async {
        while !isOpen.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(5)) }
    }
}

extension StubEngine {
    func shares() async throws -> [ShareSummary] {
        let (shares, wait) = try sharing.withLock { state in
            guard state.answers else { throw XPCEngineError.timedOut("shares") }
            if let title = state.unreadable { throw EngineError.shareUnreadable(title) }
            return (state.shares, state.beforeShares)
        }
        await wait?()
        return shares
    }

    func shareStorage() async throws -> ShareStorageSettings? {
        try sharing.withLock { state in
            guard state.answers else { throw XPCEngineError.timedOut("shareStorage") }
            return state.storage
        }
    }

    func sharePreview(collection: String) async throws -> SharePlan {
        try await sharing.withLock { $0.beforePlan }?()
        guard let plan = sharing.withLock({ $0.plan }) else { throw EngineError.nothingToShare(collection) }
        return plan
    }

    func createShare(collection: String, password: String?, allowsRAW: Bool) async throws -> ShareSummary {
        try record(share: "create \(collection) \(password ?? "no password") \(allowsRAW ? "with" : "without") RAW")
        let share = PreviewEngine.previewShare(
            collection, state: .preparing(done: 0, total: 2), hasPassword: password != nil, allowsRAW: allowsRAW)
        let wait = sharing.withLock { state in
            state.shares.append(share)
            return state.beforeAnswer
        }
        try await wait?()
        return share
    }

    func updateShare(id: String) async throws { try record(share: "update \(id)") }

    func stopShare(id: String) async throws {
        try record(share: "stop \(id)")
        sharing.withLock { state in
            for index in state.shares.indices where state.shares[index].id == id { state.shares[index].state = .stopping }
        }
    }

    func testShareStorage(_ settings: ShareStorageSettings, secret: String?) async throws -> DestinationTestResult {
        try record(share: "test \(settings.bucket) \(secret ?? "same key")")
        let wait = sharing.withLock { $0.duringTest }
        try await wait?()
        return sharing.withLock { state in
            guard state.testResult.ok else { return state.testResult }
            state.storage = settings
            state.storage?.isTested = true
            return state.testResult
        }
    }

    func forgetShare(id: String) async throws {
        try record(share: "forget \(id)")
        sharing.withLock { $0.shares.removeAll { $0.id == id } }
    }

    func retryShareVideos(id: String) async throws { try record(share: "retry videos \(id)") }

    private func record(share call: String) throws {
        try sharing.withLock { state in
            state.calls.append(call)
            if let failure = state.failure { throw failure }
        }
    }
}
