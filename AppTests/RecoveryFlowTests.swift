import Foundation
import RollCrypto
import RollEngine
import XCTest
@testable import Roll

/// The pages that bring a library back: which one follows which, and that nothing changes before "Bring it back".
@MainActor
final class RecoveryFlowTests: XCTestCase {
    private let paperKey = AgeIdentity.generate().bech32
    private var keyFile: ExistingKeys {
        ExistingKeys(found: [KeyFileRef(destinationID: "hot", key: "keys/daily-identity-aaaaaaaa.age")], unreachable: [])
    }

    private func engine(finds library: FoundLibrary = .sample()) -> StubEngine {
        let engine = StubEngine()
        engine.state.withLock { state in
            state.setup = SetupState(hasKeys: false, destinations: [
                DestinationSettings(id: "hot", kind: .sftp, host: "nas.example.net", port: 22, username: "photos", path: "album"),
            ])
            state.existing = keyFile
            state.recovery.found = .success(library)
        }
        return engine
    }

    private func changes(_ engine: StubEngine) -> [String] { engine.state.withLock { $0.recovery.changes } }

    /// A flow at the page that shows what was found.
    private func confirming(_ engine: StubEngine, cameBack: @escaping @MainActor (RecoveryKeyKind?) -> Void = { _ in }) async -> RecoveryFlow {
        let flow = RecoveryFlow(engine: engine, recheck: .milliseconds(5), cameBack: cameBack)
        await flow.lookInPlaces()
        flow.typed.first = "a good passphrase"
        await flow.open()
        XCTAssertEqual(flow.page, .confirm)
        return flow
    }

    // MARK: The way through

    func testThePagesFollowEachOther() async {
        let engine = engine()
        var cameBackWith: [RecoveryKeyKind?] = []
        let flow = RecoveryFlow(engine: engine) { cameBackWith.append($0) }
        XCTAssertEqual(flow.page, .connect)
        await flow.lookInPlaces()
        XCTAssertEqual(flow.page, .unlock)
        flow.typed.first = " \(paperKey.lowercased().prefix(30)) \(paperKey.lowercased().dropFirst(30))\n"
        await flow.open()
        XCTAssertEqual(flow.page, .confirm)
        XCTAssertEqual(engine.state.withLock { $0.recovery.searched }, [.paperKey(paperKey)], "one field takes the paper key as it is typed")
        XCTAssertEqual(flow.chosenCopy?.id, "copy-1", "the suggested copy")
        XCTAssertEqual(flow.earlierCopies.map(\.id), ["copy-2", "copy-3"])
        flow.choose("copy-2")
        await flow.bringBack()
        XCTAssertEqual(flow.page, .done)
        XCTAssertEqual(changes(engine), ["recover copy-2"])
        XCTAssertEqual(cameBackWith, [.paperKey])
        XCTAssertFalse(flow.canGoBack)
    }

    /// The protecting rule: until "Bring it back" the engine is only asked, and each page goes back.
    func testNothingIsWrittenBeforeBringItBack() async {
        let engine = engine()
        var cameBack = 0
        let flow = await confirming(engine) { _ in cameBack += 1 }
        flow.choose("copy-3")
        flow.choose("copy-1")
        XCTAssertTrue(flow.back())
        XCTAssertEqual(flow.page, .unlock)
        XCTAssertNil(flow.found, "what was found is forgotten")
        XCTAssertTrue(flow.back())
        XCTAssertEqual(flow.page, .connect)
        XCTAssertFalse(flow.back(), "the first page: the user leaves")
        XCTAssertEqual(changes(engine), [])
        XCTAssertEqual(engine.state.withLock { $0.saved.count + $0.restored.count + $0.confirmed.count }, 0)
        XCTAssertEqual(cameBack, 0)
    }

    /// Bring it back works only from the page that shows what comes.
    func testBringBackNeedsTheConfirmPage() async {
        let engine = engine()
        let flow = RecoveryFlow(engine: engine)
        await flow.bringBack()
        await flow.lookInPlaces()
        await flow.bringBack()
        XCTAssertEqual(changes(engine), [])
        XCTAssertEqual(flow.page, .unlock)
    }

    /// An answer that comes after the user went back changes nothing.
    func testALateAnswerIsForgotten() async throws {
        let engine = engine()
        let flow = RecoveryFlow(engine: engine)
        await flow.lookInPlaces()
        engine.state.withLock { $0.recovery.holdsSearch = true }
        flow.typed.first = "a good passphrase"
        let search = Task { await flow.open() }
        for _ in 0..<500 where engine.state.withLock({ $0.recovery.searched.isEmpty }) { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertTrue(flow.isWorking)
        XCTAssertTrue(flow.back())
        XCTAssertFalse(flow.isWorking)
        engine.state.withLock { $0.recovery.holdsSearch = false }
        await search.value
        XCTAssertEqual(flow.page, .connect)
        XCTAssertNil(flow.found)
        XCTAssertNil(flow.problem)
    }

    // MARK: Connect

    func testAPlaceWithoutALibrarySaysSo() async {
        let engine = engine()
        engine.state.withLock { $0.existing = ExistingKeys(found: [], unreachable: []) }
        let flow = RecoveryFlow(engine: engine)
        await flow.lookInPlaces()
        XCTAssertEqual(flow.page, .connect)
        XCTAssertEqual(flow.problem, "There is no Album library in Cloud copy 1. Check the folder or the bucket name.")
    }

    func testAPlaceThatDoesNotAnswerSaysSo() async {
        let engine = engine()
        engine.state.withLock { $0.existing = ExistingKeys(found: [], unreachable: ["hot"]) }
        let flow = RecoveryFlow(engine: engine)
        await flow.lookInPlaces()
        XCTAssertEqual(flow.page, .connect)
        XCTAssertEqual(flow.problem, "Album could not reach Cloud copy 1. Check the connection, then try again.")
    }

    /// Each place with its own reason: what the user can do is not the same.
    func testEachPlaceSaysWhyItDidNotAnswer() async {
        let engine = engine()
        engine.state.withLock { state in
            state.setup.destinations.append(DestinationSettings(id: "cold", kind: .s3, bucket: "album"))
            state.existing = ExistingKeys(found: [], unreachable: ["hot", "cold"])
        }
        let flow = RecoveryFlow(engine: engine)
        for (reasons, words) in [
            ([:], "Album could not reach Cloud copy 1 and Cloud copy 2. Check the connection, then try again."),
            (["hot": .driveIsAway(name: "Photos")],
             "Connect Photos, then try again. Album could not reach Cloud copy 2. Check the connection, then try again."),
            (["hot": .loginRefused, "cold": .loginRefused],
             "Cloud copy 1 refused the user name or the password. Check both, then test the connection again. "
                + "Cloud copy 2 refused the access key or the secret key. Check both, then test the connection again."),
            (["hot": .serverNotTrusted, "cold": .noAnswer],
             "Album did not look in Cloud copy 1 yet. Test its connection, and trust its server key first. "
                + "Album could not reach Cloud copy 2. Check the connection, then try again."),
        ] as [([String: ExistingKeys.Reason], String)] {
            engine.state.withLock { $0.existing.reasons = reasons }
            await flow.lookInPlaces()
            XCTAssertEqual(flow.page, .connect)
            XCTAssertEqual(flow.problem, words)
        }
        // One place with a library is enough.
        engine.state.withLock { $0.existing = ExistingKeys(found: keyFile.found, unreachable: ["cold"], reasons: ["cold": .noAnswer]) }
        await flow.lookInPlaces()
        XCTAssertEqual(flow.page, .unlock)
    }

    /// Without an answer of the helper nobody knows what a place has.
    func testNoAnswerIsNotNoLibrary() async {
        let engine = engine()
        engine.state.withLock { state in
            state.existing = ExistingKeys(found: [], unreachable: [])
            state.answers = false
        }
        let flow = RecoveryFlow(engine: engine)
        await flow.lookInPlaces()
        XCTAssertEqual(flow.page, .connect)
        XCTAssertEqual(flow.problem, "Album got no answer from its helper on this Mac. Try again in a moment.")
    }

    // MARK: Keys

    func testAWrongKeyStaysOnThePage() async {
        let engine = engine()
        let flow = RecoveryFlow(engine: engine)
        await flow.lookInPlaces()
        for (text, failure, part) in [
            ("not this one", EngineError.passphraseDoesNotMatch, "This passphrase does not open this backup."),
            (paperKey, .recoveryKeyDoesNotMatch, "This paper key does not open this backup."),
            ("a good passphrase", .newerAlbumNeeded, "Update Album first. A newer version made this backup."),
            ("a good passphrase", .backupCheckFailed("Cloud copy 1"), "Album could not reach Cloud copy 1."),
            ("a good passphrase", .onlyColdArchive, "This backup place is a cold archive"),
        ] {
            engine.state.withLock { $0.recovery.found = .failure(failure) }
            flow.typed.first = text
            await flow.open()
            XCTAssertEqual(flow.page, .unlock)
            XCTAssertTrue(flow.problem?.hasPrefix(part) == true, "\(failure): \(flow.problem ?? "nothing")")
            XCTAssertEqual(flow.typed.first, text, "one letter can be wrong: the user does not type all of it again")
        }
        XCTAssertEqual(changes(engine), [])
    }

    /// An old backup needs both keys: the page keeps the first one and shows a field for the other.
    func testAnOldBackupAsksForBothKeys() async {
        let engine = engine()
        let flow = RecoveryFlow(engine: engine)
        await flow.lookInPlaces()
        engine.state.withLock { $0.recovery.found = .failure(EngineError.bothKeysNeeded) }
        flow.typed.first = paperKey
        await flow.open()
        XCTAssertEqual(flow.page, .unlock)
        XCTAssertTrue(flow.typed.needsBoth)
        XCTAssertEqual(flow.typed.secondLabel, "Passphrase")
        XCTAssertEqual(flow.problem, "This backup is from an older version of Album. It needs your passphrase and your paper key together.")
        XCTAssertNil(flow.typed.key, "the second one is missing")
        flow.typed.second = "a good passphrase"
        engine.state.withLock { $0.recovery.found = .success(.sample()) }
        await flow.open()
        XCTAssertEqual(flow.page, .confirm)
        XCTAssertEqual(engine.state.withLock { $0.recovery.searched.last }, .both(passphrase: "a good passphrase", paperKey: paperKey))
        XCTAssertEqual(flow.openedWith, .both)
    }

    func testABackupWithoutPhotosOffersItsKeys() async {
        let engine = engine()
        engine.state.withLock { $0.recovery.found = .failure(EngineError.nothingToRecover) }
        let flow = RecoveryFlow(engine: engine)
        await flow.lookInPlaces()
        flow.typed.first = "a good passphrase"
        await flow.open()
        XCTAssertEqual(flow.page, .keysOnly)
        XCTAssertTrue(flow.back())
        XCTAssertEqual(flow.page, .connect)
    }

    /// What was typed is gone when the key worked, on Back, and when the pages close.
    func testTheKeyIsForgotten() async {
        let engine = engine()
        let flow = await confirming(engine)
        XCTAssertEqual(flow.typed, TypedKeys())
        XCTAssertTrue(flow.back())
        flow.typed.first = "a good passphrase"
        flow.typed.second = paperKey
        XCTAssertTrue(flow.back())
        XCTAssertEqual(flow.typed, TypedKeys())
        await flow.lookInPlaces()
        flow.typed.first = "a good passphrase"
        flow.close()
        XCTAssertEqual(flow.typed, TypedKeys())
    }

    // MARK: Bring it back

    func testAFailedRecoverySaysWhyAndCanRunAgain() async {
        let engine = engine()
        let flow = await confirming(engine)
        engine.state.withLock { $0.recovery.recoverFailure = EngineError.backupCheckFailed("Cloud copy 1") }
        await flow.bringBack()
        XCTAssertEqual(flow.page, .confirm)
        XCTAssertEqual(flow.problem, "Album could not reach Cloud copy 1. Check the connection, then try again.")
        engine.state.withLock { $0.recovery.recoverFailure = nil }
        await flow.bringBack()
        XCTAssertEqual(flow.page, .done)
    }

    /// The engine keeps a found library for half an hour.
    func testAnOldSearchAsksForTheKeyAgain() async {
        let engine = engine()
        let flow = await confirming(engine)
        engine.state.withLock { $0.recovery.recoverFailure = EngineError.findAgain }
        await flow.bringBack()
        XCTAssertEqual(flow.page, .unlock)
        XCTAssertEqual(flow.problem, "Too much time went by. Type your key again, and Album looks for your library again.")
    }

    /// The helper goes on when its connection ends: the page waits for what the status says.
    func testALostConnectionWaitsForTheEngine() async {
        let engine = engine()
        var cameBack = 0
        let flow = await confirming(engine) { _ in cameBack += 1 }
        engine.state.withLock { state in
            state.recovery.recoverFailure = StubEngine.Unused()
            state.recovery.status = RecoveryStatus(phase: .loading)
        }
        let back = Task { await flow.bringBack() }
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(flow.page, .loading)
        engine.state.withLock { state in
            state.recovery.status = RecoveryStatus(phase: .fillingIn(done: 0, total: 410))
            state.setup.hasKeys = true
        }
        await back.value
        XCTAssertEqual(flow.page, .done)
        XCTAssertEqual(cameBack, 1)
    }

    /// The connection ended after the library was there: it is no failure, and nobody asks for it a second time.
    func testALostConnectionAfterTheEndIsNoFailure() async {
        let engine = engine()
        var cameBack = 0
        let flow = await confirming(engine) { _ in cameBack += 1 }
        engine.state.withLock { state in
            state.recovery.recoverFailure = StubEngine.Unused()
            state.setup.hasKeys = true
        }
        await flow.bringBack()
        XCTAssertEqual(flow.page, .done)
        XCTAssertNil(flow.problem)
        XCTAssertEqual(cameBack, 1)
        XCTAssertEqual(changes(engine), ["recover copy-1"])
    }

    /// Without a real answer the page says nothing about this Mac. It goes on when the engine answers.
    func testNothingIsClaimedWithoutAnAnswer() async throws {
        let engine = engine()
        let flow = await confirming(engine)
        engine.state.withLock { state in
            state.recovery.recoverFailure = StubEngine.Unused()
            state.answers = false
        }
        let back = Task { await flow.bringBack() }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(flow.page, .loading)
        XCTAssertNil(flow.problem)
        engine.state.withLock { $0.answers = true }
        await back.value
        XCTAssertEqual(flow.page, .confirm)
        XCTAssertEqual(flow.problem, "Album stopped before your library was complete. Nothing on this Mac changed. Try again.")
    }

    func testARecoveryThatStoppedStartsAgain() {
        let flow = RecoveryFlow(engine: engine(), page: .loading)
        flow.follow(RecoveryAnswer(status: .idle, keys: StubRecovery.standIn, hasKeys: false))
        XCTAssertEqual(flow.page, .connect)
        XCTAssertEqual(flow.problem, "Album stopped before your library was complete. Nothing on this Mac changed. Try again.")
    }

    // MARK: A copied disk

    func testACopiedDiskAsksForAKeyAndThenTakesOver() async {
        let engine = engine()
        let flow = RecoveryFlow(engine: engine, purpose: .copiedDisk)
        XCTAssertEqual(flow.page, .unlock)
        flow.typed.first = "a good passphrase"
        await flow.open()
        XCTAssertEqual(flow.page, .confirm)
        XCTAssertEqual(flow.earlierCopies, [], "it takes the newest copy")
        XCTAssertEqual(changes(engine), [])
        await flow.bringBack()
        XCTAssertEqual(changes(engine), ["take over"])
        XCTAssertEqual(flow.page, .done)
    }

    /// This Mac had the library before: only the name of the active Mac shows whether the take-over worked.
    func testATakeOverIsDoneWhenThisMacIsTheActiveOne() async {
        for isDone in [true, false] {
            let engine = engine()
            engine.state.withLock { state in
                state.setup.hasKeys = true
                state.recovery.takeOverFailure = StubEngine.Unused()
                state.recovery.keys = KeysStatus(activeMac: .init(isThisMac: isDone, name: nil), movedFromAnotherMac: !isDone)
            }
            let flow = RecoveryFlow(engine: engine, purpose: .copiedDisk, recheck: .milliseconds(5))
            flow.typed.first = "a good passphrase"
            await flow.open()
            await flow.bringBack()
            XCTAssertEqual(flow.page, isDone ? .done : .confirm)
            XCTAssertEqual(flow.problem, isDone ? nil : "Album stopped before you could use the library on this Mac. Try again.")
        }
    }

    /// The take-over worked, and the other Mac had newer work: that is no stop, and the last page says it.
    func testATakeOverThatWasGivenUpIsAtItsEnd() async {
        let engine = engine()
        engine.state.withLock { state in
            state.setup.hasKeys = true
            state.recovery.takeOverFailure = StubEngine.Unused()
            state.recovery.keys = KeysStatus(activeMac: .init(isThisMac: false, name: "MacBook Pro"), otherMacHasNewerWork: true)
        }
        let flow = RecoveryFlow(engine: engine, purpose: .copiedDisk, recheck: .milliseconds(5))
        flow.typed.first = "a good passphrase"
        await flow.open()
        await flow.bringBack()
        XCTAssertEqual(flow.page, .done)
        XCTAssertNil(flow.problem)
    }
}

/// The one field for either key.
@MainActor
final class TypedKeysTests: XCTestCase {
    private let paperKey = AgeIdentity.generate().bech32

    func testTheFieldKnowsWhatIsInIt() {
        XCTAssertEqual(KeyEntry(" \n"), .empty)
        XCTAssertEqual(KeyEntry("correct horse battery"), .passphrase)
        XCTAssertEqual(paperKey.count, KeyEntry.paperKeyLength)
        XCTAssertEqual(KeyEntry(paperKey), .paperKey)
        XCTAssertEqual(KeyEntry("  " + paperKey.lowercased() + "\n"), .paperKey)
        XCTAssertEqual(KeyEntry(String(paperKey.dropLast(3))), .unfinishedPaperKey(71))
        var wrong = Array(paperKey)
        wrong[40] = wrong[40] == "Q" ? "P" : "Q"
        XCTAssertEqual(KeyEntry(String(wrong)), .mistypedPaperKey)
    }

    func testHints() {
        XCTAssertNil(KeyEntry("correct horse battery").hint)
        XCTAssertEqual(KeyEntry(String(paperKey.dropLast(3))).hint, "A paper key has 74 characters. This one has 71.")
        XCTAssertEqual(KeyEntry(paperKey).hint, "This is a paper key.")
    }

    /// Only a whole key goes to the engine; a passphrase goes exactly as it was typed.
    func testTheKeyForTheEngine() {
        var typed = TypedKeys()
        XCTAssertNil(typed.key)
        typed.first = " two  spaces "
        XCTAssertEqual(typed.key, .passphrase(" two  spaces "))
        typed.first = String(paperKey.dropLast())
        XCTAssertNil(typed.key)
        typed.first = "a good passphrase"
        typed.askForBoth()
        XCTAssertEqual([typed.firstLabel, typed.secondLabel], ["Passphrase", "Paper key"])
        typed.second = "another passphrase"
        XCTAssertNil(typed.key)
        XCTAssertEqual(typed.hint, "Type your passphrase in one field, and your paper key in the other.")
        typed.second = paperKey
        XCTAssertEqual(typed.key, .both(passphrase: "a good passphrase", paperKey: paperKey))
    }

    /// A key that is printed by mistake does not end up in a log.
    func testTheTextsAreNeverPrinted() {
        var typed = TypedKeys()
        typed.first = "a good passphrase"
        typed.second = paperKey
        var text = String(describing: typed) + String(reflecting: typed) + "\(typed)"
        dump(typed, to: &text)
        XCTAssertFalse(text.contains("a good passphrase"))
        XCTAssertFalse(text.contains(paperKey))
    }
}

@MainActor
final class RecoveryTextsTests: XCTestCase {
    /// 25 December 2026, 14:00 on this Mac.
    private let now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 14))!

    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0, month: Int = 12, year: Int = 2026) -> Date {
        Calendar.current.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    func testWhatWasFound() {
        var copy = FoundLibrary.sample(now: date(25, 11, 49)).copies[0]
        XCTAssertEqual(RecoveryTexts.contents(copy), "410 photos and videos, 3 albums, 13 edits, 5 people")
        XCTAssertEqual(RecoveryTexts.origin(copy, now: now), "From today, 11:49, on “MacBook Pro”")
        XCTAssertEqual(RecoveryTexts.addedLater(copy.addedLater), "2 more photos were added after this copy. They come back too.")
        (copy.videos, copy.collections, copy.edits, copy.people, copy.macName) = (0, 0, 1, 1, nil)
        XCTAssertEqual(RecoveryTexts.contents(copy), "398 photos, 1 edit, 1 person")
        XCTAssertEqual(RecoveryTexts.origin(copy, now: now), "From today, 11:49")
        XCTAssertNil(RecoveryTexts.addedLater(0))
    }

    /// No copy of the library opens: "0 photos, from today" is not what comes back.
    func testALibraryFromTheDetailsOfThePhotos() {
        var copy = LibraryCopy(
            id: "details", date: now, macName: nil, photos: 0, videos: 0, collections: 0, edits: 0, people: 0, addedLater: 410,
            isSuggested: true)
        XCTAssertTrue(copy.isDetailsOnly)
        XCTAssertEqual(RecoveryTexts.contents(copy), "410 photos and videos")
        XCTAssertNil(RecoveryTexts.origin(copy, now: now), "it is no copy of a day")
        XCTAssertEqual(RecoveryTexts.whatIsLost(copy), "Photos that never reached your backup cannot come back.")
        copy.addedLater = 1
        XCTAssertEqual(RecoveryTexts.contents(copy), "1 photo or video")
        XCTAssertTrue(RecoveryTexts.whatIsLost(FoundLibrary.sample().copies[0]).hasPrefix("Two things cannot come back"))
    }

    /// Both sides lose something, and the photos are safe: the question says all three.
    func testTheTakeOverNamesTheLossOnBothSides() {
        let keys = KeysStatus(activeMac: .init(isThisMac: false, name: "New MacBook"))
        let here = "Changes on this Mac that are not in the backup are replaced. Album keeps a copy of the old library in a file. "
            + "The photos on this Mac stay."
        for text in [RecoveryTexts.takeOverParagraphs(keys), RecoveryTexts.copiedDiskParagraphs] {
            XCTAssertTrue(text.contains(here), "\(text)")
            XCTAssertTrue(text.contains { $0.contains("only shows the library") })
            XCTAssertTrue(text.contains { $0.hasPrefix("Changes on the other Mac that are not in the backup yet do not come over.") })
        }
    }

    // MARK: Another Mac has newer work

    private let gaveUp = KeysStatus(
        activeMac: .init(isThisMac: false, name: "MacBook Pro"), activeSince: Date(timeIntervalSince1970: 1_700_000_000),
        otherMacHasNewerWork: true)
    private let newerWork = "“MacBook Pro” saved newer work, so this Mac only shows the library now."

    /// "Used on MacBook Pro since last year" would not say why the library that just came back cannot be changed.
    func testTheBarSaysThatAnotherMacHasNewerWork() {
        XCTAssertEqual(
            RecoveryTexts.inactiveBar(gaveUp, now: now),
            newerWork + " “Use this Mac again” gets that work, and keeps a copy of this library in a file.")
    }

    func testTheTakeOverSaysThatItGetsTheNewerWork() {
        XCTAssertEqual(
            RecoveryTexts.takeOverParagraphs(gaveUp).first,
            "“MacBook Pro” saved newer work, and this Mac gets it from the backup. “MacBook Pro” then only shows the library, as this Mac "
                + "does now.")
        XCTAssertEqual(
            RecoveryTexts.takeOverParagraphs(gaveUp).dropFirst(),
            RecoveryTexts.takeOverParagraphs(KeysStatus(activeMac: gaveUp.activeMac)).dropFirst(), "both sides lose the same as before")
        var unknown = gaveUp
        unknown.activeMac.name = nil
        XCTAssertEqual(
            RecoveryTexts.takeOverParagraphs(unknown).first,
            "Another Mac saved newer work, and this Mac gets it from the backup. The other Mac then only shows the library, as this Mac "
                + "does now.")
    }

    /// The place that must answer has its name, and the user reads what is not there before a yes.
    func testTheQuestionWithoutTheNewerWork() {
        XCTAssertEqual(RecoveryTexts.missingWork(.init(mac: "MacBook Pro", places: "Cloud copy 2")), [
            "“MacBook Pro” saved newer work in Cloud copy 2, and Album cannot read it there now. Check the connection of Cloud copy 2, then "
                + "try again.",
            "If you go on, this Mac gets the newest library that Album can read. The newer work of “MacBook Pro” is not in it.",
        ])
        XCTAssertEqual(
            RecoveryTexts.missingWork(.init(mac: nil, places: "Cloud copy 1 and cloud copy 2")).last,
            "If you go on, this Mac gets the newest library that Album can read. The newer work of the other Mac is not in it.")
    }

    /// The last page of a recovery stays open while Album asks the backup places: it never says that this Mac has the library
    /// when it has not.
    func testTheLastPageOfAMacThatIsNotTheActiveOne() {
        let active = KeysStatus(activeMac: .init(isThisMac: true, name: "This Mac"))
        // Until the engine answers after a take-over, the app knows the state from before.
        let before = KeysStatus(activeMac: .init(isThisMac: false, name: "MacBook Pro"), movedFromAnotherMac: true)
        for keys in [active, before, nil] {
            XCTAssertEqual(RecoveryTexts.doneHeading(.newMac, keys: keys), "Your library is back")
            XCTAssertEqual(RecoveryTexts.doneHeading(.copiedDisk, keys: keys), "You use the library on this Mac now")
            XCTAssertEqual(RecoveryTexts.doneNotes(.idle, keys: keys), [])
            XCTAssertNil(RecoveryTexts.useAgain(keys))
            XCTAssertTrue(RecoveryTexts.photosComeBack(keys).contains(" You can use Album now. "))
        }
        XCTAssertEqual(
            RecoveryTexts.photosComeBack(gaveUp), "Your photos come back now, the newest first. A photo that you open comes first.")
        for purpose in [RecoveryFlow.Purpose.newMac, .copiedDisk] {
            XCTAssertEqual(RecoveryTexts.doneHeading(purpose, keys: gaveUp), "This Mac only shows the library")
        }
        XCTAssertEqual(RecoveryTexts.doneNotes(.idle, keys: gaveUp), [newerWork])
        let saved = newerWork + " Your changes on this Mac are saved in catalog-before-move.sqlite."
        XCTAssertEqual(
            RecoveryTexts.doneNotes(RecoveryStatus(phase: .idle, message: saved), keys: gaveUp), [saved], "not the same sentence twice")
        XCTAssertEqual(RecoveryTexts.doneNotes(RecoveryStatus(phase: .idle, message: "Else."), keys: gaveUp), [newerWork, "Else."])
        XCTAssertEqual(
            RecoveryTexts.useAgain(gaveUp),
            "To use the library here, choose “Use this Mac again” above your photos. Album then gets the newest library from the backup, "
                + "and keeps a copy of this one in a file.")
        // Another Mac took the library: nobody knows whether it has newer work.
        let taken = KeysStatus(activeMac: .init(isThisMac: false, name: "New MacBook"))
        XCTAssertEqual(RecoveryTexts.doneHeading(.newMac, keys: taken), "This Mac only shows the library")
        XCTAssertEqual(RecoveryTexts.doneNotes(.idle, keys: taken), ["“New MacBook” uses the library now, so this Mac only shows it."])
    }

    func testAPaperKeyThatWasNotCheckedEverywhere() {
        XCTAssertEqual(
            RecoveryTexts.problem(EngineError.paperKeyNotChecked("Cloud copy 2 did not answer.")),
            "This paper key belongs to your library, but the check is not complete. Cloud copy 2 did not answer. Keep the paper, and check "
                + "it again later.")
    }

    func testDates() {
        XCTAssertEqual(RecoveryTexts.moment(date(24, 18, 20), now: now), "yesterday, 18:20")
        XCTAssertEqual(RecoveryTexts.moment(date(22, 9, 5), now: now), "Tuesday 22 December, 09:05")
        XCTAssertEqual(RecoveryTexts.moment(date(3, 9, 5, month: 3), now: now), "3 March 2026, 09:05")
    }

    func testTheBarOfAnInactiveMac() {
        var keys = KeysStatus(activeMac: .init(isThisMac: false, name: "New MacBook"))
        XCTAssertEqual(
            RecoveryTexts.inactiveBar(keys, now: now),
            "This library is now used on “New MacBook”. This Mac shows it, but does not change it.")
        keys.activeSince = date(22, 9, 5)
        XCTAssertEqual(
            RecoveryTexts.inactiveBar(keys, now: now),
            "This library is now used on “New MacBook”, since Tuesday 22 December, 09:05. This Mac shows it, but does not change it.")
        keys.activeMac.name = nil
        keys.activeSince = nil
        XCTAssertEqual(
            RecoveryTexts.inactiveBar(keys, now: now),
            "This library is now used on another Mac. This Mac shows it, but does not change it.")
        keys.movedFromAnotherMac = true
        XCTAssertTrue(RecoveryTexts.inactiveBar(keys, now: now).hasPrefix("This library came from another Mac."))
    }

    /// What only a developer understands is in the log and not on the page.
    func testNoTechnicalTextIsOnAPage() {
        for error in [
            XPCEngineError.connection("Couldn’t communicate with a helper application."), .timedOut("findLibrary"),
            .remote("NIOConnectionError(host: \"10.0.0.4\", port: 23)"), .unexpectedResponse("keysStatus"),
        ] {
            XCTAssertEqual(RecoveryTexts.problem(error), "Something in Album did not work. Try again in a moment.")
        }
    }

    /// The two keys have one name each on every page.
    func testNoErrorSaysRecoveryKey() {
        let errors: [EngineError] = [
            .passphraseDoesNotMatch, .recoveryKeyDoesNotMatch, .bothKeysNeeded, .newerAlbumNeeded, .backupCheckFailed("Cloud copy 1"),
            .onlyColdArchive, .nothingToRecover, .recoveryInProgress, .findAgain, .uploadsNotFinished, .keysMissing, .keysAlreadySetUp,
            .keyNotChecked("A key file in Cloud copy 1 is damaged."),
        ]
        for error in errors {
            let text = RecoveryTexts.problem(error)
            XCTAssertFalse(text.lowercased().contains("recovery key"), text)
            XCTAssertFalse(text.contains("!"), text)
            XCTAssertTrue(text.hasSuffix("."), text)
        }
    }
}
