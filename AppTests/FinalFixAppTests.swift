import AppKit
import FileProvider
import Foundation
import RollCore
import RollEngine
import Synchronization
import XCTest
@testable import Roll

/// The final fix wave of Milestone 2 (app side).
@MainActor
final class FinalFixAppTests: XCTestCase {
    // MARK: - I2: a refresh keeps the selection

    private func asset(_ id: Int64, day: Int) -> Asset {
        Asset(
            id: id, contentHash: "h\(id)", originalName: "P\(id).RW2", kind: .photo,
            captureDate: Date(timeIntervalSince1970: 1_800_000_000 + Double(day) * 86_400), byteSize: 1,
            pixelWidth: 3000, pixelHeight: 2000, remoteID: "r\(id)")
    }

    func testRefreshKeepsTheSelectionByAssetID() {
        let environment = AppEnvironment(engine: PreviewEngine())
        let library = LibraryViewController(environment: environment, query: SearchQuery())
        library.view.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
        library.show(LibraryContent(assets: [asset(1, day: 3), asset(2, day: 2), asset(3, day: 1)]))
        for item in [1, 2] { library.gridClicked(item, onCheck: true, modifiers: []) }
        XCTAssertEqual(library.selection.ids, [2, 3])

        // `.assetsChanged` (a face scan every 10 s): a new photo arrives, 2 went to Recently Deleted.
        library.show(LibraryContent(assets: [asset(4, day: 4), asset(1, day: 3), asset(3, day: 1)]))
        XCTAssertEqual(library.selection.ids, [3], "3 stays selected at its new place; 2 is gone")
    }

    // MARK: - M2: remade thumbnails leave the cache

    func testThumbnailsChangedDropsTheCachedImages() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("roll-final-fix-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = AppEnvironment(
            engine: PreviewEngine(),
            paths: LibraryPaths(catalog: directory.appendingPathComponent("catalog.sqlite"), thumbnails: directory))
        let url = environment.thumbnails.url(hash: "aa0001", tier: 256)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.jpeg(gray: 0).write(to: url)
        let first = await environment.thumbnails.image(hash: "aa0001", tier: 256)
        XCTAssertNotNil(first)

        // The helper wrote the file again (an edit made in another window, or later by the hourly chores).
        try Self.jpeg(gray: 255).write(to: url)
        let cached = await environment.thumbnails.image(hash: "aa0001", tier: 256)
        XCTAssertTrue(cached === first, "without the event the old image stays cached")

        environment.handleForTesting(.thumbnailsChanged(contentHashes: ["aa0001"]))
        let fresh = await environment.thumbnails.image(hash: "aa0001", tier: 256)
        XCTAssertNotNil(fresh)
        XCTAssertFalse(fresh === first, "the remade thumbnail is read again")
    }

    static func jpeg(gray: UInt8) -> Data {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 1, hasAlpha: false,
            isPlanar: false, colorSpaceName: .deviceWhite, bytesPerRow: 0, bitsPerPixel: 0)!
        for x in 0..<8 { for y in 0..<8 { rep.setColor(NSColor(white: CGFloat(gray) / 255, alpha: 1), atX: x, y: y) } }
        return rep.representation(using: .jpeg, properties: [:])!
    }
}

// MARK: - X2: Show hidden people

@MainActor
final class HiddenPeopleTests: XCTestCase {
    func testHiddenPeopleAreListedAndUnhideGoesThroughTheEngine() async throws {
        let catalog = try Catalog.inMemory()
        var person: Int64?
        for index in 0..<3 {
            let asset = try catalog.insertAsset(
                Asset(contentHash: "h\(index)", originalName: "P\(index).RW2", kind: .photo,
                      captureDate: Date(timeIntervalSince1970: 1_800_000_000), byteSize: 1, remoteID: "r\(index)"),
                subjects: [], collections: [])
            person = try catalog.saveFaces(
                assetID: asset.id!, faces: [NewFace(rect: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2), quality: 0.5,
                                                    embedding: [1, 0], personID: person)],
                scannedAt: Date()).first?.personID
        }
        let id = try XCTUnwrap(person)
        let model = HiddenPeopleModel()
        await model.load(catalog)
        XCTAssertTrue(model.people.isEmpty, "nobody is hidden: no toggle")

        try catalog.setPersonHidden(id: id, hidden: true)
        await model.load(catalog)
        XCTAssertEqual(model.shown.map(\.id), [id])
        XCTAssertEqual(model.shown.first?.count, 3)

        let engine = StubEngine()
        await model.unhide(id, engine: engine)
        XCTAssertEqual(engine.state.withLock { $0.hiddenCalls.map { "\($0.0)=\($0.1)" } }, ["\(id)=false"])
        XCTAssertTrue(model.shown.isEmpty, "gone from the hidden list at once")
        XCTAssertNil(model.errorText)
    }
}

// MARK: - X1, M7, I3: real answers, the problem banner and a stale helper

@MainActor
final class HelperAnswerTests: XCTestCase {
    private func waitUntil(_ what: String, timeout: Duration = .seconds(5), _ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("timed out waiting for \(what)")
    }

    /// X1: the probe answered, the reload timed out: the gate stays shut on the stand-in "nothing set up".
    func testFirstRunGateNeverOpensOnAFallback() async {
        let engine = StubEngine()
        engine.state.withLock { $0.answers = false }
        let environment = AppEnvironment(engine: engine, mode: .helper)
        environment.helperRecheckInterval = .seconds(60)
        let real = await environment.reloadEngineState()
        XCTAssertFalse(real)
        XCTAssertNil(environment.setup, "a stand-in is never stored as the setup")

        await HelperLaunchCheck.finish(.answering, environment: environment) { true }
        XCTAssertFalse(environment.helperAnswered)
        XCTAssertFalse(environment.mayShowFirstRun)
        XCTAssertEqual(environment.helperProblem, HelperLaunchCheck.noAnswerMessage)
    }

    /// M7: the banner goes on the next real answer (the periodic look), and the gate opens then.
    func testHelperProblemClearsOnTheNextRealAnswer() async {
        let engine = StubEngine()
        engine.state.withLock { $0.answers = false }
        let environment = AppEnvironment(engine: engine, mode: .helper)
        environment.helperRecheckInterval = .milliseconds(50)
        await HelperLaunchCheck.finish(.failed, environment: environment) { true }
        XCTAssertEqual(environment.helperProblem, HelperRepair.failureMessage)

        engine.state.withLock { $0.answers = true }
        await waitUntil("the problem to clear") { environment.helperProblem == nil }
        XCTAssertTrue(environment.helperAnswered)
        XCTAssertNotNil(environment.setup)
        XCTAssertTrue(environment.mayShowFirstRun)
    }

    /// M7: an event from the helper is an answer too: the app asks at once.
    func testAnEventFromTheHelperClearsTheProblem() async {
        let engine = StubEngine()
        engine.state.withLock { $0.answers = false }
        let environment = AppEnvironment(engine: engine, mode: .helper)
        environment.helperRecheckInterval = .seconds(60)
        environment.start()
        await waitUntil("the subscription") { engine.isSubscribed }
        environment.helperDidNotAnswer(HelperRepair.failureMessage)
        engine.state.withLock { $0.answers = true }
        engine.send(.assetsChanged)
        await waitUntil("the problem to clear") { environment.helperProblem == nil }
        environment.stop()
    }

    /// I3: a helper that runs another build is restarted once, then answers with the app's build.
    func testStaleHelperIsRestartedOnce() async {
        XCTAssertTrue(HelperLaunchCheck.isStale(helperBuild: nil, appBuild: "0.1.0 (1)"), "too old to say")
        XCTAssertTrue(HelperLaunchCheck.isStale(helperBuild: "0.1.0 (1) aaa", appBuild: "0.1.0 (1) bbb"))
        XCTAssertFalse(HelperLaunchCheck.isStale(helperBuild: RollBuild.current, appBuild: RollBuild.current))

        let engine = StubEngine()
        engine.state.withLock { $0.build = "0.1.0 (1) old" }
        let environment = AppEnvironment(engine: engine, mode: .helper)
        let restarts = Counter()
        await HelperLaunchCheck.finish(.answering, environment: environment, waitForAnswer: { true }) {
            restarts.add()
            engine.state.withLock { $0.build = RollBuild.current }
            return true
        }
        XCTAssertEqual(restarts.value, 1)
        XCTAssertEqual(environment.status?.build, RollBuild.current)
        XCTAssertTrue(environment.helperAnswered)

        // Still another build after the restart: no second restart in this launch.
        engine.state.withLock { $0.build = "0.1.0 (1) old" }
        await HelperLaunchCheck.finish(.answering, environment: environment, waitForAnswer: { true }) {
            restarts.add()
            return true
        }
        XCTAssertEqual(restarts.value, 1)
        // The same build: nothing to do.
        let current = StubEngine()
        current.state.withLock { $0.build = RollBuild.current }
        let fresh = AppEnvironment(engine: current, mode: .helper)
        await HelperLaunchCheck.finish(.answering, environment: fresh, waitForAnswer: { true }) {
            restarts.add()
            return true
        }
        XCTAssertEqual(restarts.value, 1)
    }
}

final class Counter: Sendable {
    private let count = Mutex(0)
    func add() { count.withLock { $0 += 1 } }
    var value: Int { count.withLock { $0 } }
}

// MARK: - I4: the Finder folder turned off

final class FinderDisabledTests: XCTestCase {
    func testDomainDisabledShowsTheTurnOnMessage() {
        let disabled = NSError(domain: NSFileProviderErrorDomain, code: -2011)
        XCTAssertEqual(FinderDomain.problem(for: disabled, fallback: FinderDomain.openFailed), FinderDomain.disabledMessage)
        XCTAssertEqual(
            FinderDomain.disabledMessage,
            "Turn on Album in System Settings → General → Login Items & Extensions → File Providers.")
        XCTAssertEqual(
            FinderDomain.problem(for: NSError(domain: NSFileProviderErrorDomain, code: -2001), fallback: FinderDomain.openFailed),
            FinderDomain.openFailed)
        XCTAssertEqual(
            FinderDomain.problem(for: NSError(domain: NSCocoaErrorDomain, code: -2011), fallback: FinderDomain.addFailed),
            FinderDomain.addFailed)

        let texts = FinderFolderTexts.texts(available: true, problem: FinderDomain.disabledMessage)
        XCTAssertEqual(texts.title, FinderDomain.disabledMessage)
        XCTAssertTrue(texts.opensSettings)
        XCTAssertFalse(FinderFolderTexts.texts(available: true, problem: FinderDomain.openFailed).opensSettings)
        XCTAssertFalse(FinderFolderTexts.texts(available: true, problem: nil).opensSettings)
        XCTAssertEqual(FinderDomain.extensionSettingsURL.scheme, "x-apple.systempreferences")
    }
}

// MARK: - M3: the edit panel never saves over an edit it could not read

@MainActor
final class EditLoadFailureTests: XCTestCase {
    actor FlakyEdits: EditService {
        var failLoads: Int
        var saved: [EditRecipe] = []
        let stored: EditRecipe
        init(failLoads: Int, stored: EditRecipe) {
            self.failLoads = failLoads
            self.stored = stored
        }
        struct NoAnswer: Error {}
        func edit(assetID: Int64) async throws -> EditRecipe? {
            if failLoads > 0 {
                failLoads -= 1
                throw NoAnswer()
            }
            return stored
        }
        func saveEdit(assetID: Int64, recipe: EditRecipe) async throws { saved.append(recipe) }
        func revertEdit(assetID: Int64) async throws { saved.append(EditRecipe()) }
    }

    func testFailedLoadBlocksSavingUntilARealLoad() async throws {
        var stored = EditRecipe()
        stored.light.exposure = 1.25
        let edits = FlakyEdits(failLoads: 1, stored: stored)
        let model = EditPanelModel(assetID: 7, service: edits, debounce: .milliseconds(10))
        await model.load()
        XCTAssertFalse(model.isLoaded)
        XCTAssertTrue(model.loadFailed)
        XCTAssertEqual(model.errorText, "The edits of this photo could not be read.")

        model.set(\.light.contrast, to: 30)
        model.reset(.light)
        await model.resetAll()
        try await Task.sleep(for: .milliseconds(100))
        await model.flush()
        let none = await edits.saved
        XCTAssertEqual(none, [], "nothing saves over the edit that could not be read")
        XCTAssertEqual(model.recipe, EditRecipe())

        // "Try again" reads the saved edit; then changes save on top of it.
        await model.load()
        XCTAssertTrue(model.isLoaded)
        XCTAssertFalse(model.loadFailed)
        XCTAssertNil(model.errorText)
        XCTAssertEqual(model.recipe.light.exposure, 1.25)
        model.set(\.light.contrast, to: 30)
        await model.flush()
        let saved = await edits.saved
        XCTAssertEqual(saved.last?.light.exposure, 1.25)
        XCTAssertEqual(saved.last?.light.contrast, 30)
    }
}
