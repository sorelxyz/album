import AppKit
import Observation
import RollEngine

/// The open share sheet: an album, or a link whose album is gone.
struct SharePrompt: Equatable {
    var album: String?
    var shareID: String?
    /// Opens at "Stop sharing …?".
    var asksToStop = false
}

/// A password that Album shows once. It is only here, until the sheet with it closes.
struct NewSharePassword: Equatable {
    var text: String
    var isCopied = false
}

/// The links of the library, as the engine reports them, the ones that are being made, and the sheet that shows one.
@MainActor
@Observable
final class ShareCenter {
    /// "Create link" was pressed. The sheet can be closed meanwhile: the password waits here.
    struct Creation: Equatable {
        var password: String?
        var isCopied = false
        var isWaiting = true
        /// The answer got lost, so nobody knows whether there is a link. The next look at the links says so.
        var isUnknown = false
        var failure: String?
    }

    private(set) var shares: [ShareSummary] = []
    private(set) var storage: ShareStorageSettings?
    /// False until the engine answered once.
    private(set) var isLoaded = false
    /// Why the last look at the links did not work. The links from before stay.
    private(set) var problem: String?
    /// By the name of the album.
    private(set) var creations: [String: Creation] = [:]
    /// By the id of the link.
    private(set) var newPasswords: [String: NewSharePassword] = [:]
    var prompt: SharePrompt?

    @ObservationIgnored private let engine: any RollEngineAPI
    @ObservationIgnored private let toasts: ToastCenter
    @ObservationIgnored private let reload = Coalescer()
    /// How often a silent engine is asked again.
    @ObservationIgnored var recheckPause: Duration = .seconds(5)
    @ObservationIgnored private var recheck: Task<Void, Never>?
    /// The number of the newest look, and of the newest answer that is shown.
    @ObservationIgnored private var asked = 0
    @ObservationIgnored private var shown = 0
    /// New links whose sheet was closed before the answer came.
    @ObservationIgnored private var unseen: [String] = []
    /// Links that the user forgot: they are not "gone", because their files can still be there.
    @ObservationIgnored private var forgotten: Set<String> = []

    init(engine: any RollEngineAPI, toasts: ToastCenter) {
        self.engine = engine
        self.toasts = toasts
    }

    var canShare: Bool { storage?.isTested == true }

    /// A new Mac knows the links, and not their storage.
    var lostBucket: ShareBucket? { storage == nil ? shares.lazy.compactMap(\.bucket).first : nil }

    func share(album: String) -> ShareSummary? { shares.first { $0.collection == album } }
    func share(id: String) -> ShareSummary? { shares.first { $0.id == id } }

    /// The link that a sheet is about.
    func share(for prompt: SharePrompt) -> ShareSummary? {
        prompt.shareID.flatMap(share(id:)) ?? prompt.album.flatMap(share(album:))
    }

    // MARK: Look

    func refresh() {
        reload.run { [weak self] in _ = await self?.look() }
    }

    /// Asks the engine now, with the time limit of a read. False when there is no answer (the helper restarts, or hangs):
    /// that changes nothing, because a link that is not in an empty answer would count as gone.
    @discardableResult
    func look() async -> Bool {
        asked += 1
        let number = asked
        async let shares = engine.shares()
        async let storage = engine.shareStorage()
        do {
            let (newShares, newStorage) = try await (shares, storage)
            // A newer answer is here already, or a new link that this one does not know.
            if number > shown {
                shown = number
                take(newShares, newStorage)
            }
            return true
        } catch {
            if number > shown {
                problem = ShareTexts.problem(error)
                if ShareTexts.isSilence(error) { lookAgainLater() }
            }
            return false
        }
    }

    /// Nothing tells the app that a silent engine is back, and the words about it must not stay.
    private func lookAgainLater() {
        guard recheck == nil else { return }
        recheck = Task { [weak self] in
            while let pause = self?.recheckPause, (try? await Task.sleep(for: pause)) != nil, let self {
                await self.look()
                guard self.problem == ShareTexts.noAnswer else { break }
            }
            self?.recheck = nil
        }
    }

    private func take(_ newShares: [ShareSummary], _ newStorage: ShareStorageSettings?) {
        // Only the engine says that a link is gone: it does so after the storage listed no file of it.
        for old in shares where old.state == .stopping && !newShares.contains(where: { $0.id == old.id }) {
            if forgotten.remove(old.id) == nil { toasts.show(ShareTexts.stopped(old.title)) }
        }
        if newShares != shares { shares = newShares }
        if newStorage != storage { storage = newStorage }
        problem = nil
        isLoaded = true
        for (album, creation) in creations where creation.isWaiting || creation.isUnknown {
            if let share = share(album: album) {
                finish(album, share)
            } else if creation.isWaiting, creation.isUnknown {
                fail(album, ShareTexts.notMade, isUnknown: true)
            }
        }
    }

    // MARK: Create

    /// Returns when there is a link, or a reason why there is none. Nothing is sent twice.
    func create(album: String, password: String?, allowsRAW: Bool) async {
        guard creations[album]?.isWaiting != true else { return }
        creations[album] = Creation(password: password)
        do {
            let share = try await engine.createShare(collection: album, password: password, allowsRAW: allowsRAW)
            // The sheet shows the link at once, without the way through the event. Looks that began before do not know it.
            shown = asked
            if !shares.contains(where: { $0.id == share.id }) { shares.append(share) }
            finish(album, share)
            refresh()
        } catch where ShareTexts.isSilence(error) {
            // The link can be there. The password stays until the engine says that it is not.
            creations[album]?.isUnknown = true
            await look()
        } catch {
            fail(album, ShareTexts.problem(error))
        }
    }

    private func finish(_ album: String, _ share: ShareSummary) {
        guard let creation = creations.removeValue(forKey: album) else { return }
        if let password = creation.password, share.hasPassword {
            newPasswords[share.id] = NewSharePassword(text: password, isCopied: creation.isCopied)
        }
        guard !isOpen(album) else { return }
        unseen.append(share.id)
        openUnseen()
    }

    private func fail(_ album: String, _ problem: String, isUnknown: Bool = false) {
        guard let creation = creations[album] else { return }
        // A link that shows up later still gets its password.
        let password = isUnknown ? creation.password : nil
        creations[album] = Creation(
            password: password, isCopied: creation.isCopied, isWaiting: false, isUnknown: isUnknown, failure: problem)
        guard !isOpen(album) else { return }
        toasts.show(problem)
        creations[album]?.failure = nil
    }

    /// The user changes the form, so the failure is about something else.
    func forgetFailure(album: String) {
        if creations[album]?.failure != nil { creations[album]?.failure = nil }
    }

    private func isOpen(_ album: String) -> Bool { prompt.map { $0.album == album || share(for: $0)?.collection == album } ?? false }

    // MARK: The sheet

    func open(album: String, asksToStop: Bool = false) {
        prompt = SharePrompt(album: album, asksToStop: asksToStop)
    }

    /// The password of the link that the sheet showed is gone from now on. A new link that nobody has seen comes next.
    func closeSheet() {
        if let id = prompt.flatMap(share(for:))?.id { newPasswords[id] = nil }
        prompt = nil
        openUnseen()
    }

    private func openUnseen() {
        while prompt == nil, !unseen.isEmpty {
            let id = unseen.removeFirst()
            if share(id: id) != nil { prompt = SharePrompt(shareID: id) }
        }
    }

    func copyPassword(_ share: ShareSummary) {
        guard let password = newPasswords[share.id] else { return }
        Self.copy(password.text, isSecret: true)
        newPasswords[share.id]?.isCopied = true
    }

    /// The passwords that only this app has, by album. A link that is being made counts, and one whose answer got lost.
    var uncopiedPasswords: [(album: String, password: String)] {
        let made = shares.compactMap { share in
            newPasswords[share.id].flatMap { $0.isCopied || share.state == .stopping ? nil : (album: share.title, password: $0.text) }
        }
        let expected = creations.compactMap { album, creation in
            creation.isCopied ? nil : creation.password.map { (album: album, password: $0) }
        }
        return (made + expected).sorted { $0.album.localizedStandardCompare($1.album) == .orderedAscending }
    }

    /// More than one: each with the name of its album.
    func copyAllPasswords() {
        let all = uncopiedPasswords
        guard let first = all.first else { return }
        Self.copy(
            all.count == 1 ? first.password : all.map { "\($0.album): \($0.password)" }.joined(separator: "\n"), isSecret: true)
        for id in newPasswords.keys { newPasswords[id]?.isCopied = true }
        for album in creations.keys { creations[album]?.isCopied = true }
    }

    // MARK: Other actions

    func copyLink(_ share: ShareSummary) {
        Self.copy(share.url.absoluteString)
        toasts.show(ShareTexts.copied(share))
    }

    func update(_ share: ShareSummary) async throws {
        try await engine.updateShare(id: share.id)
        refresh()
    }

    func retryVideos(_ share: ShareSummary) async throws {
        try await engine.retryShareVideos(id: share.id)
        refresh()
    }

    func stop(_ share: ShareSummary) async throws {
        try await engine.stopShare(id: share.id)
        refresh()
    }

    func forget(_ share: ShareSummary) async throws {
        forgotten.insert(share.id)
        do { try await engine.forgetShare(id: share.id) } catch {
            // Without an answer nobody knows: "gone" would be the worse word.
            if !ShareTexts.isSilence(error) { forgotten.remove(share.id) }
            throw error
        }
        refresh()
    }

    func plan(album: String) async throws -> SharePlan { try await engine.sharePreview(collection: album) }

    /// A failure whose sheet is closed.
    func tell(_ problem: String) { toasts.show(problem) }

    /// Tests use another one: a run must not take what the user copied.
    static var board = NSPasteboard.general

    /// `isSecret`: apps that keep a history of the clipboard leave it out.
    static func copy(_ text: String, isSecret: Bool = false) {
        board.clearContents()
        board.setString(text, forType: .string)
        if isSecret { board.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")) }
    }
}
