import Foundation
import RollCrypto
import RollEngine

/// The pages of a recovery and the rows of "Keys", for pictures (`DevLaunchOptions`). A key in them is made for the moment
/// and opens nothing.
extension DevLaunchOptions {
    enum RecoveryState: String {
        // The pages that bring a library back.
        case welcome, connect, archive, empty, unreachable, refused, driveaway, nofolder
        case unlock, paper, unfinished, both, wrong, searching
        case confirm, details, copies, note, failed, loading, done, waiting, keysonly
        /// The recovery is done, and another Mac has newer work.
        case newerdone
        /// The settings find a library in the place that was saved.
        case settingsfound
        // The backup page.
        case filling, later, paused, last, problem, missing, list, unheard
        // A Mac that only shows the library.
        case inactive, takeover, takingover, uploads, moved, movedkey, movedconfirm, newerwork, newertake, newerlost
        // "Keys" in the settings.
        case never, tested, old, testfailed, testpaused, teststopped, testempty, testproblem, passphrase, changed, arrived, check, right, other
        case test, testing, oldpassphrase, unconfirmed, paperaway, testdamaged, newwaits, oldwaits, inactivewaits
        /// One backup place alone is not enough.
        case nopassphrase, testgap, testlost, testwaits

        /// It shows in the settings.
        var isOfTheKeys: Bool {
            switch self {
            case .settingsfound, .never, .tested, .old, .testfailed, .testpaused, .teststopped, .testempty, .testproblem, .passphrase, .changed,
                 .arrived, .check, .right, .other, .test, .testing, .oldpassphrase, .unconfirmed, .paperaway, .testdamaged, .newwaits, .oldwaits,
                 .inactivewaits, .nopassphrase, .testgap, .testlost, .testwaits: true
            default: false
            }
        }
    }

    static var recoveryState: RecoveryState? {
        environment["ROLL_DEV_RECOVERY"].flatMap { RecoveryState(rawValue: $0.lowercased()) }
    }

    static var recoveryShowsCopies: Bool { recoveryState == .copies }
    static var backupShowsWaiting: Bool { recoveryState == .list }

    /// The saved place with another folder in its form, after a test that did not find it.
    static func applyRecovery(to form: DestinationForm) {
        guard recoveryState == .nofolder else { return }
        form.path = "albun"
        form.phase = .failed("There is no folder with this name. Check the name.")
    }

    /// Its key is trusted, so that the place is one line.
    private static let server = DestinationSettings(
        id: "hot", kind: .sftp, host: "nas.example.net", port: 22, username: "photos", path: "album",
        hostKey: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")

    /// This Mac took the library over, and the old one had gone on with it.
    private static func giveUp(_ answers: inout PreviewRecovery, phase: RecoveryStatus.Phase = .idle) {
        answers.keys.activeMac = .init(isThisMac: false, name: "MacBook Pro")
        (answers.keys.activeSince, answers.keys.otherMacHasNewerWork) = (Date(timeIntervalSinceNow: -400 * 86_400), true)
        answers.status = RecoveryStatus(phase: phase, message: Engine.lateClaimMessage(
            name: "MacBook Pro", hasNewerWork: true, savedAs: "catalog-before-move.sqlite"))
    }

    private static let waitingPhotos: [WaitingPhoto] = {
        let photos: [(name: String, daysAgo: Double, reason: WaitingPhoto.Reason)] = [
            ("P1055415.RW2", 2, .neverUploaded), ("P1055388.RW2", 9, .missing), ("IMG_2210.HEIC", 40, .otherCopy),
            ("P1054107.RW2", 95, .archived),
        ]
        return photos.enumerated().map { index, photo in
            WaitingPhoto(
                assetID: Int64(index + 1), name: photo.name, date: Date(timeIntervalSinceNow: -photo.daysAgo * 86_400),
                reason: photo.reason)
        }
    }()

    /// What the preview engine answers. Before the first page asks.
    static func applyRecovery(to preview: PreviewEngine) {
        guard let state = recoveryState else { return }
        preview.simulateRecovery { answers in
            let day = 86_400.0
            let keyFile = KeyFileRef(destinationID: "hot", key: "keys/daily-identity-aaaaaaaa.age")
            func result(ok: Bool = true, daysAgo: Double, hot: Int = 412, problems: [String] = []) -> RecoveryTestResult {
                RecoveryTestResult(
                    ok: ok, date: Date(timeIntervalSinceNow: -daysAgo * day), photosInCatalog: 412,
                    photosFound: ["hot": hot, "cold": 412], filesChecked: 6, keyKind: .paperKey, problems: problems)
            }
            func missing(_ gaps: PlaceGap...) -> RecoveryTestResult {
                var test = result(ok: false, daysAgo: 0, problems: gaps.map(\.problem))
                (test.gaps, test.keyKind) = (gaps, .passphrase)
                return test
            }
            answers.keys.passphraseSetAt = Date(timeIntervalSinceNow: -400 * day)
            answers.keys.keysOpenEveryPlace = true
            switch state {
            case .welcome, .connect, .archive, .empty, .unreachable, .refused, .driveaway, .nofolder, .unlock, .paper, .unfinished,
                 .both, .wrong, .searching, .confirm, .details, .copies, .note, .failed, .loading, .done, .waiting, .keysonly,
                 .newerdone, .settingsfound:
                answers.hasKeys = false
                answers.existing = ExistingKeys(found: [keyFile], unreachable: [])
            case .filling: answers.status = RecoveryStatus(phase: .fillingIn(done: 124, total: 410))
            case .later:
                answers.status = RecoveryStatus(
                    phase: .fillingIn(done: 124, total: 410), message: "Your photos come back later: no internet connection.")
            case .paused:
                answers.status = RecoveryStatus(
                    phase: .fillingIn(done: 124, total: 410), message: "Paused. New photos are not backed up either.")
            case .last: answers.status = RecoveryStatus(phase: .fillingIn(done: 410, total: 410))
            case .problem: answers.status = RecoveryStatus(phase: .fillingIn(done: 124, total: 410), waiting: waitingPhotos)
            case .missing, .list: answers.status = RecoveryStatus(phase: .idle, waiting: waitingPhotos)
            case .unheard:
                answers.status = RecoveryStatus(
                    phase: .idle, message: "“MacBook Pro” saved newer work in Cloud copy 2 on 22 Dec 2026. It is still there.")
            case .newerwork, .newertake, .newerlost: giveUp(&answers)
            case .inactive, .takeover, .takingover, .uploads:
                answers.keys.activeMac = .init(isThisMac: false, name: "New MacBook")
                answers.keys.activeSince = Date(timeIntervalSinceNow: -2 * day)
            case .moved, .movedkey, .movedconfirm:
                answers.keys.activeMac = .init(isThisMac: false, name: "MacBook Pro")
                answers.keys.movedFromAnotherMac = true
            case .tested, .passphrase, .changed, .arrived, .check, .right, .other, .oldpassphrase, .paperaway, .newwaits, .oldwaits:
                answers.keys.lastTest = result(daysAgo: 12)
                answers.keys.paperKeyCheckedAt = Date(timeIntervalSinceNow: -12 * day)
                answers.paperKeyIsRight = state != .other
            case .old: (answers.keys.lastTest, answers.keys.testReason) = (result(daysAgo: 200), .tooOld)
            case .testfailed, .testpaused, .inactivewaits:
                answers.keys.testReason = .lastTestFailed
                answers.keys.lastTest = result(
                    ok: false, daysAgo: 1, hot: 409, problems: ["Cloud copy 1 has 409 of 412 photos."])
            case .nopassphrase, .testgap:
                (answers.keys.placesWithoutPassphrase, answers.keys.keysOpenEveryPlace) = (["Cloud copy 2"], false)
                answers.keys.passphraseSetAt = nil
                answers.keys.paperKeyCheckedAt = Date(timeIntervalSinceNow: -2 * day)
                answers.keys.lastTest = result(daysAgo: 2)
                guard state == .testgap else { break }
                answers.keys.testReason = .lastTestFailed
                answers.keys.lastTest = missing(PlaceGap(
                    place: "cold", parts: [.passphraseCopy], state: .stays,
                    problem: "Your passphrase does not open your backup in Cloud copy 2."))
            case .testlost:
                (answers.keys.testReason, answers.keys.keysOpenEveryPlace) = (.lastTestFailed, false)
                answers.keys.lastTest = missing(
                    PlaceGap(
                        place: "cold", parts: [.passphraseCopy], state: .lost,
                        problem: "Your passphrase does not open your backup in Cloud copy 2."),
                    PlaceGap(
                        place: "cold", parts: [.libraryInformation, .catalogCopy], state: .lost,
                        problem: "Cloud copy 2 has no library information and no saved copy of your library."))
            case .testwaits:
                answers.keys.testReason = .lastTestStopped
                answers.keys.lastTest = missing(PlaceGap(
                    place: "cold", parts: [.libraryInformation, .catalogCopy], state: .onItsWay,
                    problem: "Cloud copy 2 does not have the library information and a saved copy of your library yet. This Mac still has to "
                        + "send them."))
            case .testdamaged:
                answers.keys.testReason = .lastTestFailed
                answers.keys.lastTest = result(
                    ok: false, daysAgo: 1, problems: ["P1055415.RW2 in Cloud copy 2 is damaged or missing."])
            case .teststopped, .testempty:
                answers.keys.testReason = state == .testempty ? .lastTestFailed : .lastTestStopped
                answers.keys.lastTest = RecoveryTestResult(
                    ok: false, date: Date(timeIntervalSinceNow: -day), photosInCatalog: 0, photosFound: [:], filesChecked: 0,
                    keyKind: .passphrase, problems: ["Cloud copy 1 and cloud copy 2 did not answer."],
                    ending: state == .testempty ? .nothingToRecover : .stopped)
            case .testproblem:
                answers.keys.lastTest = result(daysAgo: 1, hot: 409, problems: ["Cloud copy 1 has 409 of 412 photos."])
            case .never, .test, .testing, .unconfirmed: break
            }
            switch state {
            case .unreachable: answers.existing = ExistingKeys(found: [], unreachable: ["hot"])
            case .refused: answers.existing = ExistingKeys(found: [], unreachable: ["hot"], reasons: ["hot": .loginRefused])
            case .driveaway:
                answers.existing = ExistingKeys(found: [], unreachable: ["hot"], reasons: ["hot": .driveIsAway(name: "Photos")])
            case .empty: answers.existing = ExistingKeys(found: [], unreachable: [])
            case .details: answers.hasNoCopy = true
            case .oldpassphrase: answers.isOldPassphrase = true
            case .newwaits, .oldwaits, .inactivewaits:
                (answers.keys.newPassphraseSince, answers.keys.passphraseInBackup) = (Date(), false)
                (answers.keys.oldPassphraseInBackup, answers.keys.paperKeyInBackup) = (true, true)
                if state == .inactivewaits {
                    answers.keys.activeMac = .init(isThisMac: false, name: "New MacBook")
                } else {
                    answers.keys.testReason = .passphraseChanged
                }
                answers.isOldPassphrase = true
            case .paperaway: answers.failure = .paperKeyNotChecked("Cloud copy 2 did not answer.")
            case .changed: answers.savesPassphrase = false
            case .both: answers.failure = .bothKeysNeeded
            case .wrong: answers.failure = .passphraseDoesNotMatch
            case .keysonly: answers.failure = .nothingToRecover
            case .searching, .takingover, .testing: answers.waits = true
            case .uploads: answers.failure = .uploadsNotFinished
            case .newerlost: answers.failure = .newerWorkOutOfReach(mac: "MacBook Pro", places: "Cloud copy 2")
            default: break
            }
        }
        /// `ROLL_DEV_PLACES` wins, so that a page can be seen with a drive.
        func places(_ all: [DestinationSettings], health: Health, missingDrive: String? = nil, pendingUploads: Int = 0) {
            guard environment["ROLL_DEV_PLACES"] == nil else { return }
            preview.simulatePlaces(all, health: health, missingDrive: missingDrive, pendingUploads: pendingUploads)
        }
        switch state {
        case .archive:
            let archive = DestinationSettings(
                id: "cold", kind: .s3, endpoint: "https://s3.eu-central-1.amazonaws.com", region: "eu-central-1",
                bucket: "album-archive", accessKeyID: "PREVIEW", storageClass: "DEEP_ARCHIVE", deleteLock: false)
            places([archive], health: .onePlace)
        case .connect: places([], health: .attention("Set up a backup place."))
        case .empty, .unreachable, .refused, .nofolder, .unlock, .paper, .unfinished, .both, .wrong, .searching, .confirm, .details,
             .copies, .note, .failed, .loading, .done, .waiting, .keysonly, .newerdone:
            places([server], health: .onePlace)
        case .driveaway:
            let drive = DestinationSettings(
                id: "hot", kind: .local, path: DrivePlaces.folderName, volumeID: "PREVIEW", volumeName: "Photos")
            places([drive], health: .onePlace, missingDrive: "Photos")
        case .settingsfound, .never, .tested, .old, .testfailed, .testpaused, .teststopped, .testempty, .testproblem, .passphrase, .changed, .arrived,
             .check, .right, .other, .test, .testing, .oldpassphrase, .unconfirmed, .paperaway, .testdamaged, .newwaits, .oldwaits, .inactivewaits,
             .nopassphrase, .testgap, .testlost, .testwaits:
            let bucket = DestinationSettings(
                id: "cold", kind: .s3, endpoint: "https://s3.example.net", region: "eu-west", bucket: "album", accessKeyID: "PREVIEW",
                deleteLock: true)
            places([server, bucket], health: state == .testpaused ? .backingUp : .safe, pendingUploads: state == .testpaused ? 6 : 0)
        case .problem: preview.simulateAttention("Cloud copy 1 refused the password. Check it in the settings, then try again.")
        case .missing: preview.simulateAttention("1 photo is missing in your backup. Album keeps its place: import its file again if you have it.")
        case .moved: preview.simulateAttention("This library came from another Mac. Type your passphrase or your paper key to use it on this Mac.")
        default: break
        }
    }

    /// Goes to the page of the state, as a user does.
    static func showRecovery(in app: AppEnvironment) {
        guard let state = recoveryState, let preview = app.engine as? PreviewEngine else { return }
        let recovery = app.recovery
        switch state {
        case .filling, .later, .paused, .last, .problem, .missing, .list, .unheard: app.route = .backup
        case .inactive, .takeover, .takingover, .uploads, .newerwork, .newertake, .newerlost: app.route = .library(.init())
        case .moved: app.route = .backup
        case _ where state.isOfTheKeys: app.route = .settings
        default: break
        }
        if state == .settingsfound { app.firstRunPostponed = true }
        Task {
            // After the first answers of the engine.
            try? await Task.sleep(for: .milliseconds(700))
            switch state {
            case .welcome: app.showsFirstRun = true
            case .paused, .testpaused: try? await preview.setUploadsPaused(true)
            case .unconfirmed:
                app.keysSetup.showWords()
                await app.keysSetup.createKeys(engine: preview)
                _ = app.keysSetup.leave(acknowledgingLoss: true)
            case .takeover, .newertake: recovery.useThisMac()
            case .takingover, .uploads, .newerlost:
                recovery.useThisMac()
                await recovery.confirmTakeOver()
            case .movedkey, .movedconfirm:
                recovery.useThisMac()
                guard state == .movedconfirm, let flow = recovery.flow else { return }
                flow.typed.first = "a preview passphrase"
                await flow.open()
            case .connect, .archive, .empty, .unreachable, .refused, .driveaway, .nofolder, .unlock, .paper, .unfinished, .both, .wrong,
                 .searching, .confirm, .details, .copies, .note, .failed, .loading, .done, .waiting, .keysonly, .newerdone:
                await showPage(state, in: recovery, preview: preview)
            default: break
            }
        }
    }

    private static func showPage(_ state: RecoveryState, in recovery: RecoveryCenter, preview: PreviewEngine) async {
        recovery.begin()
        guard let flow = recovery.flow, state != .connect, state != .archive, state != .nofolder else { return }
        await flow.lookInPlaces()
        guard flow.page == .unlock, state != .unlock else { return }
        let key = AgeIdentity.generate().bech32
        switch state {
        case .paper: flow.typed.first = key
        case .unfinished: flow.typed.first = String(key.prefix(61))
        default: flow.typed.first = "a preview passphrase"
        }
        guard state != .paper, state != .unfinished else { return }
        await flow.open()
        guard flow.page == .confirm, state != .confirm, state != .copies, state != .details else { return }
        if state == .note, let copy = flow.earlierCopies.first {
            flow.choose(copy.id)
            return
        }
        preview.simulateRecovery {
            switch state {
            case .failed: $0.failure = .backupCheckFailed("Cloud copy 1")
            case .loading: $0.waits = true
            case .newerdone: giveUp(&$0, phase: .fillingIn(done: 3, total: 410))
            default: $0.status = RecoveryStatus(phase: .fillingIn(done: 3, total: 410), waiting: state == .waiting ? waitingPhotos : [])
            }
        }
        await flow.bringBack()
    }

    /// The row of "Keys" that the state shows. Once, when the page opens.
    static func apply(to keys: KeysModel) async {
        guard let state = recoveryState else { return }
        switch state {
        case .passphrase, .changed, .arrived:
            await keys.open(.passphrase)
            guard state != .passphrase else { return }
            (keys.passphrase, keys.again) = ("a preview passphrase", "a preview passphrase")
            await keys.changePassphrase()
        case .check, .right, .other, .paperaway:
            await keys.open(.paperKey)
            guard state != .check else { return }
            keys.paperKey = AgeIdentity.generate().bech32
            await keys.checkPaperKey()
        case .test, .testing, .oldpassphrase, .oldwaits:
            await keys.open(.test)
            guard state != .test else { return }
            keys.typed.first = "a preview passphrase"
            await keys.testRecovery()
        default: break
        }
    }
}
