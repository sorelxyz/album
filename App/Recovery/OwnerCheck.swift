import Foundation
import LocalAuthentication

/// Asks for Touch ID or the login password before the user changes a key. A seam: tests and the preview engine never show
/// the dialog of macOS.
protocol OwnerChecking: Sendable {
    /// `reason` completes "Album is trying to …". False: the user cancelled. The dialog closes when the task is cancelled.
    func isOwner(reason: String) async throws -> Bool
}

struct OwnerCheck: OwnerChecking {
    enum Failure: LocalizedError {
        case noPassword

        var errorDescription: String? {
            "This Mac has no login password. Set one in System Settings, then change your passphrase."
        }
    }

    func isOwner(reason: String) async throws -> Bool {
        // `invalidate` may come from any thread: it is there to end a question that waits.
        nonisolated(unsafe) let context = LAContext()
        do {
            return try await withTaskCancellationHandler {
                try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            } onCancel: {
                context.invalidate()
            }
        } catch let error as LAError {
            switch error.code {
            case .userCancel, .appCancel, .systemCancel, .invalidContext: return false
            case .passcodeNotSet: throw Failure.noPassword
            default: throw error
            }
        }
    }
}

/// The preview engine has no keys to protect.
struct PreviewOwnerCheck: OwnerChecking {
    func isOwner(reason: String) async throws -> Bool { true }
}
