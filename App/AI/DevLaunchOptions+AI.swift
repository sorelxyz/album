import CoreGraphics
import Foundation
import RollAI

/// The states of the AI for pictures (`DevLaunchOptions`), and the AI of the preview engine.
extension DevLaunchOptions {
    enum AIState: String {
        case open, painted, working, versions, original, deleted, error, nokey
    }

    static var aiState: AIState? { environment["ROLL_DEV_AI"].flatMap(AIState.init) }
    /// `ROLL_DEV_AI_MOTION=0.4`: the time in the movement, 0…1.
    static var aiMotion: Double? { environment["ROLL_DEV_AI_MOTION"].flatMap(Double.init) }

    /// `ROLL_DEV_AI_LEAVE=1`: the black screen closes again, from the state that `ROLL_DEV_AI` made.
    static var aiLeaves: Bool { environment["ROLL_DEV_AI_LEAVE"] == "1" }

    /// `ROLL_DEV_AI_SLOW=20`: the movement takes so many times longer, for a series of pictures.
    static var aiSlowness: Double { max(1, environment["ROLL_DEV_AI_SLOW"].flatMap(Double.init) ?? 1) }

    #if DEBUG
    /// No network and no keychain: a key that is none, and a model that makes something simple.
    static func previewAI() -> (keys: any OpenRouterKeyStoring, model: AICenter.MakeModel) {
        let state = aiState
        let keys = InMemoryKeyStore(key: state == .nokey ? nil : OpenRouterKey("sk-or-preview-only-4f2a"))
        switch state {
        case .working: return (keys, { _ in PreviewImageModel(delay: .seconds(3_600)) })
        case .error: return (keys, { _ in BusyImageModel() })
        default: return (keys, { _ in PreviewImageModel() })
        }
    }

    private struct BusyImageModel: AIImageModel {
        func edit(prompt: String, images: [Data], aspectRatio: String, resolution: AIResolution) async throws -> Data {
            throw AIEditError.tooManyRequests
        }
    }
    #endif

    /// Puts the open black screen into the state, once.
    static func apply(to session: AISession) {
        guard isEnabled, let state = aiState else { return }
        func paint() {
            for (index, y) in [0.55, 0.64, 0.73].enumerated() {
                session.beginStroke(at: CGPoint(x: 0.52, y: y), brush: 0.13, erases: false)
                session.moveStroke(to: CGPoint(x: index == 1 ? 0.88 : 0.8, y: y + 0.02))
                session.endStroke()
            }
        }
        switch state {
        case .open, .nokey: break
        case .painted: paint()
        case .working:
            paint()
            session.text = "make the tent red"
            session.send()
        case .error:
            session.text = "make the tent red"
            session.send()
        case .versions, .original, .deleted:
            Task {
                for words in ["make the tent red", "make it evening"] {
                    session.text = words
                    session.send()
                    await session.settle()
                }
                if state == .original { session.holdsOriginal = true }
                if state == .deleted { session.trash(session.shownID) }
            }
        }
    }
}
