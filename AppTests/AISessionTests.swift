import CoreGraphics
import Foundation
import RollAI
import Synchronization
import XCTest
@testable import Roll

/// The AI edits of one photo: what is asked, saved, held, released, deleted and shown.
@MainActor
final class AISessionTests: XCTestCase {
    /// A library with one photo (id 1) and an AI that answers when the test says so.
    private final class FakeWork: Sendable {
        struct State {
            var family: [FamilyRow.Picture] = [FamilyRow.Picture(id: 1, contentHash: "h1", aspect: 1.5, prompt: nil)]
            var nextID: Int64 = 2
            var asked: [AISession.Attempt] = []
            var answers: [CheckedContinuation<Void, any Error>] = []
            var calls: [String] = []
            var files: [URL] = []
            var addFailures = 0
            var releaseFails = false
            var deleteFails = false
            var hasKey = true
        }
        let state = Mutex(State())
        /// False: every answer comes at once.
        let waits: Bool

        init(waits: Bool = false) { self.waits = waits }

        var calls: [String] { state.withLock { $0.calls } }
        var asked: [AISession.Attempt] { state.withLock { $0.asked } }

        func answer(_ error: (any Error)? = nil) {
            let waiting = state.withLock { state -> CheckedContinuation<Void, any Error>? in
                state.answers.isEmpty ? nil : state.answers.removeFirst()
            }
            if let error { waiting?.resume(throwing: error) } else { waiting?.resume() }
        }

        private func note(_ call: String, _ ids: [Int64]) {
            state.withLock { $0.calls.append("\(call) \(ids.map(String.init).joined(separator: ","))") }
        }

        var work: AISession.Work {
            AISession.Work(
                family: { [self] _ in AISession.Family(originalID: 1, pictures: state.withLock { $0.family }) },
                hasKey: { [self] in state.withLock { $0.hasKey } },
                make: { [self] attempt in
                    state.withLock { $0.asked.append(attempt) }
                    if waits {
                        try await withCheckedThrowingContinuation { continuation in
                            state.withLock { $0.answers.append(continuation) }
                        }
                    }
                    let file = FileManager.default.temporaryDirectory.appending(path: "AISessionTests-\(UUID().uuidString).jpg")
                    try Data([1]).write(to: file)
                    state.withLock { $0.files.append(file) }
                    return file
                },
                add: { [self] source, file, prompt in
                    guard FileManager.default.fileExists(atPath: file.path) else { throw CocoaError(.fileNoSuchFile) }
                    return try state.withLock { state in
                        if state.addFailures > 0 {
                            state.addFailures -= 1
                            throw CocoaError(.fileWriteUnknown)
                        }
                        let id = state.nextID
                        state.nextID += 1
                        state.family.append(FamilyRow.Picture(id: id, contentHash: "h\(id)", aspect: 1.5, prompt: prompt))
                        state.calls.append("add \(id) from \(source)")
                        return id
                    }
                },
                release: { [self] ids in
                    if state.withLock({ $0.releaseFails }) { throw CocoaError(.userCancelled) }
                    note("release", ids)
                },
                delete: { [self] ids in
                    if state.withLock({ $0.deleteFails }) { throw CocoaError(.userCancelled) }
                    note("delete", ids)
                },
                restore: { [self] ids in note("restore", ids) })
        }

        var filesLeft: Int { state.withLock { $0.files }.count { FileManager.default.fileExists(atPath: $0.path) } }
    }

    private var news: [AISession.News] = []

    private func session(_ fake: FakeWork, shown: Int64 = 1) -> AISession {
        news = []
        return AISession(
            family: AISession.Family(originalID: 1, pictures: fake.state.withLock { $0.family }), shownID: shown, work: fake.work,
            tell: { [weak self] _, news in self?.news.append(news) })
    }

    private func ask(_ session: AISession, _ words: String) {
        session.text = words
        session.send()
    }

    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < end else { return XCTFail("timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func painted() -> [CGPoint] { [CGPoint(x: 0.3, y: 0.3), CGPoint(x: 0.5, y: 0.5)] }

    private func paint(_ session: AISession, erases: Bool = false) {
        session.beginStroke(at: painted()[0], brush: 0.2, erases: erases)
        session.moveStroke(to: painted()[1])
        session.endStroke()
    }

    // MARK: Questions and answers

    func testAnAnswerIsSavedHeldAndShown() async {
        let fake = FakeWork(), session = session(fake)
        paint(session)
        ask(session, "  make the tent red \n")
        XCTAssertTrue(session.isWorking)
        XCTAssertEqual(session.text, "  make the tent red \n", "the words stay readable")
        await session.settle()
        XCTAssertEqual(session.state, .resting)
        XCTAssertEqual(fake.asked.map(\.prompt), ["make the tent red"])
        XCTAssertEqual(fake.asked[0].mask?.strokes.count, 1)
        XCTAssertEqual(session.pictures.map(\.id), [1, 2])
        XCTAssertEqual(session.shownID, 2)
        XCTAssertEqual(session.held, [2])
        XCTAssertEqual(fake.calls, ["add 2 from 1"], "no backup before the user leaves")
        XCTAssertEqual(session.text, "")
        XCTAssertTrue(session.mask.isEmpty)
        XCTAssertEqual(session.question, .next)
        XCTAssertEqual(fake.filesLeft, 0)
    }

    func testTheNextMessageStartsFromTheShownPicture() async {
        let fake = FakeWork(), session = session(fake)
        ask(session, "red")
        await session.settle()
        ask(session, "evening")
        await session.settle()
        session.show(1)
        ask(session, "snow")
        await session.settle()
        XCTAssertEqual(fake.asked.map(\.sourceID), [1, 2, 1])
        XCTAssertEqual(session.pictures.map(\.id), [1, 2, 3, 4])
        XCTAssertEqual(session.shownID, 4)
    }

    func testRepeatAsksTheSameAgain() async {
        let fake = FakeWork(), session = session(fake)
        XCTAssertFalse(session.canRepeat)
        paint(session)
        ask(session, "red")
        await session.settle()
        session.text = "something else"
        XCTAssertTrue(session.canRepeat)
        session.repeat()
        await session.settle()
        XCTAssertEqual(fake.asked.count, 2)
        XCTAssertEqual(fake.asked[0], fake.asked[1])
        XCTAssertEqual(session.shownID, 3)
        XCTAssertEqual(session.text, "something else", "words for another question stay")
    }

    func testNothingIsAskedWithoutWordsOrWithoutAKey() async {
        let fake = FakeWork(), session = session(fake)
        ask(session, "  \n")
        XCTAssertFalse(session.isWorking)
        fake.state.withLock { $0.hasKey = false }
        await session.lookForKey()
        XCTAssertEqual(session.question, .needsKey)
        ask(session, "red")
        XCTAssertFalse(session.isWorking)
        XCTAssertTrue(fake.asked.isEmpty)
    }

    func testOneQuestionAtATime() async throws {
        let fake = FakeWork(waits: true), session = session(fake)
        ask(session, "red")
        session.send()
        session.repeat()
        try await waitUntil("the question") { fake.state.withLock { $0.answers.count } == 1 }
        paint(session)
        XCTAssertTrue(session.mask.isEmpty, "no painting while the AI works")
        fake.answer()
        await session.settle()
        XCTAssertEqual(fake.asked.count, 1)
    }

    // MARK: Failure and stop

    func testAFailureKeepsTheWordsAndThePaintedPart() async throws {
        let fake = FakeWork(waits: true), session = session(fake)
        paint(session)
        ask(session, "red")
        try await waitUntil("the question") { fake.state.withLock { $0.answers.count } == 1 }
        fake.answer(AIEditError.timedOut)
        await session.settle()
        XCTAssertEqual(session.state, .failed("The AI took too long. Try again."))
        XCTAssertEqual(session.text, "red")
        XCTAssertFalse(session.mask.isEmpty)
        XCTAssertTrue(session.held.isEmpty)
        XCTAssertEqual(session.pictures.map(\.id), [1])
        session.text = "blue"
        XCTAssertEqual(session.state, .resting, "the line goes when the user types on")
    }

    func testACallThatBreaksInAnUnknownWayIsAFailureToo() async throws {
        let fake = FakeWork(waits: true), session = session(fake)
        ask(session, "red")
        try await waitUntil("the question") { fake.state.withLock { $0.answers.count } == 1 }
        fake.answer(CocoaError(.coderInvalidValue))
        await session.settle()
        XCTAssertEqual(session.state, .failed("This did not work. Try again."))
        // It works again after it.
        session.send()
        try await waitUntil("the question") { fake.state.withLock { $0.answers.count } == 1 }
        fake.answer()
        await session.settle()
        XCTAssertEqual(session.held, [2])
    }

    func testAKeyThatIsGoneAsksForTheKey() async throws {
        let fake = FakeWork(waits: true), session = session(fake)
        ask(session, "red")
        try await waitUntil("the question") { fake.state.withLock { $0.answers.count } == 1 }
        fake.answer(AIEditError.noKey)
        await session.settle()
        XCTAssertEqual(session.question, .needsKey)
        XCTAssertEqual(session.text, "red")
    }

    func testStopDropsTheAnswer() async throws {
        let fake = FakeWork(waits: true), session = session(fake)
        paint(session)
        ask(session, "red")
        try await waitUntil("the question") { fake.state.withLock { $0.answers.count } == 1 }
        session.stop()
        XCTAssertEqual(session.state, .resting)
        XCTAssertEqual(session.text, "red")
        XCTAssertFalse(session.mask.isEmpty)
        // A new question; then the answer of the first one arrives late.
        ask(session, "blue")
        try await waitUntil("the second question") { fake.state.withLock { $0.answers.count } == 2 }
        fake.answer()
        try await waitUntil("the late file") { fake.state.withLock { $0.files.count } == 1 && fake.filesLeft == 0 }
        XCTAssertTrue(session.isWorking, "the late answer does not end the new question")
        XCTAssertEqual(session.pictures.map(\.id), [1])
        fake.answer()
        await session.settle()
        XCTAssertEqual(fake.calls, ["add 2 from 1"])
        XCTAssertEqual(session.pictures.last?.prompt, "blue")
    }

    func testAPaidPictureIsSavedAgainAndNotAskedAgain() async {
        let fake = FakeWork(), session = session(fake)
        fake.state.withLock { $0.addFailures = 1 }
        ask(session, "red")
        await session.settle()
        XCTAssertEqual(session.held, [2], "the second try works")

        fake.state.withLock { $0.addFailures = 2 }
        ask(session, "blue")
        await session.settle()
        XCTAssertEqual(session.state, .failed(AISession.saveFailedText))
        XCTAssertEqual(fake.asked.count, 2)
        XCTAssertEqual(fake.filesLeft, 1)
        session.send()
        await session.settle()
        XCTAssertEqual(fake.asked.count, 2, "nobody pays twice")
        XCTAssertEqual(session.shownID, 3)
        XCTAssertEqual(fake.filesLeft, 0)
    }

    // MARK: Leaving

    func testLeavingStartsTheBackup() async {
        let fake = FakeWork(), session = session(fake)
        ask(session, "red")
        await session.settle()
        ask(session, "blue")
        await session.settle()
        session.close()
        await session.settle()
        XCTAssertEqual(fake.calls.last, "release 2,3")
        XCTAssertTrue(session.held.isEmpty)
        XCTAssertTrue(session.isDone)
        XCTAssertTrue(news.isEmpty)
    }

    func testLeavingWithoutAnEditReleasesNothing() async {
        let fake = FakeWork(), session = session(fake)
        session.close()
        await session.settle()
        XCTAssertEqual(fake.calls, [])
        XCTAssertTrue(session.isDone)
    }

    func testAnAnswerAfterLeavingIsSavedReleasedAndTold() async throws {
        let fake = FakeWork(waits: true), session = session(fake)
        ask(session, "red")
        try await waitUntil("the question") { fake.state.withLock { $0.answers.count } == 1 }
        session.close()
        XCTAssertFalse(session.isDone)
        fake.answer()
        await session.settle()
        XCTAssertEqual(fake.calls, ["add 2 from 1", "release 2"])
        XCTAssertTrue(session.isDone)
        guard case .ready(2)? = news.first, news.count == 1 else { return XCTFail("\(news)") }
    }

    func testAPaidPictureIsSavedAfterTheUserLeft() async {
        let fake = FakeWork(), session = session(fake)
        session.lateTries = [.zero, .milliseconds(5), .milliseconds(5)]
        // Both tries fail, the user leaves, and the library works again a little later.
        fake.state.withLock { $0.addFailures = 3 }
        ask(session, "red")
        await session.settle()
        XCTAssertEqual(session.state, .failed(AISession.saveFailedText))
        session.close()
        XCTAssertFalse(session.isDone)
        await session.settle()
        XCTAssertEqual(fake.calls, ["add 2 from 1", "release 2"])
        XCTAssertEqual(fake.asked.count, 1, "nobody pays twice")
        XCTAssertEqual(fake.filesLeft, 0)
        XCTAssertTrue(session.isDone)
        guard case .ready(2)? = news.first, news.count == 1 else { return XCTFail("\(news)") }
    }

    func testAPaidPictureThatCanNeverBeSavedIsTold() async {
        let fake = FakeWork(), session = session(fake)
        session.lateTries = [.zero, .milliseconds(5)]
        fake.state.withLock { $0.addFailures = 100 }
        ask(session, "red")
        await session.settle()
        session.close()
        await session.settle()
        XCTAssertEqual(fake.filesLeft, 0)
        XCTAssertTrue(session.isDone)
        guard case .text("The AI edit could not be saved")? = news.first, news.count == 1 else { return XCTFail("\(news)") }
    }

    func testAFailureAfterLeavingIsTold() async throws {
        let fake = FakeWork(waits: true), session = session(fake)
        ask(session, "red")
        try await waitUntil("the question") { fake.state.withLock { $0.answers.count } == 1 }
        session.close()
        fake.answer(AIEditError.noInternet)
        await session.settle()
        XCTAssertTrue(session.isDone)
        guard case .failedAlone("There is no internet connection.")? = news.first else { return XCTFail("\(news)") }
    }

    func testTheUserComesBackBeforeTheAnswer() async throws {
        let fake = FakeWork(waits: true), session = session(fake)
        ask(session, "red")
        try await waitUntil("the question") { fake.state.withLock { $0.answers.count } == 1 }
        session.close()
        session.reopen(with: AISession.Family(originalID: 1, pictures: fake.state.withLock { $0.family }), shownID: 1)
        XCTAssertTrue(session.isWorking)
        fake.answer()
        await session.settle()
        XCTAssertTrue(news.isEmpty, "it shows on the screen")
        XCTAssertEqual(session.held, [2])
    }

    func testWhatCannotBeReleasedStaysHeldForTheNextTry() async {
        let fake = FakeWork(), session = session(fake)
        ask(session, "red")
        await session.settle()
        fake.state.withLock { $0.releaseFails = true }
        session.close()
        await session.settle()
        XCTAssertEqual(session.held, [2])
        XCTAssertFalse(session.isDone)
        fake.state.withLock { $0.releaseFails = false }
        await session.release()
        XCTAssertEqual(fake.calls.last, "release 2")
        XCTAssertTrue(session.isDone)
    }

    // MARK: Trash

    private func withThree() -> FakeWork {
        let fake = FakeWork()
        fake.state.withLock { state in
            for id in Int64(2)...4 {
                state.family.append(FamilyRow.Picture(id: id, contentHash: "h\(id)", aspect: 1.5, prompt: "edit \(id)"))
            }
            state.nextID = 5
        }
        return fake
    }

    func testDeletingTheShownOneShowsTheOneBefore() async throws {
        let fake = withThree(), session = session(fake, shown: 3)
        session.trash(3)
        XCTAssertEqual(session.pictures.map(\.id), [1, 2, 4])
        XCTAssertEqual(session.shownID, 2)
        await session.settle()
        XCTAssertEqual(fake.calls, ["delete 3"])
        guard case .deleted(let undo)? = news.first else { return XCTFail("\(news)") }
        undo()
        XCTAssertEqual(session.pictures.map(\.id), [1, 2, 3, 4], "at its old place")
        XCTAssertEqual(session.shownID, 3)
        await session.settle()
        XCTAssertEqual(fake.calls, ["delete 3", "restore 3"])
    }

    func testDeletingAnotherOneKeepsTheShownOne() async {
        let fake = withThree(), session = session(fake, shown: 4)
        session.trash(2)
        XCTAssertEqual(session.shownID, 4)
        session.trash(3)
        session.trash(4)
        XCTAssertEqual(session.shownID, 1)
        XCTAssertEqual(session.pictures.map(\.id), [1])
        await session.settle()
        XCTAssertEqual(fake.calls, ["delete 2", "delete 3", "delete 4"])
    }

    func testTheOriginalIsNeverDeleted() async {
        let fake = withThree(), session = session(fake)
        XCTAssertFalse(session.canTrash(1))
        session.trash(1)
        await session.settle()
        XCTAssertEqual(session.pictures.count, 4)
        XCTAssertEqual(fake.calls, [])
    }

    func testADeletedEditIsNotReleasedAndDoesNotComeBackWithTheNextAnswer() async {
        let fake = FakeWork(), session = session(fake)
        ask(session, "red")
        await session.settle()
        // The fake library still lists it, as the engine does until its call is over.
        session.trash(2)
        await session.settle()
        ask(session, "blue")
        await session.settle()
        XCTAssertEqual(session.pictures.map(\.id), [1, 3])
        session.close()
        await session.settle()
        XCTAssertEqual(fake.calls.last, "release 3")
    }

    func testAnEditThatCannotBeDeletedComesBack() async {
        let fake = withThree(), session = session(fake, shown: 3)
        fake.state.withLock { $0.deleteFails = true }
        session.trash(3)
        await session.settle()
        XCTAssertEqual(session.pictures.map(\.id), [1, 2, 3, 4])
        XCTAssertEqual(session.shownID, 3)
        guard case .text? = news.last else { return XCTFail("\(news)") }
    }

    /// An AI edit whose original is in Recently Deleted: the row has no original, and one picture always stays.
    func testAnEditWithoutItsOriginal() async {
        let fake = withThree()
        fake.state.withLock { $0.family.removeAll { $0.id == 1 || $0.id == 4 } }
        let session = session(fake, shown: 2)
        session.holdsOriginal = true
        XCTAssertEqual(session.visibleID, 2)
        XCTAssertFalse(session.showsOriginalTag)
        session.trash(2)
        XCTAssertEqual(session.shownID, 3)
        XCTAssertFalse(session.canTrash(3))
        XCTAssertEqual(session.question, .next)
    }

    // MARK: Looking

    func testThePointerShowsAPictureForAMoment() {
        let session = session(withThree(), shown: 4)
        XCTAssertFalse(session.showsOriginalTag)
        session.peekID = 1
        XCTAssertEqual(session.visibleID, 1)
        XCTAssertTrue(session.showsOriginalTag)
        XCTAssertFalse(session.canPaint, "the painted part belongs to the shown picture")
        session.peekID = 2
        XCTAssertEqual(session.visibleID, 2)
        XCTAssertFalse(session.showsOriginalTag)
        session.peekID = nil
        XCTAssertEqual(session.visibleID, 4)
        session.holdsOriginal = true
        XCTAssertEqual(session.visibleID, 1)
        XCTAssertTrue(session.showsOriginalTag)
        session.holdsOriginal = false
        XCTAssertEqual(session.shownID, 4)
    }

    func testThePaintedPartGoesToAPictureOfTheSameShapeOnly() {
        let fake = withThree()
        fake.state.withLock { $0.family[2].aspect = 0.8 }
        let session = session(fake)
        paint(session)
        session.show(2)
        XCTAssertFalse(session.mask.isEmpty)
        session.show(3)
        XCTAssertTrue(session.mask.isEmpty)
        XCTAssertEqual(session.mask.aspect, 0.8)
    }

    func testTheQuestionFollowsThePaintedPart() {
        let session = session(FakeWork())
        XCTAssertEqual(session.question, .first)
        paint(session)
        XCTAssertEqual(session.question, .here)
        session.undoStroke()
        XCTAssertEqual(session.question, .first)
        paint(session)
        session.clearMask()
        XCTAssertEqual(session.question, .first)
    }

    func testThePlaceOfTheRowStaysOnceItWasThere() async throws {
        let fake = FakeWork(waits: true), session = session(fake)
        XCTAssertFalse(session.hasRow)
        ask(session, "red")
        XCTAssertTrue(session.hasRow, "room is made when the user sends, not when the answer comes")
        try await waitUntil("the question") { fake.state.withLock { $0.answers.count } == 1 }
        fake.answer(AIEditError.refused)
        await session.settle()
        XCTAssertTrue(session.hasRow)
        XCTAssertFalse(session.showsRow)
    }
}
