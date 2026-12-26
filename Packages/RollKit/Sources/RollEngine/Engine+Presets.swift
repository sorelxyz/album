import Foundation
import RollCore

// MARK: - Presets

extension Engine {
    public func savePresets(_ presets: [Preset]) async throws {
        try requireChangesAllowed()
        guard !presets.isEmpty else { return }
        try catalog.savePresets(presets)
        emitEvent(.assetsChanged)
    }

    public func deletePresets(ids: [UUID]) async throws {
        try requireChangesAllowed()
        guard try catalog.deletePresets(ids: ids) > 0 else { return }
        emitEvent(.assetsChanged)
    }
}
