import AppKit
import RollCore
import RollEngine
import SwiftUI
import XCTest
@testable import Roll

/// Sharing in the app: what the sheet asks and says, and that a link never counts as stopped before the engine says so.
@MainActor
final class SharingTests: XCTestCase {
    private let engine = StubEngine()
    private var center: ShareCenter!
    private let toasts = ToastCenter()
    private let storage = ShareStorageSettings(
        endpoint: "https://s3.example.test", region: "r", bucket: "shares", accessKeyID: "AK", isTested: true)
    private let plan = SharePlan(
        collection: "Rome", photos: 12, videos: 2, rawFiles: 12, bytes: 300_000_000, rawBytes: 400_000_000, leftOut: [])

    override func setUp() async throws {
        ShareCenter.board = NSPasteboard(name: .init("app.roll.tests"))
        engine.sharing.withLock { [storage, plan] in ($0.storage, $0.plan) = (storage, plan) }
        center = ShareCenter(engine: engine, toasts: toasts)
        await reload()
    }

    private func reload() async {
        center.refresh()
        for _ in 0..<200 where !center.isLoaded { try? await Task.sleep(for: .milliseconds(5)) }
        try? await Task.sleep(for: .milliseconds(30))
    }

    private func set(_ shares: [ShareSummary]) async {
        engine.sharing.withLock { $0.shares = shares }
        await reload()
    }

    private func sheet(_ album: String = "Rome", asksToStop: Bool = false) async -> ShareSheetModel {
        center.open(album: album, asksToStop: asksToStop)
        let model = ShareSheetModel(prompt: center.prompt!, center: center)
        await model.load()
        return model
    }

    // MARK: - The sheet

    func testWithoutATestedStorageTheSheetLeadsToTheSettings() async {
        engine.sharing.withLock { $0.storage?.isTested = false }
        await reload()
        let model = await sheet()
        XCTAssertEqual(model.page, .needsStorage)
        engine.sharing.withLock { $0.storage?.isTested = true }
        await reload()
        XCTAssertEqual(model.page, .form)
    }

    func testAShortPasswordMakesNoLink() async {
        let model = await sheet()
        XCTAssertTrue(model.allowsRAW, "RAW files are on at the start")
        model.usesPassword = true
        XCTAssertFalse(model.canCreate)
        XCTAssertNil(model.passwordProblem, "nothing is typed yet")
        model.password = "sevench"
        XCTAssertFalse(model.canCreate)
        XCTAssertEqual(model.passwordProblem, "The password needs at least 8 characters.")
        await model.create()
        XCTAssertEqual(engine.sharing.withLock { $0.calls }, [])
        model.suggestPassword()
        XCTAssertTrue(model.canCreate)
        XCTAssertGreaterThan(model.password.count, 20)
    }

    func testThePasswordIsShownOnceAndForgotten() async {
        let model = await sheet()
        model.usesPassword = true
        model.password = "kanu-tobi-lise"
        model.allowsRAW = false
        await model.create()
        XCTAssertEqual(engine.sharing.withLock { $0.calls }, ["create Rome kanu-tobi-lise without RAW"])
        XCTAssertEqual(model.page, .link)
        XCTAssertEqual(model.newPassword?.text, "kanu-tobi-lise")
        XCTAssertEqual(model.password, "")
        model.copyPassword()
        model.requestClose()
        let again = await sheet()
        XCTAssertEqual(again.page, .link)
        XCTAssertNil(again.newPassword)
    }

    /// The switch is off: a password that was typed before does not count.
    func testWithoutTheSwitchThereIsNoPassword() async {
        let model = await sheet()
        model.usesPassword = true
        model.password = "kanu-tobi-lise"
        model.usesPassword = false
        await model.create()
        XCTAssertEqual(engine.sharing.withLock { $0.calls }, ["create Rome no password with RAW"])
        XCTAssertNil(model.newPassword)
    }

    func testAFailureStaysOnTheForm() async {
        engine.sharing.withLock { $0.failure = .alreadyShared("Rome") }
        let model = await sheet()
        await model.create()
        XCTAssertEqual(model.page, .form)
        XCTAssertEqual(model.failure, "Rome has a link already.")
        model.usesPassword = true
        XCTAssertNil(model.failure, "the note is about an older try")
        engine.sharing.withLock { $0.plan = nil }
        let empty = await sheet("Oslo")
        XCTAssertFalse(empty.canCreate)
        XCTAssertEqual(empty.planProblem, "Oslo has no photos to share.")
    }

    // MARK: - Stop

    func testAStopAsksAndOnlyTheEngineEndsIt() async throws {
        let share = PreviewEngine.previewShare("Rome", state: .ready, isOpen: true)
        await set([share])
        let model = await sheet(asksToStop: true)
        model.noteLink()
        XCTAssertEqual(model.page, .stopQuestion)
        XCTAssertEqual(engine.sharing.withLock { $0.calls }, [])
        await model.stop()
        XCTAssertEqual(engine.sharing.withLock { $0.calls }, ["stop \(share.id)"])
        await reload()
        XCTAssertEqual(model.page, .stopping)
        XCTAssertFalse(model.isOver)
        XCTAssertNil(toasts.current)

        var stuck = share
        stuck.state = .stopping
        stuck.problem = "The storage does not answer."
        await set([stuck])
        XCTAssertEqual(
            ShareTexts.stopping(try XCTUnwrap(model.share)),
            "The link is still public. The storage does not answer. Album tries again until the files are gone.")
        XCTAssertEqual(ShareTexts.status(stuck), "Still public")
        XCTAssertNil(toasts.current)

        await set([])
        XCTAssertTrue(model.isOver)
        XCTAssertEqual(toasts.current?.text, "The link to Rome is gone")
    }

    /// The helper restarts in the middle of a stop: its silence does not end a link that is still public.
    func testNoAnswerIsNotTheEndOfALink() async throws {
        var share = PreviewEngine.previewShare("Rome", state: .stopping, isOpen: true)
        share.problem = "The storage does not answer."
        await set([share])
        let model = await sheet()
        model.noteLink()
        engine.sharing.withLock { $0.answers = false }
        await reload()
        XCTAssertNil(toasts.current)
        XCTAssertEqual(center.shares, [share])
        XCTAssertEqual(center.storage, storage)
        XCTAssertFalse(model.isOver)
        engine.sharing.withLock { ($0.answers, $0.shares) = (true, []) }
        await reload()
        XCTAssertEqual(toasts.current?.text, "The link to Rome is gone")
    }

    /// Only a link that is being stopped can be called gone.
    func testALinkThatIsMissingForAMomentIsNotCalledGone() async {
        await set([PreviewEngine.previewShare("Rome", state: .ready, isOpen: true)])
        await set([])
        XCTAssertNil(toasts.current)
    }

    // MARK: - Words

    func testWords() {
        XCTAssertEqual(ShareTexts.contents(photos: 1, videos: 0), "1 photo")
        XCTAssertEqual(ShareTexts.contents(photos: 12, videos: 1), "12 photos and 1 video")
        XCTAssertTrue(ShareTexts.plan(plan, allowsRAW: false).contains("300 MB"))
        XCTAssertTrue(ShareTexts.plan(plan, allowsRAW: true).contains("700 MB"))
        XCTAssertEqual(ShareTexts.changes(1), "1 change since you shared")
        XCTAssertEqual(ShareTexts.changes(3), "3 changes since you shared")
        XCTAssertEqual(ShareTexts.names(["a"]), "a")
        XCTAssertEqual(ShareTexts.names(["a", "b", "c"]), "a, b and c")
        XCTAssertEqual(ShareTexts.names(["a", "b", "c", "d", "e"]), "a, b, c and 2 more")
        XCTAssertEqual(ShareTexts.tooLarge(["Concert.MOV"]), "Too large for a link, so it stays out: Concert.MOV")
        // The sentence of the spec, to the letter. Before it, what a visitor sees who opens the RAW file.
        XCTAssertEqual(
            ShareTexts.rawNote,
            "RAW files show the whole picture, without your crop and edits. "
                + "RAW files contain the camera's serial number, and the location if the camera saved it.")
    }

    func testTheStateInWords() {
        func words(_ state: ShareSummary.State, waits: ShareWait? = nil, isOpen: Bool = false) -> String? {
            ShareTexts.progress(PreviewEngine.previewShare("Rome", state: state, isOpen: isOpen, waits: waits))
        }
        XCTAssertNil(words(.ready))
        XCTAssertEqual(words(.preparing(done: 3, total: 14)), "3 of 14 uploaded")
        XCTAssertEqual(words(.preparing(done: 14, total: 14)), "Finishing")
        XCTAssertEqual(words(.failed("The storage does not answer.")), "The storage does not answer. Album tries again.")
        XCTAssertEqual(AlbumActions.title(nil), "Share")
        var changed = PreviewEngine.previewShare("Rome", state: .ready)
        changed.changesSince = 3
        XCTAssertEqual(AlbumActions.title(changed), "Shared, 3 changes")
    }

    /// The same words as for the backup.
    func testAnUploadThatWaitsSaysWhy() {
        func words(_ done: Int, _ waits: ShareWait) -> String? {
            ShareTexts.progress(PreviewEngine.previewShare("Rome", state: .preparing(done: done, total: 14), waits: waits))
        }
        XCTAssertEqual(words(5, .paused(.lowBattery)), "5 of 14 uploaded. Waits for power.")
        XCTAssertEqual(words(5, .paused(.noNetwork)), "5 of 14 uploaded. Waits for the internet.")
        XCTAssertEqual(words(5, .paused(.expensiveNetwork)), "5 of 14 uploaded. Waits for another network.")
        XCTAssertEqual(words(5, .paused(.missingKeys)), "5 of 14 uploaded. Waits for your keys.")
        XCTAssertEqual(words(5, .paused(.userPaused)), "5 of 14 uploaded. Paused.")
        XCTAssertEqual(words(0, .paused(.lowBattery)), "Waits for power.")
        XCTAssertEqual(words(0, .backup), "Starts after the backup.")
        XCTAssertEqual(words(5, .backup), "5 of 14 uploaded. Goes on after the backup.")
        XCTAssertEqual(words(0, .backupPlace), "Waits until a backup place answers.")
        XCTAssertEqual(words(5, .backupPlace), "5 of 14 uploaded. Waits until a backup place answers.")
        // The files of a deleted photo are gone, and the list of the link still names it.
        let left = "A photo is leaving this link. Its name and date stay there until a backup place answers."
        XCTAssertEqual(words(5, .listOfPhotos), "5 of 14 uploaded. " + left)
        let open = PreviewEngine.previewShare("Rome", state: .ready, isOpen: true, waits: .listOfPhotos)
        for words in [ShareTexts.progress(open), ShareTexts.status(open)] { XCTAssertEqual(words, left) }
        XCTAssertEqual(AlbumActions.title(open), "Shared, not up to date")
        let failed = PreviewEngine.previewShare("Rome", state: .failed("The storage does not answer."), waits: .paused(.noNetwork))
        XCTAssertEqual(ShareTexts.progress(failed), "The storage does not answer. Waits for the internet.")
    }

    /// People can open a link whose update failed: it is shared.
    func testAFailedLinkThatIsOpenIsNotCalledUnshared() {
        func share(_ state: ShareSummary.State, _ isOpen: Bool, problem: String? = nil) -> ShareSummary {
            PreviewEngine.previewShare("Rome", state: state, isOpen: isOpen, problem: problem)
        }
        let failed = ShareSummary.State.failed("The storage does not answer.")
        XCTAssertEqual(AlbumActions.title(share(failed, true)), "Shared, not up to date")
        XCTAssertEqual(AlbumActions.title(share(failed, false)), "Not shared yet")
        XCTAssertEqual(
            ShareTexts.progress(share(failed, true)),
            "The link is not up to date. The storage does not answer. Album tries again.")
        XCTAssertEqual(AlbumActions.title(share(.stopping, true)), "Stopping")
        XCTAssertEqual(AlbumActions.title(share(.stopping, true, problem: "x")), "Still public")
        XCTAssertEqual(ShareTexts.status(share(.stopping, true, problem: "x")), "Still public")
        XCTAssertEqual(AlbumActions.title(share(.stopping, false, problem: "x")), "Not deleted yet")
    }

    /// Nobody could ever open it: the texts about the stop do not say that people can.
    func testTheStopOfALinkThatNeverOpened() {
        let open = PreviewEngine.previewShare("Rome", state: .stopping, isOpen: true)
        var closed = PreviewEngine.previewShare("Rome", state: .stopping, isOpen: false)
        XCTAssertEqual(ShareTexts.stopping(open), "People can open the link until all files are deleted.")
        XCTAssertEqual(ShareTexts.stopping(closed), "Album deletes the files that are already in the storage.")
        closed.problem = "The storage does not answer."
        XCTAssertEqual(
            ShareTexts.stopping(closed),
            "Some files are still in the storage. The storage does not answer. Album tries again until they are gone.")
        XCTAssertTrue(ShareTexts.stopMessage(open).contains("the page and all files"))
        XCTAssertTrue(ShareTexts.stopMessage(closed).contains("The link never opens"))
    }

    /// No text says "nobody" or "everybody" when Album does not know it.
    func testALinkThatPeopleMayBeAbleToOpen() {
        func share(_ state: ShareSummary.State, isOpen: Bool = false, mayBeOpen: Bool = true, problem: String? = nil) -> ShareSummary {
            PreviewEngine.previewShare(
                "Rome", state: state, isOpen: isOpen, problem: problem, rawFiles: 3, mayBeOpen: mayBeOpen)
        }
        let failed = share(.failed("The storage does not answer."))
        XCTAssertEqual(AlbumActions.title(failed), "Maybe shared")
        XCTAssertEqual(ShareTexts.audience(failed), "People may be able to open this link.")
        XCTAssertEqual(ShareTexts.raw(failed), "People may be able to download RAW files.")
        XCTAssertEqual(ShareTexts.mark(failed), "maybe shared with a link")
        XCTAssertEqual(ShareTexts.copied(failed), "The link is copied")
        XCTAssertTrue(ShareTexts.stopMessage(failed).contains("After that nobody can open it"))
        XCTAssertEqual(ShareTexts.stopping(share(.stopping)), "People may be able to open the link until all files are deleted.")
        let stuck = share(.stopping, problem: "The storage does not answer.")
        XCTAssertEqual(
            ShareTexts.stopping(stuck),
            "People may still be able to open the link. The storage does not answer. Album tries again until the files are gone.")
        XCTAssertEqual(ShareTexts.stopWord(stuck), "Maybe public")
        XCTAssertEqual(
            ShareTexts.forgetMessage(stuck),
            "Album cannot remove the files of this link. If the storage still exists, people with the link may be able to open it. Forget it anyway?")

        // And one that never opened.
        let closed = share(.stopping, mayBeOpen: false, problem: "x")
        XCTAssertEqual(
            ShareTexts.forgetMessage(closed),
            "Album cannot remove the files of this link. If the storage still exists, they stay there. Nobody can open the link. Forget it anyway?")
        XCTAssertEqual(ShareTexts.mark(closed), "has a link that nobody can open")
        let preparing = share(.preparing(done: 1, total: 3), mayBeOpen: false)
        XCTAssertEqual(ShareTexts.raw(preparing), "People will be able to download RAW files.")
        XCTAssertEqual(ShareTexts.mark(preparing), "has a link that nobody can open")
        let open = share(.ready, isOpen: true, mayBeOpen: false)
        XCTAssertEqual(ShareTexts.raw(open), "People can download RAW files.")
        XCTAssertEqual(ShareTexts.mark(open), "shared with a link")
        XCTAssertNil(ShareTexts.raw(PreviewEngine.previewShare("Rome", state: .ready, isOpen: true)))
    }

    func testALinkWithoutItsAlbumSaysOnlyWhatCanBeDone() {
        func share(_ state: ShareSummary.State, isOpen: Bool = false, waits: ShareWait? = nil) -> ShareSummary {
            var share = PreviewEngine.previewShare("Rome", state: state, isOpen: isOpen, waits: waits, rawFiles: 3)
            share.collection = nil
            return share
        }
        XCTAssertEqual(ShareTexts.albumGone(share(.ready, isOpen: true)), "The album is gone. The link still shows its photos.")
        XCTAssertEqual(
            ShareTexts.albumGone(share(.preparing(done: 1, total: 3))), "The album is gone. The link will show its photos.")
        let held = share(.failed("This link was not finished on your old Mac. Update it or stop it."), waits: .user)
        XCTAssertEqual(
            ShareTexts.progress(held), "This link is from before your library moved, and its album is gone. You can only stop it.")
        XCTAssertEqual(ShareTexts.audience(held), "Nobody can open this link.")
        XCTAssertNil(ShareTexts.albumGone(held))
        XCTAssertNil(ShareTexts.raw(held))
        XCTAssertNil(ShareTexts.albumGone(PreviewEngine.previewShare("Rome", state: .ready, isOpen: true)))
    }

    /// Three answers to one question: did the old Mac finish it?
    func testTheWordsForALinkFromAnotherMac() {
        func words(isOpen: Bool, mayBeOpen: Bool) -> String? {
            ShareTexts.progress(PreviewEngine.previewShare(
                "Rome", state: .failed("This link was not finished on your old Mac. Update it or stop it."), isOpen: isOpen,
                waits: .user, mayBeOpen: mayBeOpen))
        }
        XCTAssertEqual(words(isOpen: true, mayBeOpen: false), "This link is from before your library moved. Update it or stop it.")
        XCTAssertEqual(
            words(isOpen: false, mayBeOpen: true),
            "Album does not know whether this link is complete. Update it or stop it.")
        XCTAssertEqual(words(isOpen: false, mayBeOpen: false), "This link was not finished on your old Mac. Update it or stop it.")
    }

    /// The user can have stopped it on the other Mac. Until the storage answers, Album says that it looks, and never that the link
    /// is there.
    func testTheWordsWhileAlbumLooksForALink() async {
        let words = "This link is from before your library moved. Update it or stop it."
        func share(_ state: ShareSummary.State) -> ShareSummary {
            PreviewEngine.previewShare("Rome", state: state, waits: .look, mayBeOpen: true)
        }
        let held = share(.failed(words)), asked = share(.preparing(done: 5, total: 14))
        XCTAssertEqual(ShareTexts.progress(held), words + " Album first looks whether this link still exists.")
        XCTAssertEqual(ShareTexts.progress(asked), "Album first looks whether this link still exists.")
        XCTAssertEqual(
            ShareTexts.progress(share(.failed("The storage does not answer."))),
            "The storage does not answer. Album first looks whether this link still exists.")
        for share in [held, asked] { XCTAssertEqual(ShareTexts.audience(share), "People may be able to open this link.") }
        var alone = held
        alone.collection = nil
        XCTAssertEqual(
            ShareTexts.progress(alone),
            "This link is from before your library moved, and its album is gone. Album first looks whether this link still exists.")
        XCTAssertNil(ShareTexts.albumGone(alone))
        await set([held])
        let model = await sheet()
        XCTAssertEqual(model.updateWord, "Update link")
    }

    /// After a recovery the link waits for the user: Album does not try again.
    func testALinkFromAnotherMacIsNotTriedAgain() async {
        let words = "This link was not finished on your old Mac. Update it or stop it."
        let share = PreviewEngine.previewShare("Rome", state: .failed(words), waits: .user)
        XCTAssertEqual(ShareTexts.progress(share), words)
        await set([share])
        let model = await sheet()
        XCTAssertEqual(model.updateWord, "Update link")
    }

    func testTheWordsAfterACopy() async {
        center.copyLink(PreviewEngine.previewShare("Rome", state: .ready, isOpen: true))
        XCTAssertEqual(toasts.current?.text, "The link is copied")
        center.copyLink(PreviewEngine.previewShare("Rome", state: .preparing(done: 1, total: 2), isOpen: false))
        XCTAssertEqual(toasts.current?.text, "The link is copied. It opens when all files are there.")
    }

    func testAnAlbumWithOnlyTooLargeVideosHasNoLink() async {
        engine.sharing.withLock { [plan] in
            var large = plan
            (large.photos, large.videos, large.leftOut) = (0, 0, ["Concert.MOV", "Dance.MOV"])
            $0.plan = large
        }
        let model = await sheet()
        XCTAssertFalse(model.canCreate)
        XCTAssertEqual(model.planWords, "All videos of this album are too large for a link.")
    }

    // MARK: - Settings

    func testTheFormTestsAndForgetsTheSecretKey() async {
        let form = SharingForm()
        // A region that the person did not choose must not look chosen.
        XCTAssertEqual([form.endpoint, form.region, form.bucket], ["", "", ""])
        XCTAssertEqual(form.problem, "Type the endpoint.")
        form.endpoint = "https://s3.example.test"
        XCTAssertEqual(form.problem, "Type the region.")
        form.region = "r"
        XCTAssertEqual(form.problem, "Type the bucket name.")
        form.bucket = " my-shares "
        form.accessKeyID = "AK"
        XCTAssertEqual(form.problem, "Type the secret key.")
        form.secret = "SK"
        XCTAssertNil(form.problem)
        XCTAssertNil(form.settings.publicAddress)
        await form.test(engine: engine)
        XCTAssertEqual(engine.sharing.withLock { $0.calls }, ["test my-shares SK"])
        XCTAssertEqual(form.phase, .works("Sharing works."))
        XCTAssertEqual(form.secret, "", "the secret key stayed in the app")

        engine.sharing.withLock { $0.failure = .shareStorageIsBackup }
        await form.test(engine: engine)
        XCTAssertEqual(form.phase, .failed(EngineError.shareStorageIsBackup.localizedDescription))
        XCTAssertEqual(engine.sharing.withLock { $0.calls }.last, "test my-shares same key")
    }

    /// The result is about the settings that were tested, and about no other.
    func testAnOldResultGoesWithAnEdit() async {
        for edit in [
            { $0.endpoint = "x" }, { $0.region = "x" }, { $0.bucket = "x" }, { $0.accessKeyID = "x" }, { $0.secret = "x" },
            { $0.publicAddress = "x" },
        ] as [(SharingForm) -> Void] {
            engine.sharing.withLock { $0.testResult = .init(ok: false, message: "No.") }
            let form = filledForm()
            await form.test(engine: engine)
            XCTAssertEqual(form.phase, .failed("No."))
            XCTAssertEqual(form.secret, "SK", "the person would have to type it again")
            edit(form)
            XCTAssertEqual(form.phase, .idle)
        }
    }

    private func filledForm() -> SharingForm {
        let form = SharingForm()
        (form.endpoint, form.region, form.bucket) = ("https://s3.example.test", "r", "shares")
        (form.accessKeyID, form.secret) = ("AK", "SK")
        return form
    }

    /// The person closed the form in the middle of a test: its result does not wait there.
    func testAClosedFormHasNoResult() async {
        let gate = Gate()
        engine.sharing.withLock { ($0.duringTest, $0.testResult) = ({ await gate.wait() }, .init(ok: false, message: "No.")) }
        let form = filledForm()
        let test = Task { await form.test(engine: engine) }
        while form.phase != .working { await Task.yield() }
        form.reset(saved: storage)
        XCTAssertEqual(form.phase, .idle)
        XCTAssertEqual(form.secret, "")
        gate.open()
        await test.value
        XCTAssertEqual(form.phase, .idle)
        // The test passed after all: "Change" shows what the engine saved.
        var other = storage
        other.bucket = "other-shares"
        form.reset(saved: other)
        XCTAssertEqual(form.settings.bucket, "other-shares")
    }

    func testATestWithoutAnAnswerSaysSo() async {
        engine.sharing.withLock { $0.duringTest = { throw XPCEngineError.timedOut("testShareStorage") } }
        let form = filledForm()
        await form.test(engine: engine)
        XCTAssertEqual(form.phase, .failed("The test did not end. Test again."))
    }

    func testTheFormRefusesALocalZone() {
        let form = filledForm()
        (form.endpoint, form.region) = ("s3.us-east-lz-nyc-a.cloud.ovh.us", "us-east-lz-nyc-a")
        XCTAssertEqual(form.problem, "Sharing does not work in a Local Zone, so make the bucket in another region.")
    }

    /// A new Mac knows the links and not their storage: the form has all but the keys.
    func testLinksWithoutAStorageFillTheForm() {
        let form = SharingForm()
        form.fill(from: ShareBucket(
            endpoint: "https://s3.example.test", region: "r", bucket: "album-shares", publicAddress: "https://photos.example.test"))
        XCTAssertEqual(form.settings, ShareStorageSettings(
            endpoint: "https://s3.example.test", region: "r", bucket: "album-shares", accessKeyID: "",
            publicAddress: "https://photos.example.test"))
        XCTAssertFalse(form.isSaved)
        XCTAssertEqual(form.problem, "Type the access key.")
        XCTAssertEqual(
            ShareTexts.bucketOfLinks("album-shares"),
            "Your links are in the bucket “album-shares”. Enter its key to change or stop them.")
    }

    /// The policy in the document is the one that the settings copy, and it names one bucket.
    func testThePolicyIsTheOneInTheDocument() throws {
        let policy = SharePolicy.json(bucket: "my-shared-albums")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(policy.utf8)) as? [String: Any])
        let statement = try XCTUnwrap((object["Statement"] as? [[String: Any]])?.first)
        XCTAssertEqual(statement["Resource"] as? [String], ["arn:aws:s3:::my-shared-albums", "arn:aws:s3:::my-shared-albums/*"])
        XCTAssertFalse((statement["Action"] as? [String] ?? []).contains { $0.contains("*") })
        let document = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appending(path: "docs/SHARING.md")
        XCTAssertTrue(try String(contentsOf: document, encoding: .utf8).contains(policy))
    }

    // MARK: - The window

    func testTheSheetIsOverTheWindowAndClosesAlone() async throws {
        let environment = AppEnvironment(engine: engine)
        let controller = MainWindowController(environment: environment)
        environment.showsFirstRun = false
        func sheets() -> Int {
            controller.window?.contentView?.subviews.count { $0 is NSHostingView<ShareSheet> } ?? 0
        }
        environment.sharing.open(album: "Rome")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sheets(), 1)
        let requests = environment.searchFocusRequest
        controller.focusSearch()
        XCTAssertEqual(environment.searchFocusRequest, requests, "the search opened under the sheet")
        environment.sharing.prompt = nil
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sheets(), 0)
    }
}
