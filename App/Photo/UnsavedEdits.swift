/// The edits that the engine does not have yet, each from a change until its save is over, also when its photo was left
/// meanwhile. Quit waits for them (`QuitWaits`).
@MainActor
final class UnsavedEdits {
    private var models: [ObjectIdentifier: EditPanelModel] = [:]

    var isEmpty: Bool { models.isEmpty }

    func add(_ model: EditPanelModel) { models[ObjectIdentifier(model)] = model }
    func remove(_ model: EditPanelModel) { models[ObjectIdentifier(model)] = nil }

    /// Saves all of them at the same time: a slow one does not keep the others. A crop that is open stays, as with Done.
    func flush() async {
        let saves = models.values.map { model in Task { await model.flush() } }
        for save in saves { await save.value }
    }
}
