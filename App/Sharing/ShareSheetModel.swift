import Observation
import RollEngine
import RollShare

/// What the user chooses in the share sheet, and what the sheet shows. The sheet can be closed at all times: a link that is
/// being made then waits in `ShareCenter`, with its password.
@MainActor
@Observable
final class ShareSheetModel {
    enum Page: Equatable {
        case loading, needsStorage, form
        /// The link is being made, and another sheet asked for it.
        case creating
        case link, closeQuestion, stopQuestion, stopping, forgetQuestion
    }

    let prompt: SharePrompt
    private let center: ShareCenter

    private(set) var plan: SharePlan?
    /// Why there is no plan ("Rome has no photos to share.").
    private(set) var planProblem: String?
    /// Questions about the plan that have no answer yet.
    @ObservationIgnored private var counts = 0
    var allowsRAW = true
    var usesPassword = false {
        didSet { forgetFailure() }
    }
    var password = "" {
        didSet { if password != oldValue { forgetFailure() } }
    }
    /// An update, a stop or a forget waits for its answer.
    private(set) var isWorking = false
    private var workFailure: String?
    private var createdHere = false
    private var isClosed = false
    /// "Close without the password?"
    var asksToClose = false
    var asksToStop: Bool
    /// "Forget the link …?"
    var asksToForget = false
    /// The link was there while this sheet was open: the sheet closes when it is gone.
    private(set) var hadLink = false

    init(prompt: SharePrompt, center: ShareCenter) {
        self.prompt = prompt
        self.center = center
        asksToStop = prompt.asksToStop
    }

    var share: ShareSummary? { center.share(for: prompt) }
    var name: String { share?.title ?? prompt.album ?? "" }

    var page: Page {
        if let share {
            if share.state == .stopping { return asksToForget && canForget ? .forgetQuestion : .stopping }
            if asksToClose, needsCopy { return .closeQuestion }
            return asksToStop ? .stopQuestion : .link
        }
        guard center.isLoaded else { return .loading }
        if isCreating, !createdHere { return .creating }
        return center.canShare ? .form : .needsStorage
    }

    // MARK: Waiting

    private var creation: ShareCenter.Creation? { prompt.album.flatMap { center.creations[$0] } }
    var isCreating: Bool { creation?.isWaiting == true }
    /// Something was sent, and its answer is not there.
    var isWaiting: Bool { isWorking || isCreating }
    /// The sheet cannot go on, or not show all, before the engine answers.
    var needsAnswer: Bool { isWaiting || page == .loading || page == .form && plan == nil && planProblem == nil }
    var failure: String? { workFailure ?? creation?.failure }

    /// The engine does not answer, while this sheet waits for it.
    var silence: String? { needsAnswer ? center.problem : nil }

    /// Only looks: what was sent is never sent again.
    func tryAgain() async {
        if await center.look() { await load() }
    }

    /// Beside a wait: after some seconds it looks whether the engine is there at all. The question about the plan has no time
    /// limit, because a large album takes long. One that got lost is asked again.
    func watchTheWait(every pause: Duration = .seconds(5)) async {
        while needsAnswer {
            guard (try? await Task.sleep(for: pause)) != nil, needsAnswer else { return }
            // On its own: the watch goes on when this question has no answer either.
            if await center.look(), counts == 0 { Task { await load() } }
        }
    }

    // MARK: Before the link

    func load() async {
        guard let album = prompt.album, share == nil, plan == nil else { return }
        planProblem = nil
        counts += 1
        defer { counts -= 1 }
        do {
            plan = try await center.plan(album: album)
            planProblem = nil
        } catch {
            // Silence says nothing about the album: the form waits. Not when the engine answers to everything but this.
            if ShareTexts.isSilence(error), await !center.look() { return }
            if plan == nil { planProblem = ShareTexts.problem(error) }
        }
    }

    /// The first line of the form. nil when nobody counts, because the engine is silent.
    var planWords: String? {
        guard let plan else { return planProblem ?? (silence == nil ? "Counting the photos…" : nil) }
        return isTooLarge(plan) ? ShareTexts.allTooLarge : ShareTexts.plan(plan, allowsRAW: allowsRAW)
    }

    /// Named under the first line, which says it already when it is about all of them.
    var tooLarge: [String] { plan.map { isTooLarge($0) ? [] : $0.leftOut } ?? [] }

    private func isTooLarge(_ plan: SharePlan) -> Bool { plan.photos + plan.videos == 0 && !plan.leftOut.isEmpty }

    /// What is wrong with the password, once there is one to look at.
    var passwordProblem: String? {
        usesPassword && !password.isEmpty ? SharePasswordRules.check(password)?.words : nil
    }

    var canCreate: Bool {
        guard !isWaiting, let plan, plan.photos + plan.videos > 0 else { return false }
        return !(usesPassword && SharePasswordRules.check(password) != nil)
    }

    func suggestPassword() { password = SharePasswordRules.suggestion() }

    func create() async {
        guard canCreate, let album = prompt.album else { return }
        createdHere = true
        await center.create(album: album, password: usesPassword ? password : nil, allowsRAW: allowsRAW)
        if share != nil { password = "" }
    }

    private func forgetFailure() {
        if workFailure != nil { workFailure = nil }
        if let album = prompt.album { center.forgetFailure(album: album) }
    }

    // MARK: The password

    /// Shown once, right after the link was made.
    var newPassword: NewSharePassword? { share.flatMap { center.newPasswords[$0.id] } }
    /// Nobody has it yet, and Album cannot show it again.
    private var needsCopy: Bool { newPassword?.isCopied == false && share?.state != .stopping }
    /// Return closes the sheet. Not while a password shows: the Return for "Create link" can come twice.
    var returnCloses: Bool { newPassword == nil }

    func copyPassword() { if let share { center.copyPassword(share) } }

    /// Escape, "Done", or a click beside the sheet.
    func requestClose() {
        if needsCopy { asksToClose = true } else { closeAnyway() }
    }

    func closeAnyway() {
        isClosed = true
        center.closeSheet()
    }

    // MARK: The link

    /// A link that failed is tried again by itself, but not one that another Mac left.
    var updateWord: String { share.map(ShareTexts.isLeftOver) == true ? "Update link" : "Try again" }

    /// Its stop did not work: the storage can be gone for good.
    var canForget: Bool { share?.state == .stopping && share?.problem != nil }

    func update() async {
        guard let share else { return }
        await work { try await self.center.update(share) }
    }

    /// The videos that the link goes without, because Album or the Mac stopped while they were made.
    var interrupted: [String] { share?.interrupted ?? [] }
    /// A link that another Mac left goes on only with "Update link".
    var canRetryVideos: Bool { !interrupted.isEmpty && share.map(ShareTexts.isLeftOver) != true }

    func retryVideos() async {
        guard let share else { return }
        await work { try await self.center.retryVideos(share) }
    }

    func stop() async {
        guard let share else { return }
        await work { try await self.center.stop(share) }
        if workFailure == nil { asksToStop = false }
    }

    func forget() async {
        guard let share, canForget else { return }
        await work { try await self.center.forget(share) }
    }

    func noteLink() { if share != nil { hadLink = true } }

    /// The link is stopped, or forgotten: nothing is left to show.
    var isOver: Bool { hadLink && share == nil }

    private func work(_ body: () async throws -> Void) async {
        guard !isWorking else { return }
        isWorking = true
        workFailure = nil
        do { try await body() } catch {
            if isClosed { center.tell(ShareTexts.problem(error)) } else { workFailure = ShareTexts.problem(error) }
        }
        isWorking = false
    }
}
