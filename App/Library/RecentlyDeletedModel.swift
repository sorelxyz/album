import RollCore
import RollEngine
import SwiftUI

/// The state of the Recently Deleted page, and its calls to the engine.
@MainActor
@Observable
final class RecentlyDeletedModel {
    @ObservationIgnored let environment: AppEnvironment
    private(set) var assets: [Asset] = []
    private(set) var loaded = false
    /// Why the list could not be read.
    private(set) var failure: String?
    private(set) var selection: Set<Int64> = []
    var removal: OVHRemovalStatus = .none
    private(set) var busy = false
    /// What went wrong with the last Restore or Delete now.
    private(set) var problem: String?
    private(set) var now = Date()
    var asksDeleteNow = false {
        didSet {
            guard asksDeleteNow else { return }
            onlyInBackup = assets.count { asset in
                asset.id.map(selection.contains) == true && !(asset.localPath.map(FileManager.default.fileExists) ?? false)
            }
        }
    }
    /// The chosen ones without a file on this Mac, when the question opened: nothing of them can go to the Trash.
    private(set) var onlyInBackup = 0
    var showsRemoval = false

    init(environment: AppEnvironment) {
        self.environment = environment
    }

    var allChosen: Bool { !assets.isEmpty && selection.count == assets.count }

    func toggle(_ id: Int64) {
        if selection.remove(id) == nil { selection.insert(id) }
    }

    func choose(_ ids: some Sequence<Int64>) { selection = Set(ids) }

    func chooseAll() { choose(assets.compactMap(\.id)) }

    func load() async {
        let catalog = environment.catalog
        let result = await Task.detached(priority: .userInitiated) { Result { try catalog.recentlyDeleted() } }.value
        now = Date()
        switch result {
        case .success(let assets):
            self.assets = assets
            selection.formIntersection(assets.compactMap(\.id))
            failure = nil
        case .failure(let error):
            failure = error.localizedDescription
        }
        loaded = true
    }

    func loadRemoval() async {
        removal = await environment.engine.ovhRemovalStatus()
    }

    func restore() async {
        let ids = Array(selection)
        let words = LibraryWords.count(assets.filter { $0.id.map(selection.contains) ?? false })
        busy = true
        defer { busy = false }
        do {
            try await environment.engine.restoreAssets(ids: ids)
            selection = []
            problem = nil
            environment.toasts.show("\(words) back in the library")
        } catch {
            problem = error.localizedDescription
        }
    }

    func deleteNow() async {
        let ids = Array(selection)
        busy = true
        do {
            let result = try await environment.engine.purgeDeleted(ids: ids)
            selection = []
            problem = RecentlyDeletedTexts.purgeProblem(result)
        } catch {
            problem = error.localizedDescription
        }
        busy = false
        await load()
        await loadRemoval()
    }
}
