import Foundation
import RollEngine

// A helper that is silent looks like the helper of a new Mac: the calls that cannot throw say "no keys, no places" then. The app
// takes only a real answer, keeps the last one, and changes nothing until the helper answers.

/// The engine did not say what is set up, so nothing was sent to it.
struct NoSetupAnswer: LocalizedError {
    var errorDescription: String? { RecoveryTexts.noAnswer }
}

extension RollEngineAPI {
    /// What the engine itself says about its keys and places, never a stand-in.
    func realSetupState() async throws -> SetupState {
        if self is UnavailableEngine { throw NoSetupAnswer() }
        guard let checking = self as? any EngineAnswerChecking else { return await setupState() }
        do { return try await checking.checkedSetupState() } catch { throw NoSetupAnswer() }
    }
}

extension AppEnvironment {
    /// The engine said what is set up, and it answers now: a place can be saved and keys can be made.
    var knowsSetup: Bool { setup != nil && mayShowFirstRun }

    /// What a page says in the place of its cards and forms until then, without a button: it ends by itself. Nil: they can be there.
    var setupWait: String? {
        if knowsSetup { return nil }
        if helperNeedsApproval { return SettingsHealth.needsApproval }
        return helperProblem == nil ? SettingsHealth.gettingReady : "The backup does not answer now. You can change this when it does."
    }

    /// The first run opens by itself.
    var opensFirstRun: Bool {
        knowsSetup && SetupCheck.needsFirstRun(setup: setup, keysState: keysSetup.keysState)
    }
}
