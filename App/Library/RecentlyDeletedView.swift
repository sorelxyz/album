import RollCore
import RollEngine
import SwiftUI

/// Recently Deleted: the deleted photos with the days left on each. A click chooses; the bar at the bottom of the
/// window has Restore and Delete now. When files of purged photos are past their delete lock, a line offers to remove them
/// with a pasted key.
struct RecentlyDeletedView: View {
    @State private var model: RecentlyDeletedModel

    init(environment: AppEnvironment) {
        _model = State(initialValue: RecentlyDeletedModel(environment: environment))
    }

    private var environment: AppEnvironment { model.environment }
    private var places: [DestinationSettings] { environment.setup?.destinations ?? [] }
    private var removalPlace: String {
        RecentlyDeletedTexts.pastedKeyPlace(places, refusing: model.removal.refusingPlaces)
    }

    var body: some View {
        ZStack {
            VStack(alignment: .leading, spacing: 0) {
                PageHeadline(title: "Recently deleted", detail: model.assets.isEmpty ? "" : LibraryWords.count(model.assets))
                if let line = RecentlyDeletedTexts.removalLine(model.removal, from: removalPlace) {
                    removalLine(line)
                }
                if let problem = model.problem {
                    Text(problem)
                        .rollText()
                        .foregroundStyle(Color.rollInk)
                        .padding(EdgeInsets(top: 0, leading: Theme.pageLeading, bottom: 12, trailing: Theme.pageTrailing))
                }
                content
            }
            if model.showsRemoval {
                OVHRemovalSheet(
                    engine: environment.engine, status: model.removal, place: removalPlace
                ) { result in
                    model.showsRemoval = false
                    if result != nil { Task { await model.loadRemoval() } }
                }
            }
        }
        .task(id: TaskKey(revision: environment.libraryRevision, catalog: ObjectIdentifier(environment.catalog))) {
            await model.load()
            await model.loadRemoval()
            DevLaunchOptions.apply(to: model)
        }
        .onChange(of: BarKey(
            count: model.selection.count, total: model.assets.count, busy: model.busy, sheet: model.showsRemoval)
        ) { showBar() }
        .confirmationDialog(
            RecentlyDeletedTexts.deleteNowTitle(count: model.selection.count), isPresented: $model.asksDeleteNow
        ) {
            // No destructive role: it would draw the button in red (the app is black and white only).
            Button("Delete now") { Task { await model.deleteNow() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(RecentlyDeletedTexts.deleteNowMessage(places, count: model.selection.count, onlyInBackup: model.onlyInBackup))
        }
    }

    private struct TaskKey: Hashable {
        var revision: Int
        var catalog: ObjectIdentifier
    }

    private struct BarKey: Equatable {
        var count: Int
        var total: Int
        var busy: Bool
        var sheet: Bool
    }

    /// The actions are in the bar at the bottom, as in the library. They wait while the removal sheet is open.
    private func showBar() {
        let model = model
        environment.shell.pageActions = model.showsRemoval || model.assets.isEmpty
            ? nil : AnyView(Button("Select all") { model.chooseAll() }.buttonStyle(.roll(.plain)).disabled(model.allChosen))
        environment.shell.bottomBar = Self.bar(model)
    }

    /// The bar of the chosen photos; nil without one.
    static func bar(_ model: RecentlyDeletedModel) -> AnyView? {
        guard !model.showsRemoval, !model.selection.isEmpty else { return nil }
        return AnyView(SelectionBar(count: model.selection.count) {
            model.choose([])
        } actions: {
            Group {
                Button("Restore") { Task { await model.restore() } }
                Button("Delete now") { model.asksDeleteNow = true }
            }
            .disabled(model.busy)
        })
    }

    private func removalLine(_ line: String) -> some View {
        HStack(spacing: 14) {
            Text(line)
                .rollText()
                .monospacedDigit()
                .foregroundStyle(Color.rollInk)
            Spacer(minLength: 0)
            Button("Remove") { model.showsRemoval = true }
                .buttonStyle(.roll(.secondary, small: true, onPanel: true))
        }
        .padding(.leading, 18)
        .padding(.trailing, 12)
        .frame(height: 48)
        .rollPanel()
        .padding(EdgeInsets(top: 0, leading: Theme.pageLeading, bottom: 14, trailing: Theme.pageTrailing))
    }

    @ViewBuilder private var content: some View {
        if let failure = model.failure {
            EmptyState(title: "Recently deleted could not be read", message: failure)
        } else if model.loaded && model.assets.isEmpty {
            EmptyState(title: "Nothing here", message: RecentlyDeletedTexts.emptyMessage)
        } else {
            ScrollView {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 150), spacing: Theme.gap, alignment: .top)],
                    alignment: .leading, spacing: 16
                ) {
                    ForEach(model.assets, id: \.id) { asset in
                        tile(asset)
                    }
                }
                .padding(EdgeInsets(top: 0, leading: Theme.pageLeading, bottom: 90, trailing: Theme.pageTrailing))
            }
        }
    }

    private func tile(_ asset: Asset) -> some View {
        DeletedTile(
            asset: asset, now: model.now, isChosen: asset.id.map(model.selection.contains) ?? false,
            loader: environment.thumbnails
        ) {
            if let id = asset.id { model.toggle(id) }
        }
        .contextMenu {
            Button("Restore") {
                chooseForMenu(asset)
                Task { await model.restore() }
            }
            Button("Delete now…") {
                chooseForMenu(asset)
                model.asksDeleteNow = true
            }
        }
    }

    /// The menu acts on the chosen photos when this one is among them, else on this one.
    private func chooseForMenu(_ asset: Asset) {
        guard let id = asset.id, !model.selection.contains(id) else { return }
        model.choose([id])
    }
}

/// One deleted photo (square corners) and the days left. A chosen one is a little smaller on `fill`, with an ink check.
private struct DeletedTile: View {
    var asset: Asset
    var now: Date
    var isChosen: Bool
    var loader: ThumbnailLoader
    var toggle: () -> Void

    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Button(action: toggle) {
            VStack(alignment: .leading, spacing: 6) {
                ThumbnailImage(hash: asset.contentHash, tier: 512, loader: loader)
                    .padding(isChosen ? 10 : 0)
                    .aspectRatio(1, contentMode: .fit)
                    .background(Color.rollFill)
                    .overlay(alignment: .topLeading) {
                        if isChosen || hovering { CheckDisc(isChosen: isChosen) }
                    }
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: isChosen)
                Text(daysLeft)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.rollMuted)
                    .monospacedDigit()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("\(LibraryWords.spoken(asset)), \(daysLeft)")
        .accessibilityAddTraits(isChosen ? .isSelected : [])
    }

    private var daysLeft: String {
        asset.deletedAt.map { RecentlyDeletedTexts.daysLeftText(deletedAt: $0, now: now) } ?? ""
    }
}
