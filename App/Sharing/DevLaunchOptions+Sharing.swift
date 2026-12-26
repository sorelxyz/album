import AppKit
import RollEngine

/// The states of sharing for pictures (`DevLaunchOptions`). The links open nothing: only the preview engine has them.
extension DevLaunchOptions {
    enum ShareState: String {
        case form, large, password, short, new, link, preparing, changes, leftOut = "left-out", failed, stop, stopping
        case open = "public", setup, marks, works, untested, refused
        case waiting, outdated, held, silent, close, forget, onlyLarge = "only-large", change, lost
        case maybe, heldMaybe = "held-maybe", heldAlone = "held-alone", stoppingMaybe = "stopping-maybe"
        case publicMaybe = "public-maybe", forgetClosed = "forget-closed", silentForm = "silent-form", quit
        case interrupted, hot
    }

    static var shareState: ShareState? { environment["ROLL_DEV_SHARE"].flatMap(ShareState.init) }

    static func applySharing(to app: AppEnvironment) {
        guard let state = shareState, let preview = app.engine as? PreviewEngine else { return }
        let albums = (try? app.catalog.collections().map(\.name)) ?? []
        let route = environment["ROLL_DEV_ROUTE"]?.split(separator: ":", maxSplits: 1).map(String.init) ?? []
        guard let album = route.first == "album" && route.count > 1 ? route[1] : albums.first else { return }
        let storage = ShareStorageSettings(
            endpoint: DestinationForm.ovhEndpoint, region: DestinationForm.ovhRegion, bucket: "my-shared-albums",
            accessKeyID: "5f0c1d7e2b9a4c63", isTested: state != .untested && state != .refused)
        let shares = shares(state, album, others: albums.filter { $0 != album })
        preview.setSharing(
            storage: state == .setup || state == .lost ? nil : storage,
            shares: shares,
            tooLarge: state == .large || state == .onlyLarge ? ["Concert.MOV", "First dance.MOV"] : [],
            testProblem: state == .refused ? "The key may not upload public files. Import the policy file again." : nil,
            hasOnlyTooLarge: state == .onlyLarge, isSilent: state == .silent)
        switch state {
        case .marks, .works, .untested, .refused, .change, .lost: break
        case .silent where route.first == "settings": break
        case .setup where route.first == "settings": break
        // The app knows the links, and then the helper hangs.
        case .silentForm:
            Task {
                await app.sharing.look()
                preview.setSharing(storage: storage, shares: [], isSilent: true)
                await app.sharing.look()
                app.sharing.prompt = SharePrompt(album: album)
            }
            return
        // Without its album, only the link itself opens the sheet.
        case .heldAlone: app.sharing.prompt = SharePrompt(shareID: shares.first?.id)
        default: app.sharing.prompt = SharePrompt(album: album, asksToStop: state == .stop)
        }
        app.sharing.refresh()
    }

    private static func shares(_ state: ShareState, _ album: String, others: [String]) -> [ShareSummary] {
        func share(
            _ share: ShareSummary.State, password: Bool = false, changes: Int = 0, leftOut: [String] = [], isOpen: Bool = true,
            mayBeOpen: Bool = false, problem: String? = nil, waits: ShareWait? = nil, bucket: ShareBucket? = nil,
            interrupted: [String]? = nil
        ) -> [ShareSummary] {
            [PreviewEngine.previewShare(
                album, state: share, hasPassword: password, changesSince: changes, leftOut: leftOut, isOpen: isOpen, problem: problem,
                waits: waits, rawFiles: 12, bucket: bucket, mayBeOpen: mayBeOpen, interrupted: interrupted)]
        }
        let silence = "The storage does not answer."
        let unfinished = ShareSummary.State.failed("This link was not finished on your old Mac. Update it or stop it.")
        return switch state {
        case .form, .large, .onlyLarge, .password, .short, .new, .close, .setup, .untested, .refused, .silent, .silentForm, .quit: []
        case .link, .stop: share(.ready)
        case .preparing: share(.preparing(done: 5, total: 14), isOpen: false)
        case .changes: share(.ready, password: true, changes: 3)
        case .leftOut: share(.ready, leftOut: ["Concert.MOV", "P1050012.RW2"])
        case .interrupted: share(.ready, interrupted: ["Concert.MOV"])
        case .hot: share(.preparing(done: 12, total: 14), isOpen: false, waits: .videos)
        case .failed: share(.failed("The storage does not answer."), isOpen: false)
        case .stopping: share(.stopping)
        case .open, .forget: share(.stopping, problem: "The storage does not answer.")
        case .waiting: share(.preparing(done: 5, total: 14), isOpen: false, waits: .paused(.lowBattery))
        case .outdated: share(.failed("The storage does not answer."))
        case .held: share(unfinished, isOpen: false, waits: .user)
        case .heldMaybe: share(unfinished, isOpen: false, mayBeOpen: true, waits: .user)
        case .heldAlone:
            share(unfinished, isOpen: false, waits: .user).map {
                var share = $0
                share.collection = nil
                return share
            }
        case .maybe: share(.failed(silence), isOpen: false, mayBeOpen: true)
        case .stoppingMaybe: share(.stopping, isOpen: false, mayBeOpen: true)
        case .publicMaybe: share(.stopping, isOpen: false, mayBeOpen: true, problem: silence)
        case .forgetClosed: share(.stopping, isOpen: false, problem: silence)
        case .lost:
            share(.ready, bucket: ShareBucket(
                endpoint: DestinationForm.ovhEndpoint, region: DestinationForm.ovhRegion, bucket: "my-shared-albums"))
        case .marks, .works, .change:
            share(.ready, changes: 3)
                + others.prefix(1).map {
                    PreviewEngine.previewShare($0, state: .preparing(done: 5, total: 14), isOpen: true, waits: .paused(.lowBattery))
                }
        }
    }

    /// Presses "Test sharing".
    static func prepare(_ form: SharingForm, engine: any RollEngineAPI) async {
        if shareState == .refused { await form.test(engine: engine) }
    }

    /// Fills the open form.
    static func prepare(_ model: ShareSheetModel) async {
        switch shareState {
        case .password, .new, .close, .quit:
            model.usesPassword = true
            model.password = "kanu-tobi-lise-mora-peda-vilu-gaso"
            guard shareState != .password else { return }
            await model.create()
            if shareState == .close { model.requestClose() }
            if shareState == .quit { NSApp.terminate(nil) }
        case .forget, .forgetClosed: model.asksToForget = true
        case .short:
            model.usesPassword = true
            model.password = "summer"
        default: break
        }
    }
}
