import Foundation
import RollCore
import RollEngine

// MARK: - Import cancel and drag-in

extension StubEngine {
    func cancelImport(importID: String) async throws {
        state.withLock { $0.cancelled.append(importID) }
    }

    func startFileImport(urls: [URL]) async throws -> String {
        try state.withLock { state in
            state.dropped.append(urls)
            if let failure = state.dropFailure { throw failure }
            return state.droppedImportID
        }
    }
}
