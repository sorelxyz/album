import RollEngine

/// The pages of the first run, for pictures (`DevLaunchOptions`): `ROLL_DEV_FIRSTRUN`. It goes to a page as a person does.
extension DevLaunchOptions {
    enum FirstRunState: String {
        case library, card, search, edit, backup
        /// The cards; one of them is chosen; the form of each.
        case destinations, picked, drive, storage, server
        /// The place does not answer.
        case away
        /// The passphrase; the keys before were not confirmed; an own one, too short and long enough.
        case keys, pending, own, typed
        /// The paper key; its check, empty, wrong and right.
        case recovery, check, wrong, right
    }

    static var firstRunStep: FirstRunState? {
        environment["ROLL_DEV_FIRSTRUN"].flatMap { FirstRunState(rawValue: $0.lowercased()) }
    }

    /// A Mac without keys. Before the first page asks.
    static func applyFirstRun(to preview: PreviewEngine) {
        guard let state = firstRunStep else { return }
        preview.simulateRecovery {
            $0.hasKeys = false
            $0.existing = ExistingKeys(found: [], unreachable: state == .away ? ["hot"] : [])
        }
        let server = DestinationSettings(
            id: "hot", kind: .sftp, host: "nas.example.net", port: 22, username: "photos", path: "album",
            hostKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
        switch state {
        case .away, .server, .keys, .pending, .own, .typed, .recovery, .check, .wrong, .right:
            preview.simulatePlaces([server], health: .onePlace)
        default: preview.simulatePlaces([], health: .attention("Set up a backup place."))
        }
    }

    static func applyFirstRun(to flow: StartFlow, environment: AppEnvironment) async {
        guard let state = firstRunStep, environment.engine is PreviewEngine else { return }
        switch state {
        case .library: break
        case .card: flow.go(to: .card)
        case .search: flow.go(to: .search)
        case .edit: flow.go(to: .edit)
        case .backup: flow.go(to: .backup)
        case .destinations: flow.go(to: .place)
        case .picked, .drive, .storage, .server, .away, .keys, .pending, .own, .typed, .recovery, .check, .wrong, .right:
            flow.go(to: .place)
            if state == .picked || state == .drive { flow.picked = .drive }
            if state == .storage { flow.picked = .storage }
            guard state != .picked else { return }
            await flow.forward()
            guard ![.drive, .storage, .server].contains(state) else { return }
            await flow.forward()
        }
        let keys = flow.keys
        switch state {
        case .pending:
            await flow.forward()
            _ = keys.leave(acknowledgingLoss: true)
        case .own, .typed:
            keys.useOwn()
            keys.own = state == .own ? "river lam" : "river lamp, 2019"
        case .recovery, .check, .wrong, .right:
            await flow.forward()
            guard state != .recovery, case .recovery(let kit) = keys.step else { return }
            await flow.forward()
            keys.typedSuffix = switch state {
            case .wrong: "XXXXXX"
            case .right: String(kit.recoveryIdentityBech32.suffix(RecoveryConfirmation.length))
            default: ""
            }
        default: break
        }
    }
}
