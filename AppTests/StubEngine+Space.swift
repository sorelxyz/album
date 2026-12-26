import Foundation
import RollEngine
import XCTest
@testable import Roll

// MARK: - Space

extension StubEngine {
    func spaceStatus() async throws -> SpaceStatus { state.withLock { $0.space } }
    func setOriginalsLimit(_ bytes: Int64?) async throws {
        try await state.withLock { $0.held }?.wait("save \(HeldCalls.size(bytes))")
        state.withLock { state in
            state.limits.append(bytes)
            state.space.limitBytes = bytes
        }
    }
    func previewOriginalsLimit(_ bytes: Int64) async throws -> SpacePreview {
        try await state.withLock { $0.held }?.wait("ask \(HeldCalls.size(bytes))")
        return state.withLock { $0.preview }
    }
    func editSourceURL(assetID: Int64) async throws -> EditSource {
        let (shown, original) = state.withLock { ($0.shown, $0.original) }
        guard let source = shown ?? original.map(EditSource.original) else { throw Unused() }
        return source
    }
    func noteUse(assetIDs: [Int64]) async { state.withLock { $0.uses.append(assetIDs) } }
    func retrySmallCopies() async throws { state.withLock { $0.videoRetries += 1 } }
}

/// Calls that wait until the test lets each one go, in any order: "ask 25", "save 25", "save all".
@MainActor
final class HeldCalls {
    private(set) var waiting: [(name: String, call: CheckedContinuation<Void, any Error>)] = []
    private var isOpen = false

    nonisolated static func size(_ bytes: Int64?) -> String { bytes.map { "\($0 / 1_000_000_000)" } ?? "all" }

    func wait(_ name: String) async throws {
        guard !isOpen else { return }
        try await withCheckedThrowingContinuation { waiting.append((name, $0)) }
    }

    func isWaiting(_ name: String) async -> Bool {
        for _ in 0..<150 where !waiting.contains(where: { $0.name == name }) { try? await Task.sleep(for: .milliseconds(2)) }
        return waiting.contains { $0.name == name }
    }

    /// Waits for the call, lets it go, and gives the app the time to do what follows from the answer.
    func go(_ name: String, error: (any Error)? = nil, file: StaticString = #filePath, line: UInt = #line) async {
        guard await isWaiting(name), let index = waiting.firstIndex(where: { $0.name == name }) else {
            return XCTFail("nobody called \"\(name)\", but \(waiting.map(\.name))", file: file, line: line)
        }
        let call = waiting.remove(at: index).call
        if let error { call.resume(throwing: error) } else { call.resume() }
        try? await Task.sleep(for: .milliseconds(30))
    }

    /// Nothing waits any more, also no later call.
    func open() {
        isOpen = true
        for (_, call) in waiting { call.resume() }
        waiting = []
    }
}
