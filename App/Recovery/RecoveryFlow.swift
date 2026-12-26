import Foundation
import Observation
import RollEngine

/// Bringing a library back, page by page: connect a place, open it with a key, look at what was found, and only then
/// "Bring it back". Until that button nothing on this Mac changes, and Back always works. The settings of a place are the
/// one thing that stays: the engine needs them to look.
@MainActor
@Observable
final class RecoveryFlow {
    enum Purpose: Equatable {
        /// This Mac has no library: it comes from the backup.
        case newMac
        /// The library came with a copied disk. The key shows that the user may use it here.
        case copiedDisk
    }

    enum Page: Equatable {
        case connect, unlock, confirm, loading, done
        /// The backup has keys and no photos: the keys can still be used here.
        case keysOnly
    }

    let purpose: Purpose
    private(set) var page: Page
    var typed = TypedKeys()
    private(set) var isWorking = false
    /// What went wrong on this page.
    private(set) var problem: String?
    /// The places that Album could not look in at the last "Continue".
    private(set) var failedPlaces: Set<String> = []
    private(set) var found: FoundLibrary?
    private(set) var chosenCopyID: String?
    /// The key that opened the backup.
    private(set) var openedWith: RecoveryKeyKind?

    @ObservationIgnored private let engine: any RollEngineAPI
    /// Runs after the library came in, before the last page.
    @ObservationIgnored private let cameBack: @MainActor (RecoveryKeyKind?) -> Void
    @ObservationIgnored private let recheck: Duration
    /// Nobody waits for the call any more (the app started while the engine was at it, or the connection ended), so the
    /// engine's status says how it ends.
    @ObservationIgnored private var followsStatus = false
    /// The error of that call.
    @ObservationIgnored private var failure: (any Error)?
    /// Goes up when the user leaves a page: the answer to an earlier question then comes too late.
    @ObservationIgnored private var visit = 0

    init(
        engine: any RollEngineAPI, purpose: Purpose = .newMac, page: Page? = nil, recheck: Duration = .seconds(2),
        cameBack: @escaping @MainActor (RecoveryKeyKind?) -> Void = { _ in }
    ) {
        self.engine = engine
        self.purpose = purpose
        self.recheck = recheck
        self.page = page ?? (purpose == .newMac ? .connect : .unlock)
        self.cameBack = cameBack
        followsStatus = page == .loading
    }

    /// The copy that "Bring it back" takes.
    var chosenCopy: LibraryCopy? { found?.copies.first { $0.id == chosenCopyID } }
    var earlierCopies: [LibraryCopy] {
        purpose == .newMac ? found?.copies.filter { !$0.isSuggested } ?? [] : []
    }

    // MARK: Connect

    /// "Continue" with the places that are saved: is there a library?
    func lookInPlaces() async {
        guard page == .connect, !isWorking else { return }
        let visit = begin()
        let existing = await engine.existingBackupKeys()
        let places = await RecoveryAnswer.places(engine)
        guard end(visit) else { return }
        failedPlaces = Set(existing.unreachable)
        if !existing.found.isEmpty {
            turn(to: .unlock)
        } else if let places, !places.isEmpty {
            problem = existing.unreachable.isEmpty
                ? RecoveryTexts.noLibrary(in: places.map(\.placeName)) : RecoveryTexts.unanswered(existing, places: places)
        } else {
            problem = RecoveryTexts.noAnswer
        }
    }

    // MARK: Unlock and find

    /// Opens the backup with the typed key and looks for the library. The key goes to the engine for this one call, and once more
    /// when it is six words of a random passphrase that were typed in another form (`TypedWords`).
    func open() async {
        guard page == .unlock, !isWorking, let key = typed.key else { return }
        let visit = begin()
        do {
            let library = try await TypedWords.open(key, plain: key.plainForm) { key in
                guard self.visit == visit else { throw CancellationError() }
                return try await engine.findLibrary(key: key)
            }
            guard end(visit) else { return }
            guard let copy = library.copies.first(where: \.isSuggested) ?? library.copies.first else {
                throw EngineError.nothingToRecover
            }
            found = library
            chosenCopyID = copy.id
            openedWith = key.kind
            turn(to: .confirm)
        } catch {
            guard self.visit == visit else { return }
            isWorking = false
            switch error as? EngineError {
            case .bothKeysNeeded?:
                problem = RecoveryTexts.problem(error)
                typed.askForBoth()
            case .nothingToRecover? where purpose == .newMac: turn(to: .keysOnly)
            default: problem = RecoveryTexts.problem(error, key: key.kind)
            }
        }
    }

    // MARK: Confirm

    func choose(_ copyID: String) {
        guard page == .confirm, !isWorking, found?.copies.contains(where: { $0.id == copyID }) == true else { return }
        chosenCopyID = copyID
    }

    /// "Bring it back": from here the library of this Mac changes.
    func bringBack() async {
        guard page == .confirm, !isWorking, let found, let chosenCopyID else { return }
        turn(to: .loading)
        do {
            switch purpose {
            case .newMac: try await engine.recoverLibrary(foundID: found.id, copyID: chosenCopyID)
            case .copiedDisk: try await engine.takeOverLibrary()
            }
            finish()
        } catch {
            (failure, followsStatus) = (error, true)
            if let answer = await RecoveryAnswer.atTheEnd(engine, every: recheck) { follow(answer) }
        }
    }

    /// The engine said how far it is. Only a page that has no call of its own follows it.
    func follow(_ answer: RecoveryAnswer) {
        guard page == .loading, followsStatus, answer.status.phase != .loading else { return }
        followsStatus = false
        let error = failure
        failure = nil
        switch purpose {
        case .newMac where answer.hasKeys: finish()
        // This Mac had this library before. It worked when the library belongs to this Mac now, also when another Mac has newer work.
        case .copiedDisk where answer.keys.activeMac.isThisMac || !answer.keys.movedFromAnotherMac: finish()
        case .newMac, .copiedDisk:
            turn(to: error as? EngineError == .findAgain ? .unlock : found == nil ? .connect : .confirm)
            let stopped = RecoveryTexts.stopped(purpose)
            problem = error.map { RecoveryTexts.problem($0, otherwise: stopped) } ?? stopped
        }
    }

    private func finish() {
        cameBack(openedWith)
        turn(to: .done)
    }

    // MARK: Back

    /// False on the first page: then the user leaves.
    func back() -> Bool {
        switch page {
        case .unlock where purpose == .newMac, .keysOnly: turn(to: .connect)
        case .confirm:
            (found, chosenCopyID, openedWith) = (nil, nil, nil)
            turn(to: .unlock)
        case .connect, .unlock:
            close()
            return false
        case .loading, .done: break
        }
        return true
    }

    /// No way back while the library is put together, and none is needed at the end.
    var canGoBack: Bool { page != .loading && page != .done }

    /// The page goes away: so does what was typed.
    func close() {
        visit += 1
        isWorking = false
        typed.clear()
    }

    private func turn(to next: Page) {
        visit += 1
        isWorking = false
        problem = nil
        typed.clear()
        page = next
    }

    private func begin() -> Int {
        isWorking = true
        problem = nil
        return visit
    }

    /// False when the user left the page meanwhile.
    private func end(_ visit: Int) -> Bool {
        guard self.visit == visit else { return false }
        isWorking = false
        return true
    }
}
