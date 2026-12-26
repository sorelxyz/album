import AppKit
import RollEngine
import XCTest
@testable import Roll

/// The share sheet when something takes long or gets lost: a new password is never gone before the user has it, and the
/// sheet can be closed at all times.
@MainActor
final class ShareSheetTests: XCTestCase {
    private let engine = StubEngine()
    private var center: ShareCenter!
    private let toasts = ToastCenter()
    private let password = "kanu-tobi-lise"

    override func setUp() async throws {
        ShareCenter.board = NSPasteboard(name: .init("app.roll.tests"))
        engine.sharing.withLock {
            $0.storage = ShareStorageSettings(
                endpoint: "https://s3.example.test", region: "r", bucket: "shares", accessKeyID: "AK", isTested: true)
            $0.plan = SharePlan(collection: "Rome", photos: 12, videos: 2, rawFiles: 12, bytes: 3, rawBytes: 4, leftOut: [])
        }
        center = ShareCenter(engine: engine, toasts: toasts)
        await center.look()
    }

    /// The sheet that is open now.
    private func sheet() async throws -> ShareSheetModel {
        let model = ShareSheetModel(prompt: try XCTUnwrap(center.prompt), center: center)
        await model.load()
        return model
    }

    private func openSheet(_ album: String = "Rome") async throws -> ShareSheetModel {
        center.open(album: album)
        return try await sheet()
    }

    private func wait(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<400 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("timed out waiting for \(what)")
    }

    /// Presses "Create link" with a password. The answer waits at the gate.
    private func createSlowly(_ model: ShareSheetModel, _ gate: Gate) async -> Task<Void, Never> {
        engine.sharing.withLock { $0.beforeAnswer = { await gate.wait() } }
        model.usesPassword = true
        model.password = password
        let create = Task { await model.create() }
        await wait("the request") { engine.sharing.withLock { !$0.shares.isEmpty } }
        return create
    }

    // MARK: - The password

    func testAPasswordThatNobodyCopiedAsksFirst() async throws {
        let model = try await openSheet()
        model.usesPassword = true
        model.password = password
        XCTAssertTrue(model.returnCloses)
        await model.create()
        XCTAssertFalse(model.returnCloses, "a second Return after Create link would close the sheet")
        model.requestClose()
        XCTAssertNotNil(center.prompt, "the only copy of the password is gone")
        XCTAssertEqual(model.page, .closeQuestion)
        model.asksToClose = false
        XCTAssertEqual(model.page, .link)
        XCTAssertEqual(model.newPassword?.text, password)
        model.copyPassword()
        XCTAssertEqual(ShareCenter.board.string(forType: .string), password)
        model.requestClose()
        XCTAssertNil(center.prompt)
        XCTAssertEqual(center.newPasswords, [:], "it is shown once")
    }

    func testTheQuestionCanBeAnsweredWithYes() async throws {
        let model = try await openSheet()
        model.usesPassword = true
        model.password = password
        await model.create()
        model.requestClose()
        model.closeAnyway()
        XCTAssertNil(center.prompt)
        XCTAssertEqual(center.newPasswords, [:])
    }

    /// The sheet was closed before the answer came: it opens again, with the password.
    func testASheetThatWasClosedComesBackWithItsPassword() async throws {
        let model = try await openSheet(), gate = Gate()
        let create = await createSlowly(model, gate)
        model.requestClose()
        XCTAssertNil(center.prompt, "the sheet can be closed at all times")
        // Opened again before the answer: it sends nothing twice.
        let second = try await openSheet()
        XCTAssertEqual(second.page, .creating)
        await second.create()
        second.requestClose()
        gate.open()
        await create.value
        XCTAssertEqual(engine.sharing.withLock { $0.calls.count }, 1)
        let again = try await sheet()
        XCTAssertEqual(again.page, .link)
        XCTAssertEqual(again.newPassword?.text, password)
    }

    func testItDoesNotTakeThePlaceOfAnotherSheet() async throws {
        let model = try await openSheet(), gate = Gate()
        let create = await createSlowly(model, gate)
        model.requestClose()
        let other = try await openSheet("Oslo")
        gate.open()
        await create.value
        XCTAssertEqual(center.prompt?.album, "Oslo")
        other.requestClose()
        let again = try await sheet()
        XCTAssertEqual(again.name, "Rome")
        XCTAssertEqual(again.newPassword?.text, password)
    }

    func testAFailureAfterTheSheetClosedIsAMessage() async throws {
        let model = try await openSheet(), gate = Gate()
        engine.sharing.withLock { $0.beforeAnswer = { [engine] in
            await gate.wait()
            engine.sharing.withLock { $0.shares = [] }
            throw EngineError.shareStorageNotTested
        } }
        let create = Task { await model.create() }
        await wait("the request") { engine.sharing.withLock { !$0.calls.isEmpty } }
        model.requestClose()
        gate.open()
        await create.value
        XCTAssertNil(center.prompt)
        XCTAssertEqual(toasts.current?.text, EngineError.shareStorageNotTested.localizedDescription)
    }

    // MARK: - An answer that got lost

    /// The helper ended right after it made the link. Only the app knows the password.
    func testALinkWhoseAnswerGotLostKeepsItsPassword() async throws {
        let model = try await openSheet()
        engine.sharing.withLock { $0.beforeAnswer = { throw XPCEngineError.connection("interrupted") } }
        model.usesPassword = true
        model.password = password
        await model.create()
        XCTAssertEqual(model.page, .link)
        XCTAssertEqual(model.newPassword?.text, password)
        XCTAssertNil(model.failure)
    }

    func testALinkThatWasNotMadeCanBeMadeAgain() async throws {
        let model = try await openSheet()
        engine.sharing.withLock { $0.beforeAnswer = { [engine] in
            engine.sharing.withLock { $0.shares = [] }
            throw XPCEngineError.connection("interrupted")
        } }
        await model.create()
        XCTAssertEqual(model.page, .form)
        XCTAssertEqual(model.failure, "The link was not made. Try again.")
        XCTAssertTrue(model.canCreate)
    }

    /// An answer about the time before the new link must not take it away again: the sheet would close with the password.
    func testAnOlderAnswerDoesNotHideANewLink() async throws {
        let model = try await openSheet(), gate = Gate(), asked = Gate()
        engine.sharing.withLock { $0.beforeShares = {
            asked.open()
            await gate.wait()
        } }
        let look = Task { await center.look() }
        await asked.wait()
        engine.sharing.withLock { $0.beforeShares = nil }
        await model.create()
        model.noteLink()
        gate.open()
        _ = await look.value
        XCTAssertNotNil(model.share)
        XCTAssertFalse(model.isOver)
    }

    // MARK: - A video that stopped the Mac

    func testAVideoThatStoppedTheMacIsNamedAndTriedAgain() async throws {
        func show(_ state: ShareSummary.State, _ videos: [String]?, waits: ShareWait? = nil) async -> ShareSummary {
            let share = PreviewEngine.previewShare("Rome", state: state, isOpen: true, waits: waits, interrupted: videos)
            engine.sharing.withLock { $0.shares = [share] }
            await center.look()
            return share
        }
        let share = await show(.ready, ["Concert.MOV"])
        let model = try await openSheet()
        XCTAssertEqual(model.interrupted, ["Concert.MOV"])
        XCTAssertTrue(model.canRetryVideos)
        await model.retryVideos()
        XCTAssertEqual(engine.sharing.withLock { $0.calls }, ["retry videos \(share.id)"])
        XCTAssertEqual(
            ShareTexts.interrupted(["Concert.MOV"]),
            "Not in the link: Concert.MOV. This Mac or Album stopped while Album made the video.")
        XCTAssertEqual(
            ShareTexts.interrupted(["A.MOV", "B.MOV"]),
            "Not in the link: A.MOV and B.MOV. This Mac or Album stopped while Album made these videos.")
        // "Update link" is the way on for a link of another Mac.
        _ = await show(.failed("This link was not finished on your old Mac. Update it or stop it."), ["Concert.MOV"], waits: .user)
        XCTAssertFalse(model.canRetryVideos)
        let hot = await show(.preparing(done: 12, total: 14), nil, waits: .videos)
        XCTAssertFalse(model.canRetryVideos)
        XCTAssertEqual(
            ShareTexts.progress(hot), "12 of 14 uploaded. The videos wait while this Mac is hot or in Low Power Mode.")
    }

    // MARK: - A helper that does not answer

    func testAHelperThatDoesNotAnswerIsNamed() async throws {
        engine.sharing.withLock { ($0.answers, $0.plan) = (false, nil) }
        center = ShareCenter(engine: engine, toasts: toasts)
        let model = try await openSheet()
        XCTAssertEqual(model.page, .loading)
        XCTAssertNil(model.silence)
        await center.look()
        XCTAssertEqual(model.silence, "Album's helper does not answer.")
        engine.sharing.withLock {
            $0.answers = true
            $0.plan = SharePlan(collection: "Rome", photos: 1, videos: 0, rawFiles: 0, bytes: 3, rawBytes: 0, leftOut: [])
        }
        await model.tryAgain()
        XCTAssertNil(model.silence)
        XCTAssertEqual(model.page, .form)
        XCTAssertTrue(model.canCreate)
    }

    func testSilenceDuringARequestIsNamedAndNothingIsSentTwice() async throws {
        let model = try await openSheet(), gate = Gate()
        let create = await createSlowly(model, gate)
        XCTAssertNil(model.silence)
        engine.sharing.withLock { $0.answers = false }
        await model.tryAgain()
        XCTAssertEqual(model.silence, "Album's helper does not answer.")
        engine.sharing.withLock { $0.answers = true }
        await model.tryAgain()
        XCTAssertNil(model.silence)
        gate.open()
        await create.value
        XCTAssertEqual(engine.sharing.withLock { $0.calls.count }, 1)
        XCTAssertEqual(model.newPassword?.text, password)
    }

    /// The usual case: the app knows the links already, and then the helper hangs. The form waits for its numbers.
    func testAFormThatWaitsForItsNumbersSaysThatTheHelperIsSilent() async throws {
        let gate = Gate()
        engine.sharing.withLock { ($0.answers, $0.beforePlan) = (false, { await gate.wait() }) }
        center.open(album: "Rome")
        let model = ShareSheetModel(prompt: try XCTUnwrap(center.prompt), center: center)
        let load = Task { await model.load() }
        XCTAssertEqual(model.page, .form)
        XCTAssertNil(model.silence, "it did not look yet")
        let watch = Task { await model.watchTheWait(every: .milliseconds(10)) }
        await wait("the words about the helper") { model.silence == "Album's helper does not answer." }
        XCTAssertFalse(model.canCreate)
        // "Try again" asks for the numbers once more. The first question never gets its answer.
        engine.sharing.withLock { ($0.answers, $0.beforePlan) = (true, nil) }
        await model.tryAgain()
        XCTAssertNil(model.silence)
        XCTAssertTrue(model.canCreate)
        gate.open()
        _ = await (load.value, watch.value)
    }

    /// The helper ended while it counted. That is no answer about the album: the numbers come when it is back.
    func testAFormGetsItsNumbersWhenTheHelperIsBack() async throws {
        center.recheckPause = .milliseconds(10)
        engine.sharing.withLock { ($0.answers, $0.beforePlan) = (false, { throw XPCEngineError.connection("interrupted") }) }
        center.open(album: "Rome")
        let model = ShareSheetModel(prompt: try XCTUnwrap(center.prompt), center: center)
        await model.load()
        XCTAssertNil(model.planProblem)
        XCTAssertEqual(model.silence, "Album's helper does not answer.")
        engine.sharing.withLock { ($0.answers, $0.beforePlan) = (true, nil) }
        let watch = Task { await model.watchTheWait(every: .milliseconds(10)) }
        await wait("the numbers") { model.canCreate }
        await watch.value
        XCTAssertNil(model.silence)
        // It answers to everything but this: then the form says so, and stops to wait.
        engine.sharing.withLock { $0.beforePlan = { throw XPCEngineError.connection("interrupted") } }
        let other = try await openSheet("Oslo")
        XCTAssertEqual(other.planProblem, "Album's helper does not answer.")
    }

    /// Nothing tells the app that a helper that was silent is back. It has to ask.
    func testTheWordsAboutASilentHelperGoByThemselves() async {
        center.recheckPause = .milliseconds(10)
        engine.sharing.withLock { $0.answers = false }
        await center.look()
        XCTAssertEqual(center.problem, "Album's helper does not answer.")
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertNotNil(center.problem)
        engine.sharing.withLock { $0.answers = true }
        await wait("the end of the silence") { center.problem == nil }
    }

    /// A link that the engine cannot read: the app says so, and calls no link gone.
    func testAProblemWithTheLinksIsShown() async throws {
        let share = PreviewEngine.previewShare("Rome", state: .stopping, isOpen: true)
        engine.sharing.withLock { $0.shares = [share] }
        await center.look()
        engine.sharing.withLock { $0.unreadable = "Rome" }
        await center.look()
        XCTAssertEqual(center.problem, EngineError.shareUnreadable("Rome").localizedDescription)
        XCTAssertEqual(center.shares, [share])
        XCTAssertNil(toasts.current)
    }

    // MARK: - Forget

    /// Only a link whose stop failed. "Gone" would be a lie: its files can still be there.
    func testALinkIsForgottenOnlyAfterAQuestionAndIsNotCalledGone() async throws {
        var share = PreviewEngine.previewShare("Rome", state: .stopping, isOpen: true)
        engine.sharing.withLock { $0.shares = [share] }
        await center.look()
        let model = try await openSheet()
        model.noteLink()
        XCTAssertFalse(model.canForget)
        share.problem = "The storage does not answer."
        engine.sharing.withLock { $0.shares = [share] }
        await center.look()
        XCTAssertTrue(model.canForget)
        model.asksToForget = true
        XCTAssertEqual(model.page, .forgetQuestion)
        XCTAssertEqual(
            ShareTexts.forgetMessage(share),
            "Album cannot remove the files of this link. If the storage still exists, people with the link can open it. Forget it anyway?")
        XCTAssertEqual(engine.sharing.withLock { $0.calls }, [])
        await model.forget()
        await center.look()
        XCTAssertEqual(engine.sharing.withLock { $0.calls }, ["forget \(share.id)"])
        XCTAssertTrue(model.isOver)
        XCTAssertNil(toasts.current, "the files can still be in the storage")
    }
}
