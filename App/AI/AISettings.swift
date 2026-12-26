import AppKit
import RollAI
import SwiftUI

/// The OpenRouter key in the settings: checks a new one, saves it in the keychain, and removes it. The key that is saved
/// is never read here, only its last four characters.
@MainActor
@Observable
final class AIKeyModel {
    typealias Check = @Sendable (String) async throws -> OpenRouterKeyInfo

    /// What the user types or pastes; empty again as soon as it is saved.
    var typed = "" {
        didSet { if typed != oldValue, !typed.isEmpty { note = nil } }
    }
    /// The last four characters of the saved key.
    private(set) var lastFour: String?
    /// False until the keychain was asked: nothing shows before, so nothing changes under the pointer.
    private(set) var isLoaded = false
    private(set) var isChecking = false
    /// One line under the field.
    private(set) var note: String?

    private let keys: any OpenRouterKeyStoring
    private let check: Check

    static let safe = "It is only in the keychain of this Mac."
    static let works = "The key works. \(safe)"
    static let noKey = "This is no OpenRouter key. It starts with sk-or-."
    static let notAccepted = "OpenRouter does not accept this key."
    static let used = "The key works, but its limit at OpenRouter is used up."
    static let notSaved = "The key could not be saved in the keychain."
    static let notRemoved = "The key could not be removed from the keychain."

    init(keys: any OpenRouterKeyStoring, check: @escaping Check) {
        self.keys = keys
        self.check = check
    }

    var canSave: Bool { !isChecking && !typed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func load() async {
        let keys = keys
        let found = await Self.work { try keys.lastFour() }
        lastFour = try? found.get()
        isLoaded = true
        if lastFour != nil, note == nil { note = "The key is saved. \(Self.safe)" }
    }

    /// Checks the key, then saves it. Without an answer it is saved too: the first edit tells the rest.
    func save() async {
        guard canSave else { return }
        guard let key = OpenRouterKey(typed) else {
            note = Self.noKey
            return
        }
        isChecking = true
        defer { isChecking = false }
        let result: String
        do {
            let info = try await check(typed)
            result = info.limitRemaining.map { $0 <= 0 } == true ? Self.used : Self.works
        } catch AIEditError.keyNotAccepted {
            note = Self.notAccepted
            return
        } catch AIEditError.cancelled {
            return
        } catch {
            let reason = (error as? AIEditError)?.message ?? "OpenRouter did not answer."
            result = "The key is saved, but it could not be checked. \(reason)"
        }
        let keys = keys
        guard case .success = await Self.work({ try keys.save(key) }) else {
            note = Self.notSaved
            return
        }
        typed = ""
        lastFour = key.lastFour
        note = result
    }

    func remove() async {
        let keys = keys
        guard case .success = await Self.work({ try keys.remove() }) else {
            note = Self.notRemoved
            return
        }
        lastFour = nil
        note = nil
    }

    /// The keychain can take a moment.
    @concurrent
    private nonisolated static func work<Value: Sendable>(_ body: @Sendable () throws -> Value) async -> Result<Value, any Error> {
        Result { try body() }
    }
}

/// "AI edits" in the settings: the key for them.
struct AISettings: View {
    static let keysPage = URL(string: "https://openrouter.ai/keys")!

    @Bindable var model: AIKeyModel
    /// The user came from "Open Settings" on the black screen.
    var takesKeyboard: Bool

    @FocusState private var isTyping: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            SettingsNote("Google's image model makes the AI edits, through OpenRouter. OpenRouter charges you for each edit.")
            FormRow(label: "OpenRouter key") {
                if let lastFour = model.lastFour {
                    Text("sk-or-••••••••••••\(lastFour)")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .rollField()
                        .accessibilityLabel("A key that ends with \(lastFour)")
                    Button("Remove") { Task { await model.remove() } }
                        .buttonStyle(.roll())
                        .help("Take the key out of the keychain. AI edits then need a new one.")
                } else {
                    SecureField("sk-or-…", text: $model.typed)
                        .rollField()
                        .focused($isTyping)
                        .onSubmit(save)
                        .disabled(!model.isLoaded || model.isChecking)
                        .accessibilityLabel("OpenRouter key")
                    Button(model.isChecking ? "Checking…" : "Save", action: save)
                        .buttonStyle(.roll(.primary))
                        .disabled(!model.canSave)
                        .help("Check the key, then save it in the keychain of this Mac")
                }
            }
            if let note = model.note { SettingsNote(note) }
            if model.isLoaded, model.lastFour == nil {
                Button("Get a key") { NSWorkspace.shared.open(Self.keysPage) }
                    .buttonStyle(.roll(small: true))
                    .help("Opens openrouter.ai")
            }
        }
        // The field takes the keyboard only when the keychain answered.
        .onChange(of: takesKeyboard && model.isLoaded, initial: true) { _, isReady in
            if isReady { isTyping = true }
        }
        .onChange(of: model.note) { _, note in
            if let note { AccessibilityNotification.Announcement(note).post() }
        }
    }

    private func save() { Task { await model.save() } }
}
