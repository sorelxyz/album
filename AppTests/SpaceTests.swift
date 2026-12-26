import AppKit
import RollEngine
import SwiftUI
import XCTest
@testable import Roll

private extension SpaceModel {
    /// The answer to the question that is open.
    func answer(_ isYes: Bool) async {
        if let question { await answer(isYes, to: question) }
    }
}

/// "Space on this Mac" in the settings.
@MainActor
final class SpaceTests: XCTestCase {
    private let gigabyte = SpaceModel.gigabyte

    private func model(limit: Int? = nil, leaving: Int = 0) async -> (SpaceModel, StubEngine) {
        let engine = StubEngine()
        engine.state.withLock { state in
            state.space = SpaceStatus(usedBytes: 40 * SpaceModel.gigabyte, limitBytes: limit.map { Int64($0) * SpaceModel.gigabyte })
            state.preview = SpacePreview(leaving: leaving)
        }
        let model = SpaceModel(engine: engine)
        await model.load()
        return (model, engine)
    }

    private func limits(_ engine: StubEngine) -> [Int64?] { engine.state.withLock { $0.limits } }

    // MARK: The limit

    func testAllOriginalsStayUntilTheUserPicksALimit() async {
        let (model, engine) = await model()
        XCTAssertEqual(model.choice, .all)
        XCTAssertEqual(model.choices, [.all, .limit(10), .limit(25), .limit(50), .limit(100), .limit(250), .limit(500), .other])
        XCTAssertEqual(limits(engine), [])
    }

    func testALimitAsksBeforeAnyOriginalLeaves() async {
        let (model, engine) = await model(leaving: 1240)
        await model.choose(.limit(25))
        XCTAssertEqual(model.question, SpaceModel.Question(gigabytes: 25, preview: SpacePreview(leaving: 1240)))
        XCTAssertEqual(limits(engine), [], "nothing is set before the answer")
        await model.answer(false)
        XCTAssertNil(model.question)
        XCTAssertEqual(limits(engine), [])
        XCTAssertEqual(model.choice, .all)
        await model.choose(.limit(25))
        await model.answer(true)
        XCTAssertEqual(limits(engine), [25 * gigabyte])
        XCTAssertEqual(model.choice, .limit(25))
        await model.answer(true)
        XCTAssertEqual(limits(engine).count, 1, "one answer sets one limit")
    }

    /// Photos came between the question and the answer: the answer is not about them.
    func testMoreOriginalsThanTheQuestionSaidAreAskedAbout() async throws {
        let (model, engine) = await model(leaving: 1240)
        await model.choose(.limit(25))
        engine.state.withLock { $0.preview = SpacePreview(leaving: 1300, leavingBytes: 30 * gigabyte) }
        await model.answer(true)
        XCTAssertEqual(limits(engine), [], "nothing is set before the new answer")
        let question = try XCTUnwrap(model.question)
        XCTAssertTrue(SpaceTexts.question(question).title.contains(1300.formatted()))
        // Fewer need no new question.
        engine.state.withLock { $0.preview = SpacePreview(leaving: 1299, leavingBytes: 30 * gigabyte) }
        await model.answer(true)
        XCTAssertNil(model.question)
        XCTAssertEqual(limits(engine), [25 * gigabyte])
    }

    /// The second question comes up on the screen too, directly after the first, with its own text. The first one also waits
    /// for a user who left the settings and comes back.
    func testTheSecondQuestionShows() async throws {
        let (model, engine) = await model(leaving: 1240)
        await model.choose(.limit(25))
        let window = show(model)
        defer { window.close() }
        for (count, next) in [(1240, 1300), (1300, 1300)] {
            let yes = try await alert(in: window, says: count, yes: "Keep up to 25 GB")
            engine.state.withLock { $0.preview = SpacePreview(leaving: next) }
            yes.performClick(nil)
            try await Task.sleep(for: .milliseconds(300))
        }
        XCTAssertEqual(limits(engine), [25 * gigabyte])
    }

    func testTheQuestionIsTrueWhenNothingCanLeaveYet() async throws {
        let (model, engine) = await model()
        engine.state.withLock { $0.preview = SpacePreview(leaving: 7421, leavingBytes: 187 * gigabyte, block: .recoveryTest(.neverTested)) }
        await model.choose(.limit(25))
        var question = SpaceTexts.question(try XCTUnwrap(model.question))
        XCTAssertEqual(question.title, "Nothing leaves yet")
        XCTAssertTrue(question.message.hasPrefix(
            "Test the recovery first. After that, up to \(7421.formatted()) originals (\(Formats.bytes(187 * gigabyte))) leave this Mac."),
            question.message)
        // The user tested the recovery while the question was open: now they leave at once.
        engine.state.withLock { $0.preview.block = nil }
        await model.answer(true)
        XCTAssertEqual(limits(engine), [])
        question = SpaceTexts.question(try XCTUnwrap(model.question))
        XCTAssertEqual(question.title, "\(7421.formatted()) originals (\(Formats.bytes(187 * gigabyte))) leave this Mac")
        await model.answer(true)
        XCTAssertEqual(limits(engine), [25 * gigabyte])
    }

    func testOriginalsThatAreNotInBothPlacesAreNotPromised() async throws {
        let (model, engine) = await model()
        engine.state.withLock { $0.preview = SpacePreview(waiting: 12) }
        await model.choose(.limit(25))
        var question = SpaceTexts.question(try XCTUnwrap(model.question))
        XCTAssertEqual(question.title, "Nothing leaves yet")
        XCTAssertTrue(question.message.hasPrefix("12 originals are not in both backup places yet."), question.message)
        await model.answer(false)
        engine.state.withLock { $0.preview = SpacePreview(leaving: 3, leavingBytes: gigabyte, waiting: 1) }
        await model.choose(.limit(25))
        question = SpaceTexts.question(try XCTUnwrap(model.question))
        XCTAssertEqual(question.title, "3 originals (\(Formats.bytes(gigabyte))) leave this Mac")
        XCTAssertTrue(question.message.hasSuffix("1 more follows when both backup places have it."), question.message)
        XCTAssertEqual(limits(engine), [])
    }

    func testALimitThatMovesNothingNeedsNoQuestion() async {
        let (model, engine) = await model()
        await model.choose(.limit(100))
        XCTAssertNil(model.question)
        XCTAssertEqual(limits(engine), [100 * gigabyte])
        await model.choose(.all)
        XCTAssertEqual(limits(engine), [100 * gigabyte, nil])
        XCTAssertEqual(model.choice, .all)
    }

    /// "Keys" stands on the same page: after a good test it says "Worked", and this section must not ask for one.
    func testAGoodRecoveryTestEndsTheReason() async throws {
        let engine = StubEngine()
        engine.state.withLock { $0.space = SpaceStatus(usedBytes: 40, limitBytes: 10, blockedReason: SpaceBlock.recoveryTest(.neverTested).message) }
        let model = SpaceModel(engine: engine)
        let follow = Task { await model.follow() }
        defer { follow.cancel() }
        for _ in 0..<500 where model.status == nil { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertNotNil(model.status?.blockedReason)
        engine.state.withLock { $0.space.blockedReason = nil }
        engine.send(.recoveryChanged)
        for _ in 0..<500 where model.status?.blockedReason != nil { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertNil(model.status?.blockedReason)
    }

    func testATypedSize() async {
        let (model, engine) = await model(limit: 50)
        await model.choose(.other)
        XCTAssertTrue(model.isTyping)
        XCTAssertEqual(model.typed, "50")
        for wrong in ["", "0", "-5", "12.5", "many", "100001"] {
            model.typed = wrong
            XCTAssertNil(model.typedGigabytes, wrong)
            await model.useTyped()
        }
        XCTAssertEqual(limits(engine), [])
        model.typed = " 75 "
        await model.useTyped()
        XCTAssertEqual(limits(engine), [75 * gigabyte])
        XCTAssertFalse(model.isTyping)
        XCTAssertEqual(model.choice, .limit(75))
        XCTAssertEqual(model.choices.dropFirst().prefix(5), [.limit(10), .limit(25), .limit(50), .limit(75), .limit(100)])
    }

    func testATypedSizeAsksTooAndCancelLeavesTheField() async {
        let (model, engine) = await model(leaving: 3)
        await model.choose(.other)
        model.typed = "20"
        await model.useTyped()
        XCTAssertEqual(model.question?.gigabytes, 20)
        await model.answer(false)
        XCTAssertTrue(model.isTyping)
        XCTAssertEqual(limits(engine), [])
    }

    func testTheSameLimitAsksNothing() async {
        let (model, engine) = await model(limit: 25, leaving: 9)
        await model.choose(.limit(25))
        XCTAssertNil(model.question)
        XCTAssertEqual(limits(engine), [])
    }

    func testAFailedVideoIsTriedAgainOnlyByAClick() async {
        let (model, engine) = await model()
        XCTAssertEqual(engine.state.withLock { $0.videoRetries }, 0)
        await model.retryCopies()
        XCTAssertEqual(engine.state.withLock { $0.videoRetries }, 1)
    }

    // MARK: One choice after the other

    private struct NoAnswer: LocalizedError { var errorDescription: String? { "The backup helper did not answer in time." } }

    /// Every call about the limit waits for the test.
    private func heldModel(limit: Int? = nil, leaving: Int = 2000) async -> (SpaceModel, StubEngine, HeldCalls) {
        let (model, engine) = await model(limit: limit, leaving: leaving), held = HeldCalls()
        engine.state.withLock { $0.held = held }
        addTeardownBlock { await held.open() }
        return (model, engine, held)
    }

    private func start(_ work: @escaping @MainActor () async -> Void) async {
        Task { await work() }
        try? await Task.sleep(for: .milliseconds(20))
    }

    func testTheQuestionIsAboutTheLastOfTwoChoices() async throws {
        let (model, engine, held) = await heldModel()
        await start { await model.choose(.limit(100)) }
        await start { await model.choose(.limit(25)) }
        XCTAssertEqual(model.choice, .limit(25), "the page shows the last choice while it asks")
        await held.go("ask 100")
        XCTAssertNil(model.question, "nobody wants 100 GB any more")
        engine.state.withLock { $0.preview = SpacePreview(leaving: 3500) }
        await held.go("ask 25")
        XCTAssertEqual(model.question, SpaceModel.Question(gigabytes: 25, preview: SpacePreview(leaving: 3500)))
        await start { await model.answer(true) }
        await held.go("ask 25")
        await held.go("save 25")
        XCTAssertEqual(limits(engine), [25 * gigabyte])
        XCTAssertEqual(model.choice, .limit(25))
    }

    func testALateAnswerForAnOlderChoiceReplacesNoQuestion() async throws {
        let (model, engine, held) = await heldModel()
        await start { await model.choose(.limit(25)) }
        await start { await model.choose(.limit(100)) }
        await held.go("ask 100")
        let question = try XCTUnwrap(model.question)
        XCTAssertEqual(question.gigabytes, 100)
        engine.state.withLock { $0.preview = SpacePreview(leaving: 3500) }
        await held.go("ask 25")
        XCTAssertEqual(model.question, question, "an open question stays as it is")
        engine.state.withLock { $0.preview = SpacePreview(leaving: 2000) }
        await start { await model.answer(true) }
        await held.go("ask 100")
        await held.go("save 100")
        XCTAssertEqual(limits(engine), [100 * gigabyte])
    }

    func testKeepAllAfterAYesWins() async throws {
        for more in [0, 500] {
            let (model, engine, held) = await heldModel()
            await start { await model.choose(.limit(25)) }
            await held.go("ask 25")
            await start { await model.answer(true) }
            XCTAssertEqual(model.work, .asking, "the page says why nothing happens yet")
            await start { await model.choose(.all) }
            await held.go("save all")
            XCTAssertEqual(limits(engine), [nil])
            engine.state.withLock { $0.preview.leaving += more }
            await held.go("ask 25")
            held.open()
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(limits(engine), [nil], "the older yes saves nothing")
            XCTAssertNil(model.question)
            XCTAssertEqual(model.choice, .all)
        }
    }

    /// Two calls that are on their way to the helper at once can overtake each other.
    func testKeepAllDuringASaveIsTheLastWrite() async throws {
        let (model, engine, held) = await heldModel(leaving: 0)
        await start { await model.choose(.limit(100)) }
        await held.go("ask 100")
        await start { await model.choose(.all) }
        XCTAssertEqual(model.choice, .all)
        if await held.isWaiting("save all") { await held.go("save all") }
        await held.go("save 100")
        held.open()
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(limits(engine), [100 * gigabyte, nil])
        XCTAssertEqual(model.choice, .all)
    }

    /// The choice after "Keep all originals" can end with "Cancel": then nothing may leave.
    func testKeepAllIsSavedAlsoWhenAnotherChoiceFollows() async throws {
        let (model, engine, held) = await heldModel(leaving: 0)
        await start { await model.choose(.limit(100)) }
        await held.go("ask 100")
        engine.state.withLock { $0.preview = SpacePreview(leaving: 2000) }
        await start { await model.choose(.all) }
        await start { await model.choose(.limit(25)) }
        if await held.isWaiting("save all") { await held.go("save all") }
        await held.go("save 100")
        if await held.isWaiting("save all") { await held.go("save all") }
        await held.go("ask 25")
        XCTAssertEqual(model.question?.gigabytes, 25)
        await model.answer(false)
        XCTAssertEqual(limits(engine), [100 * gigabyte, nil])
        XCTAssertEqual(model.choice, .all)
    }

    /// The limit that is set now is on its way out: to choose it again is a new choice.
    func testTheSameLimitAfterKeepAllAsksAgain() async throws {
        let (model, engine, held) = await heldModel(limit: 25)
        await start { await model.choose(.all) }
        await start { await model.choose(.limit(25)) }
        await held.go("save all")
        await held.go("ask 25")
        XCTAssertEqual(model.question?.gigabytes, 25)
        XCTAssertEqual(limits(engine), [nil])
    }

    func testThePageSaysThatItAsksThePlaces() async throws {
        let (model, _, held) = await heldModel()
        XCTAssertNil(model.work)
        await start { await model.choose(.limit(25)) }
        XCTAssertEqual(try SpaceTexts.work(XCTUnwrap(model.work)), "Asking your backup places…")
        XCTAssertEqual(model.choice, .limit(25), "“Keep all originals” is another choice now, so the menu can take it")
        await held.go("ask 25")
        XCTAssertNil(model.work)
        await model.answer(false)
        XCTAssertEqual(model.choice, .all)
    }

    func testAnErrorOrNoAnswerSavesNothingAndSaysSo() async throws {
        let (model, engine, held) = await heldModel()
        let says = "“Keep up to 25 GB” is not saved. The backup helper did not answer in time."
        func expectNothing(_ step: String) {
            XCTAssertEqual(model.problem, says, step)
            XCTAssertEqual(limits(engine), [], step)
            XCTAssertNil(model.question, step)
            XCTAssertNil(model.work, step)
            XCTAssertEqual(model.choice, .all, step)
        }
        await start { await model.choose(.limit(25)) }
        await held.go("ask 25", error: NoAnswer())
        expectNothing("the first count")
        for step in ["the count after the yes", "the save"] {
            await start { await model.choose(.limit(25)) }
            XCTAssertNil(model.problem)
            await held.go("ask 25")
            await start { await model.answer(true) }
            if step == "the save" { await held.go("ask 25") }
            await held.go(step == "the save" ? "save 25" : "ask 25", error: NoAnswer())
            expectNothing(step)
        }
        // The error of an older choice says nothing about the last one.
        await start { await model.choose(.limit(100)) }
        await start { await model.choose(.limit(25)) }
        await held.go("ask 100", error: NoAnswer())
        XCTAssertNil(model.problem)
        XCTAssertEqual(model.work, .asking)
    }

    /// A click on a question that is not open any more is no answer to the next one.
    func testAYesCountsOnlyForTheQuestionThatItSaw() async throws {
        let (model, engine) = await model(leaving: 2000)
        await model.choose(.limit(100))
        let old = try XCTUnwrap(model.question)
        engine.state.withLock { $0.preview = SpacePreview(leaving: 3500) }
        await model.choose(.limit(25))
        let new = try XCTUnwrap(model.question)
        await model.answer(true, to: old)
        XCTAssertEqual(limits(engine), [])
        XCTAssertEqual(model.question, new)
        await model.answer(true, to: new)
        XCTAssertEqual(limits(engine), [25 * gigabyte])
    }

    /// A menu that was open when the question came can still choose: the next question is a new alert with its own text. Also
    /// when the Mac is busy, and the page hears of the end of the old question and of the new one at the same time.
    func testTheQuestionForTheNextChoiceHasItsOwnText() async throws {
        for isBusy in [false, true] {
            let (model, engine) = await model(leaving: 2001)
            let window = show(model)
            defer { window.close() }
            await model.choose(.limit(100))
            _ = try await alert(in: window, says: 2001, yes: "Keep up to 100 GB")
            engine.state.withLock { $0.preview = SpacePreview(leaving: 3502) }
            let choice = Task { await model.choose(.limit(25)) }
            if isBusy { Task { usleep(200_000) } }
            await choice.value
            let yes = try await alert(in: window, says: 3502, yes: "Keep up to 25 GB")
            yes.performClick(nil)
            for _ in 0..<500 where limits(engine).isEmpty { try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertEqual(limits(engine), [25 * gigabyte])
            for _ in 0..<500 where window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(2)) }
            XCTAssertNil(window.attachedSheet)
        }
    }

    private func show(_ model: SpaceModel) -> NSWindow {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 900, height: 700), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = NSHostingView(rootView: SpaceSettings(model: model, originals: URL(filePath: "/tmp")))
        window.orderBack(nil)
        return window
    }

    private struct NoQuestion: Error, CustomStringConvertible { var description: String }

    /// The button of the open question, when its text names `count` originals.
    private func alert(in window: NSWindow, says count: Int, yes title: String) async throws -> NSButton {
        func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
            view.map { ($0 as? V).map { [$0] } ?? $0.subviews.flatMap { views(type, in: $0) } } ?? []
        }
        let end = ContinuousClock.now + .seconds(5)
        var texts: [String] = []
        while ContinuousClock.now < end {
            try await Task.sleep(for: .milliseconds(20))
            let sheet = window.attachedSheet?.contentView
            texts = views(NSTextField.self, in: sheet).map(\.stringValue)
            let button = views(NSButton.self, in: sheet).first { $0.title == title }
            if let button, texts.contains(where: { $0.contains(count.formatted()) }) { return button }
        }
        throw NoQuestion(description: "no question about \(count) originals with \"\(title)\", but \(texts)")
    }

    // MARK: Words

    func testTheNumbers() {
        var status = SpaceStatus(usedBytes: 412 * gigabyte)
        XCTAssertEqual(SpaceTexts.used(status), Formats.bytes(412 * gigabyte))
        XCTAssertNil(SpaceTexts.onlyInBackup(status), "with every original here there is nothing to say")
        XCTAssertEqual(SpaceTexts.copies(status), "None yet")
        status.limitBytes = 500 * gigabyte
        status.editingCopiesReady = 1200
        status.editingCopiesTotal = 6200
        XCTAssertEqual(SpaceTexts.used(status), "\(Formats.bytes(412 * gigabyte)) of \(Formats.bytes(500 * gigabyte))")
        XCTAssertEqual(SpaceTexts.onlyInBackup(status), "None")
        XCTAssertEqual(SpaceTexts.copies(status), "\(1200.formatted()) of \(6200.formatted()) ready")
        status.originalsOnlyInBackup = 1
        status.editingCopiesReady = 6200
        XCTAssertEqual(SpaceTexts.onlyInBackup(status), "1 original")
        XCTAssertEqual(SpaceTexts.copies(status), "\(6200.formatted()) ready")
        status.copiesBytes = 7_900_000_000
        XCTAssertEqual(SpaceTexts.copies(status), "\(6200.formatted()) ready, \(Formats.bytes(7_900_000_000))")
    }

    func testKeepAllSaysWhatIsStillOnlyInTheBackup() {
        XCTAssertNil(SpaceTexts.stillAway(SpaceStatus(limitBytes: gigabyte, originalsOnlyInBackup: 3)))
        XCTAssertNil(SpaceTexts.stillAway(SpaceStatus()))
        XCTAssertTrue(SpaceTexts.stillAway(SpaceStatus(originalsOnlyInBackup: 3))?.contains("3 originals are still only in the backup") ?? false)
    }

    func testTheFailedCopiesAreNamedForVoiceOverToo() {
        var status = SpaceStatus(failedVideos: 2, failedPhotos: 1)
        XCTAssertEqual(SpaceTexts.failedCopies(status), "The small copies of 2 videos and 1 photo did not work, so their originals stay.")
        XCTAssertEqual(SpaceTexts.tryAgain(status), "Try again to make the small copies of 2 videos and 1 photo")
        status.failedVideos = 0
        XCTAssertEqual(SpaceTexts.failedCopies(status), "The small copy of 1 photo did not work, so its original stays.")
    }

    func testTheReasonIsOneSentenceAfterWhatHappens() {
        XCTAssertNil(SpaceTexts.blocked(SpaceStatus()))
        XCTAssertEqual(
            SpaceTexts.blocked(SpaceStatus(blockedReason: SpaceBlock.recoveryTest(.neverTested).message)),
            "Nothing leaves this Mac yet. Test the recovery first.")
    }

    /// A test ran: "first" would say that none did. The sentence also stands before "After that, …" in the question.
    func testATestThatFailedOrStoppedIsNamed() {
        for (reason, says) in [
            (RecoveryTestReason.lastTestFailed, "The last test found a problem. Test the recovery again."),
            (.lastTestStopped, "The last test was not complete. Test the recovery again."),
        ] {
            let block = SpaceBlock.recoveryTest(reason)
            XCTAssertEqual(SpaceTexts.blocked(SpaceStatus(blockedReason: block.message)), "Nothing leaves this Mac yet. \(says)")
            let question = SpaceTexts.question(.init(gigabytes: 25, preview: SpacePreview(leaving: 2, leavingBytes: gigabyte, block: block)))
            XCTAssertTrue(question.message.hasPrefix("\(says) After that, up to 2 originals"), question.message)
        }
    }

    func testNothingIsSaidAboutWhatIsNotThere() {
        let status = SpaceStatus()
        XCTAssertNil(SpaceTexts.alwaysHere(status))
        XCTAssertNil(SpaceTexts.failedCopies(status))
        XCTAssertNil(SpaceTexts.damaged(status))
    }

    func testTheQuestionSaysHowManyAndThatTheyStayInTheBackup() {
        let many = SpaceTexts.question(.init(gigabytes: 25, preview: SpacePreview(leaving: 1240, leavingBytes: 30 * gigabyte)))
        XCTAssertEqual(many.title, "\(1240.formatted()) originals (\(Formats.bytes(30 * gigabyte))) leave this Mac")
        XCTAssertTrue(many.message.contains("They stay in both backup places"))
        XCTAssertEqual(many.yes, "Keep up to 25 GB")
        let one = SpaceTexts.question(.init(gigabytes: 25, preview: SpacePreview(leaving: 1, leavingBytes: gigabyte)))
        XCTAssertEqual(one.title, "1 original (\(Formats.bytes(gigabyte))) leaves this Mac")
        XCTAssertTrue(one.message.contains("It stays in both backup places"))
    }

    /// The question about 1,204 originals with a small copy and 310 without one.
    private func copies(_ block: SpaceBlock? = nil, leaving: Int = 1204, library: SpaceBlock? = nil) -> (title: String, message: String) {
        let question = SpaceTexts.question(.init(gigabytes: 25, preview: SpacePreview(
            leaving: leaving, leavingBytes: leaving > 0 ? 32 * gigabyte : 0, afterCopies: 310, afterCopiesBytes: 41 * gigabyte,
            block: library, copiesBlock: block)))
        return (question.title, question.message)
    }

    func testTheQuestionNamesTheOnesThatNeedASmallCopyFirst() {
        let some = "\(1204.formatted()) originals (\(Formats.bytes(32 * gigabyte)))", all = "\(1514.formatted()) originals (\(Formats.bytes(73 * gigabyte)))"
        let others = "310 originals (\(Formats.bytes(41 * gigabyte)))"
        let first = "\(some) leave now. 310 more (\(Formats.bytes(41 * gigabyte))) leave after Album made their small copies."
        var says = copies()
        XCTAssertEqual(says.title, "\(all) leave this Mac")
        XCTAssertTrue(says.message.hasPrefix("\(first) They stay in both backup places"), says.message)
        // Not everything can leave now, and it says why.
        let low = "Album makes small copies first, and it cannot do that now: this Mac has less than 20 GB of free space."
        says = copies(.lowSpace(gigabytes: 20))
        XCTAssertEqual(says.title, "Up to \(all) leave this Mac")
        XCTAssertTrue(says.message.hasPrefix("\(first) \(low) They stay"), says.message)
        // Nothing has a small copy.
        says = copies(leaving: 0)
        XCTAssertEqual(says.title, "\(others) leave this Mac")
        XCTAssertTrue(says.message.hasPrefix("Album makes their small copies first. They stay"), says.message)
        says = copies(.lowSpace(gigabytes: 20), leaving: 0)
        XCTAssertEqual(says.title, "Nothing leaves yet")
        XCTAssertTrue(says.message.hasPrefix("\(low) After that, up to \(others) leave this Mac. They stay"), says.message)
        says = copies(.waitsForPower, leaving: 0)
        XCTAssertEqual(says.title, "Nothing leaves yet")
        XCTAssertTrue(
            says.message.hasPrefix("Album makes small copies first, and it waits until this Mac is on power and not hot. After that, up to"),
            says.message)
        says = copies(.lowSpaceForVideos, leaving: 0)
        XCTAssertEqual(says.title, "Up to \(others) leave this Mac")
        XCTAssertTrue(says.message.hasPrefix(
            "Album makes small copies first, and it cannot do that for videos now: this Mac has less than 20 GB of free space. They stay"),
            says.message)
        // Both are in the way: the recovery test and the space.
        says = copies(.lowSpace(gigabytes: 10), library: .recoveryTest(.neverTested))
        XCTAssertEqual(says.title, "Nothing leaves yet")
        XCTAssertTrue(says.message.hasPrefix(
            "Test the recovery first. After that, up to \(all) leave this Mac. Album makes small copies first, and it cannot do that now: this Mac has less than 10 GB of free space."),
            says.message)
    }

    func testTheQuestionNamesThePlaceThatIsAway() {
        let says = copies(library: .noAnswer(place: "Cloud copy 1"))
        XCTAssertEqual(says.title, "Nothing leaves yet")
        XCTAssertTrue(says.message.hasPrefix(
            "Cloud copy 1 does not answer now. Later, up to \(1514.formatted()) originals (\(Formats.bytes(73 * gigabyte))) leave this Mac. They stay"),
            says.message)
    }

    func testAYesToNothingYetIsNoYesToOriginalsThatLeaveNow() async throws {
        let (model, engine) = await model()
        engine.state.withLock { $0.preview = SpacePreview(afterCopies: 9, afterCopiesBytes: gigabyte, copiesBlock: .waitsForPower) }
        await model.choose(.limit(25))
        XCTAssertNotNil(model.question)
        // The Mac is on power now.
        engine.state.withLock { $0.preview.copiesBlock = nil }
        await model.answer(true)
        XCTAssertEqual(limits(engine), [])
        XCTAssertNotNil(model.question)
        // Small copies that were made meanwhile change nothing for the user.
        engine.state.withLock { $0.preview = SpacePreview(leaving: 4, leavingBytes: 4, afterCopies: 5, afterCopiesBytes: 5) }
        await model.answer(true)
        XCTAssertEqual(limits(engine), [25 * gigabyte])
        // One more is more, whichever it is.
        await model.choose(.limit(10))
        engine.state.withLock { $0.preview.afterCopies = 6 }
        await model.answer(true)
        XCTAssertNotNil(model.question)
        XCTAssertEqual(limits(engine), [25 * gigabyte])
    }

    func testTheWordsArePlain() {
        let status = SpaceStatus(
            usedBytes: 1, limitBytes: 1, originalsOnlyInBackup: 2, originalsWithoutCopy: 3, failedVideos: 2,
            damagedOriginals: ["a", "b"])
        let texts = [
            SpaceTexts.about, SpaceTexts.alwaysHere(status), SpaceTexts.failedCopies(status), SpaceTexts.damaged(status),
            SpaceTexts.question(.init(gigabytes: 1, preview: SpacePreview(leaving: 2, waiting: 2))).message,
            SpaceTexts.stillAway(SpaceStatus(originalsOnlyInBackup: 2)), SpaceBlock.lowSpace(gigabytes: 20).message, SpaceBlock.lowSpaceForVideos.message, SpaceBlock.slowPlaces(name: "A.JPG").message,
            SpaceBlock.interrupted(name: "A").message, SpaceTexts.tryAgain(status),
        ].compactMap(\.self)
        for text in texts {
            for word in ["evict", "cache", "XPC", "catalog", "!", "sync"] { XCTAssertFalse(text.contains(word), "\(word): \(text)") }
        }
    }
}
