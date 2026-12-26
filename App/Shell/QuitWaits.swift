import RollEngine

/// What has to end before the app does. Two seconds at most for what the app itself waits for.
@MainActor
struct QuitWaits {
    static let limit: Duration = .seconds(2)

    private let unsavedEdits: UnsavedEdits?
    /// New AI edits get their backup when the user leaves the black screen, or the app. The engine starts a forgotten
    /// backup by itself.
    private let ai: AICenter?
    /// The engine in the app can be encoding, for a link or a small copy: that ends properly, never with the process.
    private let engine: Engine?

    init(_ environment: AppEnvironment) {
        unsavedEdits = environment.unsavedEdits.isEmpty ? nil : environment.unsavedEdits
        ai = environment.ai.holdsEdits ? environment.ai : nil
        engine = environment.engine as? Engine
    }

    var isNeeded: Bool { unsavedEdits != nil || ai != nil || engine != nil }

    /// `done` runs as soon as the app can end: nobody waits for the slower one.
    func run(limit: Duration = Self.limit, done: @escaping @MainActor () -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            if unsavedEdits != nil || ai != nil {
                group.addTask {
                    async let saves: Void? = unsavedEdits?.flush()
                    await ai?.releaseAll()
                    _ = await saves
                }
                group.addTask { try? await Task.sleep(for: limit) }
                await group.next()
                group.cancelAll()
            }
            await engine?.stopForExit()
            done()
        }
    }
}
