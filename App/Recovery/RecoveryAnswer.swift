import RollEngine

/// What the engine really says about the library, its keys and the active Mac. The helper can be away, and then the calls
/// that cannot throw answer with stand-ins: "nothing runs", "never tested", "this Mac is the active one".
struct RecoveryAnswer: Equatable, Sendable {
    var status: RecoveryStatus
    var keys: KeysStatus
    var hasKeys: Bool

    /// Nil without a real answer.
    static func ask(_ engine: any RollEngineAPI) async -> RecoveryAnswer? {
        // The status first: when it says that nothing runs, the other two are from after the end.
        guard let checking = engine as? any EngineAnswerChecking else {
            let status = await engine.recoveryStatus()
            return RecoveryAnswer(status: status, keys: await engine.keysStatus(), hasKeys: await engine.setupState().hasKeys)
        }
        do {
            let status = try await checking.checkedRecoveryStatus()
            return RecoveryAnswer(
                status: status, keys: try await checking.checkedKeysStatus(), hasKeys: try await checking.checkedSetupState().hasKeys)
        } catch {
            return nil
        }
    }

    /// How a call ended that failed here: its connection can end while the engine goes on, or after it finished. Asks until
    /// the engine answers and is done with it.
    static func atTheEnd(_ engine: any RollEngineAPI, every interval: Duration) async -> RecoveryAnswer? {
        while !Task.isCancelled {
            if let answer = await ask(engine), answer.status.phase != .loading { return answer }
            try? await Task.sleep(for: interval)
        }
        return nil
    }

    /// The saved places; nil without a real answer.
    static func places(_ engine: any RollEngineAPI) async -> [DestinationSettings]? {
        try? await engine.realSetupState().destinations
    }
}
