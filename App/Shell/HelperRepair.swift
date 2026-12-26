import Foundation
import os
import RollEngine
import ServiceManagement

/// The launch check of RollHelper in helper mode.
///
/// `SMAppService` can say `.enabled` while launchd cannot start the helper: after an update, its Login Items
/// record can still hold an older copy's launch constraint, and every start fails ("Launch Constraint
/// Violation"). A message to such a helper waits with no answer. So, once per launch:
///
/// 1. The helper answers within `firstWait`: nothing to do.
/// 2. No answer, but launchd runs it: it is busy (for example a keychain dialog): nothing to do.
/// 3. Otherwise the app unregisters and registers its own agent again (the same call as the first launch),
///    connects again and looks again for a while.
/// 4. Still not running: the window shows `failureMessage`.
struct HelperRepair: Sendable {
    /// The helper's registration and connection, as the check needs them (a fake in tests).
    protocol Agent: Sendable {
        var helperState: EngineSelection.HelperState { get }
        func unregister() async throws
        func register() throws
        func answers(within timeout: Duration) async -> Bool
        /// True when launchd runs the helper, false when it does not, nil when unknown.
        func isRunning() async -> Bool?
        func reconnect()
        /// Asks launchd to stop and start the helper again (`HelperRestart`). True when launchctl did.
        func restart() async -> Bool
    }

    enum Outcome: Equatable, Sendable {
        /// The helper is not `.enabled` (it waits for approval, or is not registered): not checked.
        case notChecked
        case answering
        /// launchd runs the helper, but it does not answer yet.
        case runningWithoutAnswer
        /// Registered again; it answers or runs now.
        case repaired
        /// Registered again, and macOS now waits for the user's approval in Login Items.
        case needsApproval
        case failed
    }

    static let failureMessage = "The background helper did not start. Open System Settings > General > Login "
        + "Items, turn Album off and on, then open the app again."

    var agent: any Agent
    var firstWait: Duration = .seconds(5)
    var retryWait: Duration = .seconds(2)
    /// Looks after the repair: `retries` times, `retryWait` apart.
    var retries = 8
    var pause: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }

    private static let log = Logger(subsystem: "app.roll.Roll", category: "engine")

    func run() async -> Outcome {
        guard agent.helperState == .enabled else { return .notChecked }
        if await agent.answers(within: firstWait) {
            Self.log.notice("RollHelper answers.")
            return .answering
        }
        let running = await agent.isRunning()
        if running == true {
            Self.log.notice("RollHelper runs but does not answer yet (it may wait for a keychain dialog). No repair.")
            return .runningWithoutAnswer
        }
        Self.log.error(
            "RollHelper does not answer and launchd does not run it (running: \(String(describing: running), privacy: .public)). Registering it again.")
        do {
            try await agent.unregister()
        } catch {
            Self.log.error("Unregistering RollHelper failed: \(error.localizedDescription, privacy: .public)")
        }
        do {
            try agent.register()
        } catch {
            Self.log.error("Registering RollHelper failed: \(error.localizedDescription, privacy: .public)")
        }
        agent.reconnect()
        if agent.helperState == .requiresApproval {
            Self.log.notice("RollHelper was registered again and waits for approval in Login Items.")
            return .needsApproval
        }
        for _ in 0..<retries {
            if await agent.answers(within: firstWait) {
                Self.log.notice("RollHelper answers after it was registered again.")
                return .repaired
            }
            if await agent.isRunning() == true {
                Self.log.notice("RollHelper runs after it was registered again.")
                return .repaired
            }
            await pause(retryWait)
        }
        Self.log.fault("RollHelper did not start after it was registered again.")
        return .failed
    }

    /// Waits for the helper's first answer, at most `tries` looks `retryWait` apart. Stops early when launchd no
    /// longer runs it. False: the helper did not answer (the window then shows `failureMessage`).
    func waitForAnswer(tries: Int = 12) async -> Bool {
        for attempt in 0..<tries {
            if await agent.answers(within: firstWait) { return true }
            if await agent.isRunning() != true {
                Self.log.error("RollHelper does not answer and launchd does not run it (try \(attempt + 1, privacy: .public)).")
                return false
            }
            await pause(retryWait)
        }
        Self.log.fault("RollHelper runs but did not answer after \(tries, privacy: .public) tries.")
        return false
    }

    /// The job's own `state = …` line (one tab deep) of `launchctl print gui/<uid>/<label>`. Nil when the
    /// output has none (no such job).
    static func isRunning(launchctlPrint output: String) -> Bool? {
        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            guard line.hasPrefix("\tstate = "), !line.hasPrefix("\t\t") else { continue }
            return line.dropFirst("\tstate = ".count).trimmingCharacters(in: .whitespaces) == "running"
        }
        return nil
    }
}

/// What the app does with the launch check's outcome, and after the user approved the helper. `helperAnswered`
/// (the first-run gate) becomes true only after a real answer and a fresh `setup`; never on an approval path.
@MainActor
enum HelperLaunchCheck {
    private static let log = Logger(subsystem: "app.roll.Roll", category: "engine")

    /// `waitForAnswer`: `HelperRepair.waitForAnswer` (bounded). `restartHelper`: `HelperRepair.Agent.restart`, for a
    /// helper that runs another build than the app (nil: never restart).
    static func finish(
        _ outcome: HelperRepair.Outcome, environment: AppEnvironment, waitForAnswer: () async -> Bool,
        restartHelper: (() async -> Bool)? = nil
    ) async {
        switch outcome {
        case .answering:
            await answered(environment, waitForAnswer: waitForAnswer, restartHelper: restartHelper)
        case .repaired, .notChecked, .runningWithoutAnswer:
            if await waitForAnswer() {
                await answered(environment, waitForAnswer: waitForAnswer, restartHelper: restartHelper)
            } else {
                environment.helperDidNotAnswer(HelperRepair.failureMessage)
            }
        case .needsApproval:
            // The approval banner waits for Login Items, then for an answer (`approved`).
            environment.helperNeedsApproval = true
        case .failed:
            environment.helperDidNotAnswer(HelperRepair.failureMessage)
        }
    }

    /// The user turned Roll on in Login Items. The banner stays until the helper answers; the first run may
    /// decide only on the fresh `setup`.
    static func approved(
        environment: AppEnvironment, waitForAnswer: () async -> Bool, restartHelper: (() async -> Bool)? = nil
    ) async {
        if await waitForAnswer() {
            await answered(environment, waitForAnswer: waitForAnswer, restartHelper: restartHelper)
        } else {
            environment.helperDidNotAnswer(HelperRepair.failureMessage)
        }
        environment.helperNeedsApproval = false
    }

    static let noAnswerMessage = "The background helper does not answer. Album keeps trying."

    /// The probe saw an answer: the gate opens only when the full reload is a real answer too.
    private static func answered(
        _ environment: AppEnvironment, waitForAnswer: () async -> Bool, restartHelper: (() async -> Bool)?
    ) async {
        guard await environment.reloadEngineState() else {
            log.error("RollHelper answered the probe but not the reload. The first run waits for a real answer.")
            environment.helperDidNotAnswer(noAnswerMessage)
            return
        }
        if let restartHelper {
            await restartIfStale(environment, waitForAnswer: waitForAnswer, restartHelper: restartHelper)
        }
        environment.helperAnswered = true
    }

    /// True when the running helper is another build than this app (or too old to say which build it is).
    static func isStale(helperBuild: String?, appBuild: String) -> Bool {
        helperBuild != appBuild
    }

    /// A helper that started before this copy of the app was installed still runs its old binary: restart it once
    /// per launch, then wait for its answer.
    private static func restartIfStale(
        _ environment: AppEnvironment, waitForAnswer: () async -> Bool, restartHelper: () async -> Bool
    ) async {
        let helperBuild = environment.status?.build
        let appBuild = RollBuild.current
        guard isStale(helperBuild: helperBuild, appBuild: appBuild) else {
            log.notice("RollHelper runs this app's build (\(appBuild, privacy: .public)).")
            return
        }
        guard !environment.restartedStaleHelper else {
            log.error("RollHelper still runs build \(helperBuild ?? "unknown", privacy: .public), not \(appBuild, privacy: .public), after one restart. No second restart.")
            return
        }
        environment.restartedStaleHelper = true
        log.notice("RollHelper runs build \(helperBuild ?? "unknown", privacy: .public), the app is \(appBuild, privacy: .public): restarting the helper once.")
        guard await restartHelper() else {
            log.error("launchctl could not restart RollHelper.")
            return
        }
        if await waitForAnswer(), await environment.reloadEngineState() {
            log.notice("RollHelper restarted; it runs build \(environment.status?.build ?? "unknown", privacy: .public).")
        } else {
            log.error("RollHelper did not answer after the restart.")
            environment.helperDidNotAnswer(HelperRepair.failureMessage)
        }
    }
}

/// The real agent: `SMAppService`, the XPC client and `launchctl print`.
struct LiveHelperAgent: HelperRepair.Agent {
    let client: XPCEngineClient
    var label = RollXPC.machServiceName

    private var service: SMAppService { SMAppService.agent(plistName: EngineSelection.helperPlistName) }

    var helperState: EngineSelection.HelperState { EngineSelection.state(of: service) }

    func unregister() async throws { try await service.unregister() }

    func register() throws { try service.register() }

    func answers(within timeout: Duration) async -> Bool { await client.answers(within: timeout) }

    func reconnect() { client.reconnect() }

    func restart() async -> Bool {
        let done = await HelperRestart(service: service(label), launchctl: Self.launchctl).run()
        if done { client.reconnect() }
        return done
    }

    func isRunning() async -> Bool? {
        guard let print = await Self.launchctl(["print", service(label)]) else { return nil }
        return HelperRepair.isRunning(launchctlPrint: print.output)
    }

    private func service(_ label: String) -> String { "gui/\(getuid())/\(label)" }

    /// The app is not sandboxed, so it may run launchctl for its own agent. Nil: launchctl did not run.
    private static func launchctl(_ arguments: [String]) async -> HelperRestart.Answer? {
        await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
            process.arguments = arguments
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return HelperRestart.Answer(isDone: process.terminationStatus == 0, output: String(decoding: data, as: UTF8.self))
        }.value
    }
}

/// Starts the helper that is installed now in the place of the running one. The running one gets SIGTERM and time to end its
/// work: `kickstart -k` cuts it off, and a process that is cut off while it encodes a video can take the video encoder of the
/// Mac with it.
struct HelperRestart: Sendable {
    struct Answer: Sendable {
        var isDone: Bool
        var output = ""
    }

    /// `gui/<uid>/<label>`.
    var service: String
    var launchctl: @Sendable ([String]) async -> Answer?
    /// Looks whether it ended: `looks` times, `wait` apart. Longer than launchd waits (`ExitTimeOut` in the helper's plist).
    var looks = 200
    var wait: Duration = .milliseconds(500)

    func run() async -> Bool {
        guard let running = await processID() else { return await start() }
        _ = await launchctl(["kill", "SIGTERM", service])
        for _ in 0..<looks {
            // launchd starts the new one by itself (KeepAlive).
            if await processID() != running { return await start() }
            try? await Task.sleep(for: wait)
        }
        return await start(cutsOff: true)
    }

    private func start(cutsOff: Bool = false) async -> Bool {
        await launchctl(["kickstart"] + (cutsOff ? ["-k"] : []) + [service])?.isDone == true
    }

    private func processID() async -> String? {
        guard let print = await launchctl(["print", service]), print.isDone else { return nil }
        return Self.processID(launchctlPrint: print.output)
    }

    /// The job's own `pid = …` line, one tab deep.
    static func processID(launchctlPrint output: String) -> String? {
        output.split(separator: "\n").first { $0.hasPrefix("\tpid = ") }.map { String($0.dropFirst("\tpid = ".count)) }
    }
}
