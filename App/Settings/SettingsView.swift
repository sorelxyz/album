import AppKit
import RollCore
import RollEngine
import SwiftUI

/// Settings: one sentence that says if all is well, and a row for each part. A row opens as a page of its own.
///
/// What somebody typed in a page is here, so it is still there after a look at the list.
struct SettingsView: View {
    var environment: AppEnvironment

    @State private var pages: SettingsPages
    @State private var hot: DestinationForm
    @State private var cold: DestinationForm
    @State private var sharingForm = SharingForm()
    @State private var aiKey: AIKeyModel
    @State private var cacheSize: Int64?
    /// The button of the sentence is at work.
    @State private var isBusy = false
    @State private var names = RowNames()
    @FocusState private var focus: Place?
    @AccessibilityFocusState private var voice: Place?
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    enum Place: Hashable {
        case headline
        case row(SettingsPart)
    }

    /// `pages`: tests look at it.
    init(environment: AppEnvironment, pages: SettingsPages = SettingsPages()) {
        self.environment = environment
        _pages = State(initialValue: pages)
        _hot = State(initialValue: DestinationForm.hot(SetupCheck.settings("hot", in: environment.setup)))
        _cold = State(initialValue: DestinationForm.cold(SetupCheck.settings("cold", in: environment.setup)))
        _aiKey = State(initialValue: AIKeyModel(keys: environment.ai.keys, check: environment.ai.checkKey))
    }

    /// Originals live here (`~/Pictures/Roll Library/YYYY/MM/<name>`).
    static var libraryFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Pictures/Roll Library", directoryHint: .isDirectory)
    }

    private var appDataFolder: URL {
        environment.paths.catalog.deletingLastPathComponent()
    }

    /// The settings text while the engine could not start: the keys and the backup places cannot be read
    /// or changed, so the forms are not shown.
    nonisolated static func engineDownNote(_ failure: String?) -> String? {
        failure.map { "The keys and backup places cannot be shown or changed while the backup engine is not running. \($0)" }
    }

    // MARK: The list and its page

    var body: some View {
        ZStack(alignment: .top) {
            SettingsList(
                facts: facts, opened: reducesMotion ? nil : pages.part, isBusy: isBusy, names: names, focus: $focus, voice: $voice,
                open: open, act: act)
                .takesTurn(!pages.isOpen)
                .offset(x: pages.isOpen && !reducesMotion ? -48 : 0)
                .disabled(pages.isOpen)
                .accessibilityHidden(pages.isOpen)
            if let part = pages.part {
                SettingsPage(
                    part: part, isOpen: pages.isOpen, isStill: reducesMotion, row: names.frames[part], focus: $focus, voice: $voice,
                    escapes: !isCovered, back: back
                ) { content(of: part) }
                    .id(part)
                    .onAppear { grow() }
            }
        }
        .coordinateSpace(.named(RowNames.space))
        .onChange(of: links, initial: true) { old, new in
            pages.follow(environment.shell, asked: old == new ? DevLaunchOptions.settingsPart : nil)
        }
        .modifier(FollowsTheKeys(environment: environment))
        .task { await DevLaunchOptions.connectPlace(in: pages, [hot, cold], of: environment) }
        .onAppear { environment.recovery.refresh() }
        .task { await aiKey.load() }
        // The page has its own.
        .task(id: pages.part == .space) { if pages.part != .space { await environment.space.follow() } }
        .task(id: environment.libraryRevision) {
            let folders = [environment.paths.thumbnails, appDataFolder.appending(path: "staging", directoryHint: .isDirectory)]
            cacheSize = await Task.detached(priority: .utility) {
                folders.reduce(Int64(0)) { $0 + Self.size(of: $1) }
            }.value
        }
    }

    private var links: [Bool] {
        [environment.shell.opensAISettings, environment.shell.opensSharingSettings, environment.shell.opensPlacesSettings]
    }

    private var motion: Animation { Motion.open.animation(reduced: reducesMotion) }

    private func open(_ part: SettingsPart) {
        let isBack = pages.part == part
        pages.open(part)
        // It is still on its way to the row: it turns around.
        if isBack { grow() }
    }

    private func grow() {
        if !pages.isOpen { withAnimation(motion) { pages.grow() } }
        // The field of the key takes the keyboard itself.
        if !pages.takesKeyboard { focus = .headline }
        voice = .headline
    }

    private func back() {
        guard pages.choice == nil, let part = pages.part else {
            withAnimation(Motion.appear.animation) { pages.back() }
            (focus, voice) = (.headline, .headline)
            return
        }
        withAnimation(motion, completionCriteria: .removed) { pages.back() } completion: { pages.closed() }
        (focus, voice) = (.row(part), .row(part))
    }

    /// Escape belongs to what is in front of the settings.
    private var isCovered: Bool {
        environment.sharing.prompt != nil || environment.recovery.flow != nil || environment.recovery.takeOver != nil
            || environment.showsFirstRun || environment.keysSetup.holdsUnconfirmedKey
    }

    // MARK: The sentence

    private var facts: SettingsHealth.Facts {
        var facts = SettingsHealth.Facts(environment)
        facts.hasAIKey = aiKey.isLoaded ? aiKey.lastFour != nil : nil
        facts.cacheSize = cacheSize
        return facts
    }

    private func act(_ action: SettingsHealth.Action) {
        switch action {
        case .open(let part): open(part)
        case .checkPaperKey: open(.keys, at: .paperKey)
        case .testRecovery: open(.keys, at: .test)
        case .typeKey: environment.recovery.useThisMac()
        case .tryAgain:
            // The engine first reads again each password that the keychain refused.
            let ids = environment.status?.destinations.map(\.id) ?? []
            run { engine in for id in ids { _ = try await engine.testDestination(id: id) } }
        case .goOn: run { try await $0.setUploadsPaused(false) }
        case .openBackup: environment.route = .backup
        }
    }

    private func open(_ part: SettingsPart, at row: KeysModel.Row) {
        open(part)
        let keys = environment.recovery.settings
        if keys.row != row { Task { await keys.open(row) } }
    }

    private func run(_ job: @escaping @Sendable (any RollEngineAPI) async throws -> Void) {
        let engine = environment.engine, toasts = environment.toasts
        isBusy = true
        Task {
            do { try await job(engine) } catch { toasts.show(error.localizedDescription) }
            isBusy = false
        }
    }

    // MARK: The pages

    @ViewBuilder private func content(of part: SettingsPart) -> some View {
        switch part {
        case .places, .keys, .sharing, .space:
            if let note = Self.engineDownNote(environment.engineFailure) { SettingsWarning(note) } else { ofTheEngine(part) }
        case .ai: AISettings(model: aiKey, takesKeyboard: pages.takesKeyboard)
        case .finder: finder
        case .mac: mac
        }
    }

    @ViewBuilder private func ofTheEngine(_ part: SettingsPart) -> some View {
        switch part {
        case .places: PlacesPage(environment: environment, hot: hot, cold: cold, pages: pages)
        case .keys:
            switch KeysPage(environment) {
            case .keys: KeysSection(environment: environment)
            case .waits: SettingsNote(environment.setupWait ?? SettingsHealth.gettingReady)
            case .setup:
                KeysSetupView(
                    model: environment.keysSetup, engine: environment.engine,
                    keysPending: SetupCheck.keysPending(environment.setup),
                    bringBack: { environment.recovery.begin(at: .unlock) }
                ) { environment.refreshSetup() }
            }
        case .sharing: SharingSection(environment: environment, form: sharingForm)
        default: SpaceSettings(model: environment.space, originals: Self.libraryFolder)
        }
    }

    private var finder: some View {
        let texts = FinderFolderTexts.texts(available: environment.finderFolderAvailable, problem: environment.finderProblem)
        return VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text(texts.title).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(Color.rollInk)
                if let message = texts.message { SettingsNote(message) }
            }
            .fixedSize(horizontal: false, vertical: true)
            if texts.opensSettings {
                Button("Open System Settings") { FinderDomain.openExtensionSettings() }
                    .buttonStyle(.roll(.primary))
                    .help("macOS asks there if the Finder can show Album")
            } else if environment.finderFolderAvailable {
                Button("Open in Finder") { environment.openFinderFolder() }.buttonStyle(.roll()).help("Show the folder of Album in the Finder")
            }
        }
    }

    private var mac: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsNote("What Album knows about your photos, and the small pictures that it shows.")
                .padding(.bottom, 8)
            SettingsLine(title: "Catalog", detail: Self.short(appDataFolder)) {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([appDataFolder]) }
                    .buttonStyle(.roll(small: true))
                    .help("Show this folder in the Finder")
                    .disabled(!FileManager.default.fileExists(atPath: appDataFolder.path))
            } content: {}
            SettingsHairline()
            SettingsLine(title: "Cache", detail: cacheSize.map(Formats.bytes) ?? "Counting…") {} content: {}
        }
        .textSelection(.enabled)
    }

    /// "~/Library/…"
    private static func short(_ folder: URL) -> String { (folder.path as NSString).abbreviatingWithTildeInPath }

    // MARK: Facts of this Mac

    /// "Album 0.1.0 (1d5b4b0)".
    static var version: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let number = info["CFBundleShortVersionString"] as? String ?? ""
        let commit = info["RollBuildCommit"] as? String ?? ""
        return [AppName.full, number, commit.isEmpty ? "" : "(\(commit))"].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// The allocated size of the files in a folder; 0 when it does not exist.
    nonisolated static func size(of folder: URL) -> Int64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            total += Int64(values.totalFileAllocatedSize ?? 0)
        }
        return total
    }
}

/// What "Keys" is: the keys of this library, or the way to make them. Only an engine that answers can say that there are none.
enum KeysPage: Equatable {
    case keys, setup, waits

    @MainActor init(_ environment: AppEnvironment) {
        self = environment.setup?.hasKeys == true ? .keys : environment.knowsSetup ? .setup : .waits
    }
}

extension SettingsHealth.Facts {
    /// What the app knows. The key of the AI and the size of the cache belong to the page.
    @MainActor init(_ environment: AppEnvironment) {
        let links = environment.sharing
        trouble = environment.engineFailure != nil ? .notRunning : environment.helperProblem != nil ? .noAnswer : nil
        needsApproval = environment.helperNeedsApproval
        setup = environment.setup
        // Without the library nobody knows what "everything" is.
        status = environment.catalogWaits ? nil : environment.status
        progress = environment.backupProgress
        recovery = environment.recovery.status
        keys = environment.recovery.keys
        keysState = environment.keysSetup.keysState
        libraryCount = environment.libraryCount
        space = environment.space.status
        sharing = .init(
            isLoaded: links.isLoaded, hasProblem: links.problem != nil, hasStorage: links.storage != nil, canShare: links.canShare,
            lostStorage: links.lostBucket != nil, links: links.shares.count)
        hasFinderFolder = environment.finderFolderAvailable
        finderProblem = environment.finderProblem
    }
}

/// The forms of the keys are the app's, and what the engine says about them can change while another page is open.
private struct FollowsTheKeys: ViewModifier {
    var environment: AppEnvironment

    func body(content: Content) -> some View {
        content
            // The copy for a new passphrase arrives in the backup.
            .onChange(of: environment.status) {
                let keys = environment.recovery.keys
                if keys?.passphraseInBackup == false || keys?.keysOpenEveryPlace == false { environment.recovery.refresh() }
            }
            .onChange(of: environment.setup?.destinations ?? []) { environment.recovery.settings.placesChanged() }
            // What was typed goes with the settings. A test that runs goes on.
            .onDisappear { environment.recovery.settings.close() }
            .task { await DevLaunchOptions.apply(to: environment.recovery.settings) }
    }
}

/// Where the names of the rows are, for the page that grows from one. No view follows it.
@MainActor
final class RowNames {
    static let space = "settings"
    var frames: [SettingsPart: CGRect] = [:]
}
