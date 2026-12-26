import Foundation
@testable import Roll
import RollEngine
import Synchronization
import XCTest

/// The launch check of the helper: answer → nothing; running but silent (a keychain dialog) → nothing; not
/// running → unregister and register once, then look again; still nothing → the "did not start" banner.
final class HelperRepairTests: XCTestCase {
    /// A fake `SMAppService` and helper: `answers` and `running` are queues of results, one per check.
    final class Fake: HelperRepair.Agent, @unchecked Sendable {
        let lock = NSLock()
        var state: EngineSelection.HelperState
        var stateAfterRegister: EngineSelection.HelperState
        var answerQueue: [Bool]
        var runningQueue: [Bool?]
        var calls: [String] = []
        var unregisterError: (any Error)?
        /// `isRunning` answers this when its queue is empty.
        var runningWhenEmpty: Bool? = false

        init(state: EngineSelection.HelperState = .enabled, stateAfterRegister: EngineSelection.HelperState = .enabled,
             answers: [Bool], running: [Bool?] = []) {
            self.state = state
            self.stateAfterRegister = stateAfterRegister
            self.answerQueue = answers
            self.runningQueue = running
        }

        private func record(_ call: String) { lock.withLock { calls.append(call) } }

        var helperState: EngineSelection.HelperState { lock.withLock { state } }

        func unregister() async throws {
            record("unregister")
            if let unregisterError { throw unregisterError }
            lock.withLock { state = .notRegistered }
        }

        func register() throws {
            record("register")
            lock.withLock { state = stateAfterRegister }
        }

        func answers(within timeout: Duration) async -> Bool {
            record("answers")
            return lock.withLock { answerQueue.isEmpty ? false : answerQueue.removeFirst() }
        }

        func isRunning() async -> Bool? {
            record("running")
            return lock.withLock { runningQueue.isEmpty ? runningWhenEmpty : runningQueue.removeFirst() }
        }

        func reconnect() { record("reconnect") }
        func restart() async -> Bool { record("restart"); return true }
    }

    private func repair(_ fake: Fake) -> HelperRepair {
        HelperRepair(agent: fake, firstWait: .milliseconds(10), retryWait: .milliseconds(10), retries: 3,
                     pause: { _ in })
    }

    func testAHelperThatAnswersIsLeftAlone() async {
        let fake = Fake(answers: [true])
        let outcome = await repair(fake).run()
        XCTAssertEqual(outcome, .answering)
        XCTAssertEqual(fake.calls, ["answers"])
    }

    func testARunningHelperThatWaitsForAKeychainDialogIsLeftAlone() async {
        let fake = Fake(answers: [false], running: [true])
        let outcome = await repair(fake).run()
        XCTAssertEqual(outcome, .runningWithoutAnswer)
        XCTAssertEqual(fake.calls, ["answers", "running"])
    }

    func testAHelperThatDoesNotRunIsRegisteredAgainOnce() async {
        let fake = Fake(answers: [false, true], running: [false])
        let outcome = await repair(fake).run()
        XCTAssertEqual(outcome, .repaired)
        XCTAssertEqual(fake.calls, ["answers", "running", "unregister", "register", "reconnect", "answers"])
    }

    func testAnUnknownLaunchdStateIsRepairedToo() async {
        let fake = Fake(answers: [false, true], running: [nil])
        let outcome = await repair(fake).run()
        XCTAssertEqual(outcome, .repaired)
        XCTAssertTrue(fake.calls.contains("unregister"))
    }

    func testAfterTheRepairARunningHelperCounts() async {
        // Registered again, the helper runs but waits (for example for a keychain dialog).
        let fake = Fake(answers: [false, false], running: [false, true])
        let outcome = await repair(fake).run()
        XCTAssertEqual(outcome, .repaired)
        XCTAssertEqual(fake.calls.filter { $0 == "unregister" }.count, 1)
    }

    func testAHelperThatStillDoesNotStartGivesTheBanner() async {
        let fake = Fake(answers: [false], running: [false])
        let outcome = await repair(fake).run()
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(fake.calls.filter { $0 == "unregister" }.count, 1, "once per launch")
        XCTAssertEqual(fake.calls.filter { $0 == "register" }.count, 1, "once per launch")
        XCTAssertEqual(
            HelperRepair.failureMessage,
            "The background helper did not start. Open System Settings > General > Login Items, turn Album off "
                + "and on, then open the app again.")
    }

    func testARegistrationThatNeedsApprovalShowsTheApprovalBanner() async {
        let fake = Fake(stateAfterRegister: .requiresApproval, answers: [false], running: [false])
        let outcome = await repair(fake).run()
        XCTAssertEqual(outcome, .needsApproval)
    }

    func testAFailedUnregisterStillRegisters() async {
        let fake = Fake(answers: [false, true], running: [false])
        fake.unregisterError = CocoaError(.featureUnsupported)
        let outcome = await repair(fake).run()
        XCTAssertEqual(outcome, .repaired)
        XCTAssertTrue(fake.calls.contains("register"))
    }

    func testOnlyAnEnabledHelperIsChecked() async {
        let fake = Fake(state: .requiresApproval, answers: [])
        let outcome = await repair(fake).run()
        XCTAssertEqual(outcome, .notChecked)
        XCTAssertEqual(fake.calls, [])
    }

    func testWaitingForAnAnswerIsBounded() async {
        let fake = Fake(answers: [])
        fake.runningWhenEmpty = true
        let answered = await repair(fake).waitForAnswer(tries: 4)
        XCTAssertFalse(answered)
        XCTAssertEqual(fake.calls.filter { $0 == "answers" }.count, 4, "no endless probe")
    }

    func testWaitingStopsWhenTheHelperStopsRunning() async {
        let fake = Fake(answers: [false], running: [false])
        let answered = await repair(fake).waitForAnswer(tries: 10)
        XCTAssertFalse(answered)
        XCTAssertEqual(fake.calls, ["answers", "running"])
    }

    func testWaitingEndsWithTheFirstAnswer() async {
        let fake = Fake(answers: [false, false, true], running: [true, true])
        let answered = await repair(fake).waitForAnswer(tries: 10)
        XCTAssertTrue(answered)
    }

    func testLaunchctlOutput() {
        let running = "gui/502/app.roll.Roll.Helper = {\n\tactive count = 1\n\tstate = running\n\n\tprogram identifier = x\n"
            + "\tendpoints = {\n\t\t\"app.roll.Roll.Helper\" = {\n\t\t\tstate = active\n\t\t}\n\t}\n}\n"
        XCTAssertEqual(HelperRepair.isRunning(launchctlPrint: running), true)
        let failing = "gui/502/app.roll.Roll.Helper = {\n\tstate = spawn scheduled\n\tlast exit code = 78: EX_CONFIG\n"
            + "\tresource coalition = {\n\t\tstate = active\n\t}\n}\n"
        XCTAssertEqual(HelperRepair.isRunning(launchctlPrint: failing), false)
        XCTAssertNil(HelperRepair.isRunning(launchctlPrint: "Bad request.\nCould not find service"))
    }
}

/// A new build of the app starts the new helper. The old one gets the time to end its work (a video encode).
final class HelperRestartTests: XCTestCase {
    /// launchd with one helper that ends `stays` looks after its SIGTERM.
    private actor Launchd {
        private(set) var calls: [String] = []
        private var pid: Int?
        private var stays: Int
        private var isAsked = false

        init(pid: Int?, stays: Int = 0) { (self.pid, self.stays) = (pid, stays) }

        func run(_ arguments: [String]) -> HelperRestart.Answer {
            if arguments[0] != "print" { calls.append(arguments.joined(separator: " ")) }
            switch arguments[0] {
            case "print":
                if isAsked { if stays == 0 { (pid, isAsked) = (99, false) } else { stays -= 1 } }
                return .init(isDone: true, output: "x = {\n\tstate = running\n" + (pid.map { "\tpid = \($0)\n" } ?? "") + "\t\tpid = 5\n}\n")
            case "kill": isAsked = true
            default: pid = 99
            }
            return .init(isDone: true)
        }
    }

    private func restart(_ launchd: Launchd, looks: Int = 5) async -> Bool {
        await HelperRestart(service: "gui/1/x", launchctl: { await launchd.run($0) }, looks: looks, wait: .zero).run()
    }

    func testTheOldHelperGetsTimeToEnd() async {
        let launchd = Launchd(pid: 12, stays: 3)
        let isDone = await restart(launchd)
        XCTAssertTrue(isDone)
        let calls = await launchd.calls
        XCTAssertEqual(calls, ["kill SIGTERM gui/1/x", "kickstart gui/1/x"])
    }

    func testAHelperThatDoesNotEndIsCutOffAtLast() async {
        let launchd = Launchd(pid: 12, stays: 100)
        _ = await restart(launchd)
        let calls = await launchd.calls
        XCTAssertEqual(calls, ["kill SIGTERM gui/1/x", "kickstart -k gui/1/x"])
    }

    /// An encode that hangs counts as stalled after a minute, and only then it ends in order. launchd and Album wait longer.
    func testNobodyCutsOffAnEncodeThatStillEnds() throws {
        let plist = try XCTUnwrap(NSDictionary(contentsOf: HelperPlistStamp.bundledPlist()))
        let patience = Duration.seconds(try XCTUnwrap(plist["ExitTimeOut"] as? Int, "launchd waits only 20 seconds"))
        XCTAssertGreaterThanOrEqual(patience, .seconds(90))
        let restart = HelperRestart(service: "gui/1/x", launchctl: { _ in nil })
        XCTAssertGreaterThanOrEqual(restart.wait * restart.looks, patience)
    }

    func testAHelperThatDoesNotRunIsStarted() async {
        let launchd = Launchd(pid: nil)
        _ = await restart(launchd)
        let calls = await launchd.calls
        XCTAssertEqual(calls, ["kickstart gui/1/x"])
    }
}

/// The first run may open only with the engine's own answer: in helper mode, not before the helper answered
/// (an unreachable helper's "nothing set up" fallback once opened the first run on a set-up Mac).
@MainActor
final class HelperFirstRunGateTests: XCTestCase {
    func testHelperModeWaitsForAnAnswerBeforeTheFirstRun() {
        let environment = AppEnvironment(engine: PreviewEngine(), mode: .helper)
        XCTAssertFalse(environment.helperAnswered)
        XCTAssertFalse(environment.mayShowFirstRun)
        environment.helperAnswered = true
        XCTAssertTrue(environment.mayShowFirstRun)
        environment.helperRecheckInterval = .seconds(60)
        environment.helperDidNotAnswer(HelperRepair.failureMessage)
        XCTAssertFalse(environment.mayShowFirstRun)
    }

    // MARK: - Launch check outcomes and approval (`HelperLaunchCheck`)

    private func helperEnvironment() -> AppEnvironment {
        AppEnvironment(engine: PreviewEngine(), mode: .helper)
    }

    func testApprovalPathNeverOpensTheFirstRunWithoutAnAnswer() async {
        let environment = helperEnvironment()
        await HelperLaunchCheck.finish(.needsApproval, environment: environment) { XCTFail("no wait"); return true }
        XCTAssertTrue(environment.helperNeedsApproval)
        XCTAssertFalse(environment.helperAnswered)
        XCTAssertFalse(environment.mayShowFirstRun)
    }

    func testAfterApprovalTheBannerStaysUntilTheHelperAnswers() async {
        let environment = AppEnvironment(engine: PreviewEngine(), mode: .helper, helperNeedsApproval: true)
        let order = Mutex<[String]>([])
        await HelperLaunchCheck.approved(environment: environment) {
            order.withLock { $0.append("wait") }
            // Still waiting: neither the banner nor the gate changed yet.
            XCTAssertTrue(environment.helperNeedsApproval)
            XCTAssertFalse(environment.mayShowFirstRun)
            return true
        }
        XCTAssertEqual(order.withLock { $0 }, ["wait"])
        XCTAssertFalse(environment.helperNeedsApproval)
        XCTAssertTrue(environment.helperAnswered)
        XCTAssertNotNil(environment.setup, "the fresh setup came before the gate opened")
        let expected = await environment.engine.setupState()
        XCTAssertEqual(environment.setup, expected)
    }

    func testAfterApprovalAHelperThatDoesNotAnswerGivesTheBanner() async {
        let environment = AppEnvironment(engine: PreviewEngine(), mode: .helper, helperNeedsApproval: true)
        await HelperLaunchCheck.approved(environment: environment) { false }
        XCTAssertFalse(environment.helperAnswered)
        XCTAssertEqual(environment.helperProblem, HelperRepair.failureMessage)
        XCTAssertFalse(environment.mayShowFirstRun)
    }

    func testRepairedRunningAndNotCheckedWaitForARealAnswer() async {
        for outcome in [HelperRepair.Outcome.repaired, .runningWithoutAnswer, .notChecked] {
            let silent = helperEnvironment()
            await HelperLaunchCheck.finish(outcome, environment: silent) { false }
            XCTAssertFalse(silent.helperAnswered, "\(outcome)")
            XCTAssertEqual(silent.helperProblem, HelperRepair.failureMessage, "\(outcome)")

            let answering = helperEnvironment()
            await HelperLaunchCheck.finish(outcome, environment: answering) { true }
            XCTAssertTrue(answering.helperAnswered, "\(outcome)")
            XCTAssertNotNil(answering.setup, "\(outcome)")
            XCTAssertNil(answering.helperProblem, "\(outcome)")
        }
    }

    func testAnAnsweringHelperOpensTheGateAfterTheFreshSetup() async {
        let environment = helperEnvironment()
        await HelperLaunchCheck.finish(.answering, environment: environment) { XCTFail("no wait"); return false }
        XCTAssertTrue(environment.helperAnswered)
        XCTAssertNotNil(environment.setup)
    }

    func testOtherModesDoNotWait() {
        XCTAssertTrue(AppEnvironment(engine: PreviewEngine(), mode: .inProcess).mayShowFirstRun)
        XCTAssertTrue(AppEnvironment(engine: PreviewEngine(), mode: .preview).mayShowFirstRun)
    }
}

// MARK: - Finder folder: a changed helper plist

final class HelperPlistStampTests: XCTestCase {
    func testOnlyAnEnabledRegistrationFromAnotherPlistIsMadeAgain() {
        XCTAssertTrue(HelperPlistStamp.needsNewRegistration(state: .enabled, stored: nil, current: "b"))
        XCTAssertTrue(HelperPlistStamp.needsNewRegistration(state: .enabled, stored: "a", current: "b"))
        XCTAssertFalse(HelperPlistStamp.needsNewRegistration(state: .enabled, stored: "b", current: "b"))
        XCTAssertFalse(HelperPlistStamp.needsNewRegistration(state: .requiresApproval, stored: "a", current: "b"))
        XCTAssertFalse(HelperPlistStamp.needsNewRegistration(state: .notRegistered, stored: nil, current: "b"))
        XCTAssertFalse(HelperPlistStamp.needsNewRegistration(state: .enabled, stored: "a", current: nil))
    }

    func testStampIsSavedOnlyAfterARegistrationFromTheBundledPlist() {
        XCTAssertTrue(HelperPlistStamp.shouldStore(after: .notNeeded, state: .enabled))
        XCTAssertTrue(HelperPlistStamp.shouldStore(after: .unregistered, state: .enabled))
        XCTAssertTrue(HelperPlistStamp.shouldStore(after: .unregistered, state: .requiresApproval))
        // A failed unregister leaves the old registration (it still says enabled): try again next launch.
        XCTAssertFalse(HelperPlistStamp.shouldStore(after: .unregisterFailed, state: .enabled))
        XCTAssertFalse(HelperPlistStamp.shouldStore(after: .unregistered, state: .notRegistered))
        XCTAssertFalse(HelperPlistStamp.shouldStore(after: .notNeeded, state: .unavailable))
    }

    func testStampIsTheHashOfTheBytes() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("stamp-\(UUID().uuidString).plist")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("abc".utf8).write(to: url)
        XCTAssertEqual(
            HelperPlistStamp.stamp(of: url), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        XCTAssertNil(HelperPlistStamp.stamp(of: url.appendingPathExtension("missing")))
    }
}
