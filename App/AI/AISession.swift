import Foundation
import Observation
import RollAI
import RollEngine

/// The AI edits of one photo while the user makes them: what is shown, what is painted, what is asked, and the answer
/// that is on its way. It knows no view.
///
/// - Every answer is saved at once as an AI edit. Its backup is held until the user leaves (`close`).
/// - An answer that is on its way when the user leaves still arrives: it is saved, its backup starts, and `tell`
///   says so. Only `stop` cancels it.
/// - A failure leaves the text and the painted part as they are.
@MainActor
@Observable
final class AISession: Identifiable {
    enum State: Equatable {
        case resting
        case working
        /// One sentence for the user.
        case failed(String)
    }

    struct Family: Equatable, Sendable {
        /// The first original, also when it is not in the library any more.
        var originalID: Int64
        var pictures: [FamilyRow.Picture]
    }

    /// One question to the AI.
    struct Attempt: Equatable, Sendable {
        /// The picture that it starts from.
        var sourceID: Int64
        /// Nil: the whole picture may change.
        var mask: MaskPainting?
        var prompt: String
    }

    /// What the session needs from the app.
    struct Work: Sendable {
        /// The original and its AI edits, oldest first.
        var family: @Sendable (Int64) async throws -> Family
        /// Never shows a dialog.
        var hasKey: @Sendable () async -> Bool
        /// Makes the picture and writes it to a file, which the session removes. This is the call that costs money.
        var make: @Sendable (Attempt) async throws -> URL
        var add: @Sendable (_ sourceID: Int64, _ file: URL, _ prompt: String) async throws -> Int64
        var release: @Sendable ([Int64]) async throws -> Void
        var delete: @Sendable ([Int64]) async throws -> Void
        var restore: @Sendable ([Int64]) async throws -> Void
    }

    /// What the app says in a message.
    enum News {
        /// An answer came after the user had left.
        case ready(Int64)
        case failedAlone(String)
        case deleted(undo: @MainActor () -> Void)
        case text(String)
    }

    /// What ⌘Z takes back.
    enum Change { case stroke, typing, trash }

    // MARK: State

    let originalID: Int64
    private(set) var pictures: [FamilyRow.Picture]
    /// The picture that the next message starts from.
    private(set) var shownID: Int64
    private(set) var state = State.resting
    private(set) var hasKey = true
    private(set) var isOpen = true
    /// There is or was something for the row: from then on its place stays free, so the photo does not move again.
    private(set) var hasRow: Bool
    var text = "" {
        didSet {
            guard text != oldValue else { return }
            lastChange = .typing
            // The user goes on: what went wrong is read.
            if case .failed = state { state = .resting }
        }
    }
    private(set) var mask: MaskPainting
    private(set) var lastChange: Change?
    /// The pointer is over this picture of the row.
    var peekID: Int64?
    /// `\` is down.
    var holdsOriginal = false
    /// The last question with an answer.
    private(set) var lastAnswered: Attempt?
    /// AI edits whose backup waits for `close`.
    private(set) var held: Set<Int64> = []

    @ObservationIgnored private let work: Work
    @ObservationIgnored private let tell: @MainActor (AISession, News) -> Void
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The answer is there and goes into the library: too late to stop.
    @ObservationIgnored private(set) var isSaving = false
    /// A paid picture that could not be saved. The same question again saves it and asks nobody.
    @ObservationIgnored private var unsaved: (attempt: Attempt, file: URL)?
    /// The waits before each try to save it after the user left: the helper can start again meanwhile.
    @ObservationIgnored var lateTries: [Duration] = [.zero, .seconds(2), .seconds(10)]
    /// Deleted here, maybe before the library knows it: they do not come back with the next family.
    @ObservationIgnored private var trashed: Set<Int64> = []
    /// Deletes and restores run one after the other.
    @ObservationIgnored private var libraryChain: Task<Void, Never>?

    init(family: Family, shownID: Int64, work: Work, tell: @escaping @MainActor (AISession, News) -> Void = { _, _ in }) {
        originalID = family.originalID
        pictures = family.pictures
        self.shownID = shownID
        self.work = work
        self.tell = tell
        hasRow = family.pictures.count > 1
        mask = MaskPainting(aspect: family.pictures.first { $0.id == shownID }?.aspect ?? 1)
    }

    // MARK: What is shown

    var isWorking: Bool { state == .working }

    /// What the photo shows now: the original while `\` is down, the picture under the pointer, or the shown one.
    var visibleID: Int64 {
        if holdsOriginal, picture(originalID) != nil { return originalID }
        if let peekID, picture(peekID) != nil { return peekID }
        return shownID
    }

    /// The tag "Original" on the photo: only while the original shows for a moment.
    var showsOriginalTag: Bool {
        visibleID == originalID && picture(originalID)?.prompt == nil && (holdsOriginal || peekID == originalID)
    }

    /// Something else than the shown picture is on the screen: no painting now.
    var isPeeking: Bool { visibleID != shownID }

    func picture(_ id: Int64) -> FamilyRow.Picture? { pictures.first { $0.id == id } }

    var showsRow: Bool { pictures.count > 1 || isWorking }

    func show(_ id: Int64) {
        guard let picture = picture(id), id != shownID else { return }
        shownID = id
        peekID = nil
        // The painted part stays for a picture of the same shape: it is the same place in it.
        if abs(picture.aspect - mask.aspect) > 0.005 * mask.aspect { mask = MaskPainting(aspect: picture.aspect) }
        if case .failed = state { state = .resting }
    }

    /// ← and → in the row.
    func step(_ delta: Int) {
        guard let index = pictures.firstIndex(where: { $0.id == shownID }), pictures.indices.contains(index + delta) else { return }
        show(pictures[index + delta].id)
    }

    /// The words in the empty box.
    var question: Question {
        if !hasKey { return .needsKey }
        if !mask.isEmpty { return .here }
        return shownID == originalID ? .first : .next
    }

    enum Question: Equatable {
        case first, here, next, needsKey

        var text: String {
            switch self {
            case .first: "What should change? Paint to choose a part"
            case .here: "What should change here?"
            case .next: "What else?"
            case .needsKey: "The AI needs your OpenRouter key"
            }
        }
    }

    // MARK: Painting

    var canPaint: Bool { hasKey && !isWorking && !isPeeking }

    func beginStroke(at point: CGPoint, brush: Double, erases: Bool) {
        guard canPaint else { return }
        mask.begin(at: point, brush: brush, erases: erases)
        lastChange = .stroke
        if case .failed = state { state = .resting }
    }

    func moveStroke(to point: CGPoint) { mask.move(to: point) }
    func endStroke() { mask.end() }

    func undoStroke() {
        guard !isWorking else { return }
        mask.undo()
    }

    func clearMask() {
        guard !isWorking else { return }
        mask.clear()
    }

    // MARK: Questions

    private var prompt: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var canSend: Bool { hasKey && !isWorking && !prompt.isEmpty }

    func send() {
        guard canSend else { return }
        start(Attempt(sourceID: shownID, mask: mask.isEmpty ? nil : mask, prompt: prompt))
    }

    /// The last answer again: the same words, the same part, the same start picture.
    var canRepeat: Bool { hasKey && !isWorking && lastAnswered.map { picture($0.sourceID) != nil } == true }

    func `repeat`() {
        guard canRepeat, let lastAnswered else { return }
        start(lastAnswered)
    }

    /// Only this ends a question. Nothing happens when the answer is there already and is being saved.
    func stop() {
        guard isWorking, !isSaving else { return }
        task?.cancel()
        task = nil
        state = .resting
    }

    private func start(_ attempt: Attempt) {
        guard isOpen else { return }
        state = .working
        peekID = nil
        hasRow = true
        task = Task { [weak self] in await self?.run(attempt) }
    }

    private func run(_ attempt: Attempt) async {
        do {
            let id = try await answer(attempt)
            lastAnswered = attempt
            held.insert(id)
            let family = try? await work.family(originalID)
            isSaving = false
            task = nil
            state = .resting
            if let family { pictures = family.pictures.filter { !trashed.contains($0.id) } }
            if picture(id) == nil {
                // The library says nothing at the moment, but the edit is in it.
                pictures.append(FamilyRow.Picture(
                    id: id, contentHash: "", aspect: picture(attempt.sourceID)?.aspect ?? mask.aspect, prompt: attempt.prompt))
            }
            show(id)
            // A part that was painted and words that were typed for another question stay.
            if mask == attempt.mask { mask.clear() }
            if prompt == attempt.prompt { text = "" }
            lastChange = nil
            if !isOpen {
                await release()
                tell(self, .ready(id))
            }
        } catch {
            // `stop` said it already, and a new question can be on its way.
            if Task.isCancelled, !isSaving { return }
            isSaving = false
            task = nil
            fail(error)
        }
    }

    private func answer(_ attempt: Attempt) async throws -> Int64 {
        let file: URL
        if let unsaved, unsaved.attempt == attempt {
            file = unsaved.file
        } else {
            forgetUnsaved()
            file = try await work.make(attempt)
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: file)
                throw CancellationError()
            }
        }
        isSaving = true
        do {
            let id: Int64
            do {
                id = try await work.add(attempt.sourceID, file, attempt.prompt)
            } catch {
                // The picture is paid: once more. The engine knows a picture that it has already.
                id = try await work.add(attempt.sourceID, file, attempt.prompt)
            }
            unsaved = nil
            try? FileManager.default.removeItem(at: file)
            return id
        } catch {
            unsaved = (attempt, file)
            throw SaveFailure()
        }
    }

    /// The user left, and a paid picture is not saved yet.
    private func saveLate() async {
        guard let (attempt, file) = unsaved else { return }
        for wait in lateTries {
            try? await Task.sleep(for: wait)
            // The user came back, and the same question saved it, or another one took its place.
            guard unsaved?.file == file, !isWorking else { return }
            guard let id = try? await work.add(attempt.sourceID, file, attempt.prompt) else { continue }
            held.insert(id)
            guard unsaved?.file == file else { return }
            forgetUnsaved()
            if isOpen, let family = try? await work.family(originalID) {
                pictures = family.pictures.filter { !trashed.contains($0.id) }
                hasRow = true
            } else {
                tell(self, .ready(id))
            }
            return
        }
        guard unsaved?.file == file else { return }
        forgetUnsaved()
        tell(self, .text("The AI edit could not be saved"))
    }

    private func forgetUnsaved() {
        if let unsaved { try? FileManager.default.removeItem(at: unsaved.file) }
        unsaved = nil
    }

    private struct SaveFailure: Error {}

    static let saveFailedText = "The AI edit could not be saved. Send it again: it costs nothing more."

    private func fail(_ error: any Error) {
        if case AIEditError.cancelled = error {
            state = .resting
            return
        }
        if case AIEditError.noKey = error {
            hasKey = false
            state = .resting
            if !isOpen { tell(self, .failedAlone(AIEditError.noKey.message)) }
            return
        }
        if isOpen {
            state = .failed(Self.message(for: error))
        } else {
            state = .resting
            if error is SaveFailure { finishLate() } else { tell(self, .failedAlone(Self.message(for: error))) }
        }
    }

    static func message(for error: any Error) -> String {
        switch error {
        case let error as AIEditError: error.message
        case OpenRouterKeyStoreError.needsPermission: "Album may not read the key. Send it again and allow it."
        case is SaveFailure: saveFailedText
        case EngineError.originalOutOfReach, EngineError.notEnoughSpace: error.localizedDescription
        default: "This did not work. Try again."
        }
    }

    // MARK: The key

    func lookForKey() async {
        let found = await work.hasKey()
        if found != hasKey { hasKey = found }
    }

    // MARK: Trash

    /// The only picture cannot go here: there would be nothing to show.
    func canTrash(_ id: Int64) -> Bool { pictures.count > 1 && picture(id)?.prompt != nil }

    /// Moves an AI edit to Recently Deleted. When it is the shown one, the picture before it shows.
    func trash(_ id: Int64) {
        guard canTrash(id), let index = pictures.firstIndex(where: { $0.id == id }) else { return }
        let wasShown = id == shownID
        let gone = pictures.remove(at: index)
        trashed.insert(id)
        if peekID == id { peekID = nil }
        if wasShown { show(pictures[max(0, index - 1)].id) }
        lastChange = .trash
        inLibrary { session in
            do {
                try await session.work.delete([id])
                // Its backup never starts from here: a restore starts it.
                session.held.remove(id)
            } catch {
                session.putBack(gone, shows: wasShown)
                session.tell(session, .text("The AI edit could not be deleted"))
            }
        }
        tell(self, .deleted { [self] in restore(gone, shows: wasShown) })
    }

    private func restore(_ picture: FamilyRow.Picture, shows: Bool) {
        putBack(picture, shows: shows)
        inLibrary { session in
            do {
                try await session.work.restore([picture.id])
            } catch {
                session.takeOut(picture.id)
                session.tell(session, .text("The AI edit could not be brought back"))
            }
        }
    }

    private func putBack(_ picture: FamilyRow.Picture, shows: Bool) {
        trashed.remove(picture.id)
        guard self.picture(picture.id) == nil else { return }
        pictures.insert(picture, at: pictures.firstIndex { $0.prompt != nil && $0.id > picture.id } ?? pictures.endIndex)
        if shows { show(picture.id) }
    }

    private func takeOut(_ id: Int64) {
        guard let index = pictures.firstIndex(where: { $0.id == id }), pictures.count > 1 else { return }
        pictures.remove(at: index)
        trashed.insert(id)
        if shownID == id { show(pictures[max(0, index - 1)].id) }
    }

    private func inLibrary(_ body: @escaping @MainActor (AISession) async -> Void) {
        let before = libraryChain
        libraryChain = Task { [self] in
            await before?.value
            await body(self)
        }
    }

    // MARK: Leaving

    /// The user leaves the black screen: the backup of the new edits starts. An answer that is on its way goes on.
    func close() {
        guard isOpen else { return }
        isOpen = false
        peekID = nil
        holdsOriginal = false
        if case .failed = state { state = .resting }
        finishLate()
    }

    private func finishLate() {
        inLibrary { session in
            await session.saveLate()
            await session.release()
        }
    }

    /// The user comes back before the last answer is saved.
    func reopen(with family: Family, shownID: Int64) {
        isOpen = true
        pictures = family.pictures.filter { !trashed.contains($0.id) }
        hasRow = pictures.count > 1 || isWorking
        show(shownID)
    }

    /// What cannot be released now stays held here for the next try; the engine releases it by itself after an hour.
    func release() async {
        let ids = held.sorted()
        guard !ids.isEmpty, (try? await work.release(ids)) != nil else { return }
        held.subtract(ids)
    }

    /// Nothing of it is needed any more.
    var isDone: Bool { !isOpen && !isWorking && held.isEmpty && unsaved == nil }

    /// Waits for what runs now (tests, and the end of the app).
    func settle() async {
        await task?.value
        await libraryChain?.value
    }
}
