import Foundation
import RollCore
@testable import RollEngine
import Synchronization
import XCTest

/// Every M2 API method (key guard, edits, pause and delete, faces) goes through `XPCEngineClient` →
/// `XPCEngineServer` on an anonymous listener to a fake engine: the arguments arrive unchanged, the
/// answers come back unchanged, and a typed `EngineError` stays typed.
final class XPCRoundTripTests: XCTestCase {
    private var engine: RecordingEngine!
    private var server: XPCEngineServer!
    private var client: XPCEngineClient!

    override func setUp() {
        engine = RecordingEngine()
        server = XPCEngineServer(engine: engine, listener: .anonymous(), policy: .acceptAll)
        server.resume()
        client = XPCEngineClient(endpoint: server.endpoint, catalogPath: engine.catalogPath)
    }

    override func tearDown() {
        client.invalidate()
        server.invalidate()
    }

    // MARK: - A download that nobody needs any more

    func testACancelledDownloadEndsInTheHelper() async throws {
        let engine = try XCTUnwrap(self.engine), client = try XCTUnwrap(self.client)
        for _ in 0..<20 {
            let page = Task { try await client.originalURL(assetID: 99) }
            page.cancel()
            guard case .failure(let error) = await page.result else { return XCTFail("a file came") }
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        let pages = (0..<2).map { _ in Task { try await client.originalURL(assetID: 99) } }
        for _ in 0..<500 where engine.endlessDownloads.withLock({ $0.running }) != 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(engine.endlessDownloads.withLock { $0.running }, 2)
        let before = engine.endlessDownloads.withLock { $0.cancelled }
        pages[0].cancel()
        _ = await pages[0].result
        for _ in 0..<500 where engine.endlessDownloads.withLock({ $0.running }) != 1 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(engine.endlessDownloads.withLock { $0.cancelled }, before + 1)
        XCTAssertEqual(engine.endlessDownloads.withLock { $0.running }, 1, "only that one")
        pages[1].cancel()
        let url = try await client.originalURL(assetID: 1)
        XCTAssertEqual(url, engine.catalogPath)
    }

    // MARK: - Key guard

    func testExistingBackupKeys() async {
        let keys = await client.existingBackupKeys()
        XCTAssertEqual(keys, RecordingEngine.existingKeys)
        XCTAssertEqual(engine.calls, [.existingBackupKeys])
    }

    func testRestoreKeysPassesEveryArgument() async throws {
        try await client.restoreKeys(passphrase: "pass", recoveryIdentity: "AGE-SECRET-KEY-1ABC")
        try await client.restoreKeys(
            passphrase: "pass", recoveryIdentity: "AGE-SECRET-KEY-1ABC", allowUnverifiedRecovery: true)
        XCTAssertEqual(engine.calls, [
            .restoreKeys(passphrase: "pass", recoveryIdentity: "AGE-SECRET-KEY-1ABC", allowUnverifiedRecovery: false),
            .restoreKeys(passphrase: "pass", recoveryIdentity: "AGE-SECRET-KEY-1ABC", allowUnverifiedRecovery: true),
        ])
    }

    func testRestoreKeysErrorStaysTyped() async {
        engine.failNext(with: .recoveryKeyCannotBeChecked)
        do {
            try await client.restoreKeys(passphrase: "pass", recoveryIdentity: "AGE-SECRET-KEY-1ABC")
            XCTFail("expected recoveryKeyCannotBeChecked")
        } catch {
            XCTAssertEqual(error as? EngineError, .recoveryKeyCannotBeChecked)
        }
    }

    // MARK: - Edits

    func testEditReadSaveRevert() async throws {
        var recipe = EditRecipe()
        recipe.light.exposure = 1.5
        recipe.light.contrast = -20

        let none = try await client.edit(assetID: 7)
        XCTAssertNil(none)
        try await client.saveEdit(assetID: 7, recipe: recipe)
        let saved = try await client.edit(assetID: 7)
        XCTAssertEqual(saved, recipe)
        try await client.revertEdit(assetID: 7)
        let reverted = try await client.edit(assetID: 7)
        XCTAssertNil(reverted)
        XCTAssertEqual(engine.calls, [
            .edit(assetID: 7), .saveEdit(assetID: 7, recipe: recipe), .edit(assetID: 7), .revertEdit(assetID: 7),
            .edit(assetID: 7),
        ])
    }

    func testSaveEditErrorStaysTyped() async {
        engine.failNext(with: .originalMissing("P1000001.RW2"))
        do {
            try await client.saveEdit(assetID: 7, recipe: EditRecipe())
            XCTFail("expected originalMissing")
        } catch {
            XCTAssertEqual(error as? EngineError, .originalMissing("P1000001.RW2"))
        }
    }

    // MARK: - Edits in the import review

    func testReviewRecipeReadAndSave() async throws {
        var recipe = EditRecipe()
        recipe.light.exposure = 0.7
        let none = try await client.reviewRecipe(cardID: "card", itemID: "DCIM/a.RW2")
        XCTAssertNil(none)
        try await client.saveReviewRecipe(cardID: "card", itemID: "DCIM/a.RW2", recipe: recipe)
        let saved = try await client.reviewRecipe(cardID: "card", itemID: "DCIM/a.RW2")
        XCTAssertEqual(saved, recipe)
        XCTAssertEqual(engine.calls, [
            .reviewRecipe(cardID: "card", itemID: "DCIM/a.RW2"),
            .saveReviewRecipe(cardID: "card", itemID: "DCIM/a.RW2", recipe: recipe),
            .reviewRecipe(cardID: "card", itemID: "DCIM/a.RW2"),
        ])
    }

    func testReviewEditSource() async throws {
        let info = try await client.reviewEditSource(cardID: "card", itemID: "i")
        XCTAssertEqual(info, RecordingEngine.editSource)
        XCTAssertEqual(engine.calls, [.reviewEditSource(cardID: "card", itemID: "i")])
    }

    func testRenderReviewItem() async throws {
        var recipe = EditRecipe()
        recipe.color.saturation = 12
        let data = try await client.renderReviewItem(
            cardID: "card", itemID: "i", recipe: recipe, maxPixel: 6000, wholeFrame: true)
        XCTAssertEqual(data, RecordingEngine.rendered)
        XCTAssertEqual(engine.calls, [
            .renderReviewItem(cardID: "card", itemID: "i", recipe: recipe, maxPixel: 6000, wholeFrame: true),
        ])
        engine.failNext(with: .unknownItem("i"))
        do {
            _ = try await client.renderReviewItem(
                cardID: "card", itemID: "i", recipe: recipe, maxPixel: 6000, wholeFrame: false)
            XCTFail("expected unknownItem")
        } catch {
            XCTAssertEqual(error as? EngineError, .unknownItem("i"))
        }
    }

    // MARK: - Pause and delete

    func testPauseAndResume() async throws {
        try await client.setUploadsPaused(true)
        let paused = await client.status()
        XCTAssertTrue(paused.uploadsPaused)
        try await client.setUploadsPaused(false)
        let resumed = await client.status()
        XCTAssertFalse(resumed.uploadsPaused)
        XCTAssertEqual(engine.calls, [.setUploadsPaused(true), .status, .setUploadsPaused(false), .status])
    }

    func testDeleteRestorePurge() async throws {
        try await client.deleteAssets(ids: [1, 2, 3])
        try await client.restoreAssets(ids: [2])
        let now = try await client.purgeDeleted(ids: [1, 3])
        let expired = try await client.purgeDeleted(ids: nil)
        XCTAssertEqual(now, RecordingEngine.purgeResult)
        XCTAssertEqual(expired, RecordingEngine.purgeResult)
        XCTAssertEqual(engine.calls, [
            .deleteAssets(ids: [1, 2, 3]), .restoreAssets(ids: [2]), .purgeDeleted(ids: [1, 3]), .purgeDeleted(ids: nil),
        ])
    }

    func testOVHRemoval() async throws {
        let status = await client.ovhRemovalStatus()
        XCTAssertEqual(status, RecordingEngine.ovhStatus)
        let result = try await client.removeFromOVH(accessKeyID: "AK", secret: "SK")
        XCTAssertEqual(result, RecordingEngine.ovhResult)
        XCTAssertEqual(engine.calls, [.ovhRemovalStatus, .removeFromOVH(accessKeyID: "AK", secret: "SK")])
    }

    func testRemoveFromOVHErrorStaysTyped() async {
        engine.failNext(with: .noOVHCopy)
        do {
            _ = try await client.removeFromOVH(accessKeyID: "AK", secret: "SK")
            XCTFail("expected noOVHCopy")
        } catch {
            XCTAssertEqual(error as? EngineError, .noOVHCopy)
        }
    }

    // MARK: - Faces

    func testFaceCalls() async throws {
        let progress = await client.faceScanProgress()
        XCTAssertEqual(progress, RecordingEngine.faceProgress)
        try await client.mergePeople([4, 5], into: 6)
        try await client.setPersonHidden(id: 6, hidden: true)
        try await client.setPersonHidden(id: 6, hidden: false)
        let crop = try await client.faceCropURL(faceID: 42)
        XCTAssertEqual(crop, RecordingEngine.faceCropURL(42))
        XCTAssertEqual(engine.calls, [
            .faceScanProgress, .mergePeople(ids: [4, 5], into: 6), .setPersonHidden(id: 6, hidden: true),
            .setPersonHidden(id: 6, hidden: false), .faceCropURL(faceID: 42),
        ])
    }

    func testFaceCropErrorStaysTyped() async {
        engine.failNext(with: .originalMissing("face 42"))
        do {
            _ = try await client.faceCropURL(faceID: 42)
            XCTFail("expected originalMissing")
        } catch {
            XCTAssertEqual(error as? EngineError, .originalMissing("face 42"))
        }
    }

    // MARK: - Events

    func testAssetsChangedReachesTheClient() async throws {
        let stream = client.events()
        let engine: RecordingEngine = self.engine
        // The subscription is set up asynchronously: send until one event arrives.
        let sender = Task {
            for _ in 0..<200 {
                engine.emit(.assetsChanged)
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        defer { sender.cancel() }
        var iterator = stream.makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertEqual(first, .assetsChanged)
    }

    // MARK: - Helper probe

    /// The app asks whether the helper answers before it repairs the registration (`HelperRepair`).
    func testAnswersWhenTheHelperAnswers() async {
        let answers = await client.answers(within: .seconds(5))
        XCTAssertTrue(answers)
    }

    func testDoesNotAnswerWhenTheHelperHangs() async {
        engine.stallSetupState()
        let started = ContinuousClock.now
        let answers = await client.answers(within: .milliseconds(300))
        XCTAssertFalse(answers)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(3), "the probe gives up after its timeout")
    }

    func testDoesNotAnswerWhenNobodyListens() async {
        server.invalidate()
        client.reconnect()
        let answers = await client.answers(within: .seconds(2))
        XCTAssertFalse(answers)
    }

    // MARK: - Coverage

    // MARK: - Import cancel and drag-in

    func testCancelImportAndStartFileImport() async throws {
        try await client.cancelImport(importID: "card-1")
        let urls = [URL(fileURLWithPath: "/Users/me/Desktop/Trip"), URL(fileURLWithPath: "/tmp/a b.RW2")]
        let id = try await client.startFileImport(urls: urls)
        XCTAssertEqual(id, RecordingEngine.fileImportID)
        XCTAssertEqual(engine.calls, [.cancelImport(importID: "card-1"), .startFileImport(urls: urls)])
    }

    func testStartFileImportErrorStaysTyped() async {
        engine.failNext(with: .noSupportedFiles(3))
        do {
            _ = try await client.startFileImport(urls: [URL(fileURLWithPath: "/tmp/notes.txt")])
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? EngineError, .noSupportedFiles(3))
        }
    }

    func testFavouriteAndAIEditCalls() async throws {
        let picture = URL(fileURLWithPath: "/tmp/an answer.jpg")
        try await client.setFavourite(assetIDs: [1, 2], isFavourite: true)
        let id = try await client.addAIEdit(sourceID: 2, imageFile: picture, prompt: "Remove the car")
        try await client.releaseAIEdits(ids: [id])
        XCTAssertEqual(id, RecordingEngine.newAIEditID)
        XCTAssertEqual(engine.calls, [
            .setFavourite(assetIDs: [1, 2], isFavourite: true),
            .addAIEdit(sourceID: 2, imageFile: picture, prompt: "Remove the car"), .releaseAIEdits(ids: [id]),
        ])
        engine.failNext(with: .alreadyInLibrary("P1.RW2"))
        do {
            _ = try await client.addAIEdit(sourceID: 2, imageFile: picture, prompt: "x")
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? EngineError, .alreadyInLibrary("P1.RW2"))
        }
    }

    // MARK: - Recovery

    func testRecoveryCalls() async throws {
        let found = try await client.findLibrary(key: .passphrase("pass"))
        XCTAssertEqual(found, RecordingEngine.found)
        try await client.recoverLibrary(foundID: "found", copyID: "copy")
        let status = await client.recoveryStatus()
        XCTAssertEqual(status, RecordingEngine.recovery)
        let test = try await client.testRecovery(key: .paperKey("AGE-SECRET-KEY-1ABC"))
        XCTAssertEqual(test, RecordingEngine.recoveryTest)
        let keys = await client.keysStatus()
        XCTAssertEqual(keys, RecordingEngine.keys)
        try await client.changePassphrase("new")
        let check = try await client.checkPaperKey("AGE-SECRET-KEY-1ABC")
        XCTAssertEqual(check, RecordingEngine.paperKeyCheck)
        try await client.takeOverLibrary()
        try await client.takeOverLibrary(withoutNewerWork: true)
        try await client.backUpLibraryDataNow()
        XCTAssertEqual(engine.calls, [
            .findLibrary(key: .passphrase("pass")), .recoverLibrary(foundID: "found", copyID: "copy"), .recoveryStatus,
            .testRecovery(key: .paperKey("AGE-SECRET-KEY-1ABC")), .keysStatus, .changePassphrase("new"),
            .checkPaperKey("AGE-SECRET-KEY-1ABC"), .takeOverLibrary, .takeOverLibraryWithoutNewerWork,
            .backUpLibraryDataNow,
        ])
        // The app tells these apart: they must cross the connection as they are.
        for error in [
            EngineError.bothKeysNeeded, .notActiveMac(name: "New MacBook"), .findAgain,
            .newerWorkOutOfReach(mac: "MacBook Pro", places: "Cloud copy 2"), .keyNotChecked("A key file in Cloud copy 1 is damaged."),
        ] {
            engine.failNext(with: error)
            do {
                _ = try await client.findLibrary(key: .passphrase("pass"))
                XCTFail("expected \(error)")
            } catch let thrown {
                XCTAssertEqual(thrown as? EngineError, error)
            }
        }
    }

    func testSharingCalls() async throws {
        let storage = RecordingEngine.shareStorage, share = RecordingEngine.share
        let shares = try await client.shares()
        XCTAssertEqual(shares, [share])
        let plan = try await client.sharePreview(collection: "Trip")
        XCTAssertEqual(plan, RecordingEngine.sharePlan)
        let new = try await client.createShare(collection: "Trip", password: "kanu-tobi", allowsRAW: false)
        XCTAssertEqual(new, share)
        try await client.updateShare(id: "s1")
        try await client.stopShare(id: "s1")
        let saved = try await client.shareStorage()
        XCTAssertEqual(saved, storage)
        let result = try await client.testShareStorage(storage, secret: "SK")
        try await client.forgetShare(id: "s1")
        try await client.retryShareVideos(id: "s1")
        XCTAssertEqual(result, DestinationTestResult(ok: true, message: "Sharing works."))
        XCTAssertEqual(engine.calls, [
            .shares, .sharePreview(collection: "Trip"), .createShare(collection: "Trip", password: "kanu-tobi", allowsRAW: false),
            .updateShare(id: "s1"), .stopShare(id: "s1"), .shareStorage, .testShareStorage(storage, secret: "SK"),
            .forgetShare(id: "s1"), .retryShareVideos(id: "s1"),
        ])
        engine.failNext(with: .alreadyShared("Trip"))
        do {
            _ = try await client.createShare(collection: "Trip", password: nil, allowsRAW: true)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? EngineError, .alreadyShared("Trip"))
        }
    }

    func testRecoveryPlaceMethodsRoundTrip() async throws {
        let place = DestinationSettings(id: "hot", kind: .sftp, host: "nas.example.net", username: "photos", path: "album")
        let result = try await client.connectBackupPlace(place, secret: "pw")
        XCTAssertEqual(result, DestinationTestResult(ok: true, message: "Connected."))
        try await client.removeBackupPlace(id: "hot")
        XCTAssertEqual(engine.calls, [.connectBackupPlace(place, secret: "pw"), .removeBackupPlace(id: "hot")])
    }

    // MARK: - Space

    func testSpaceCalls() async throws {
        let status = try await client.spaceStatus()
        XCTAssertEqual(status, RecordingEngine.space)
        try await client.setOriginalsLimit(nil)
        try await client.setOriginalsLimit(25_000_000_000)
        let preview = try await client.previewOriginalsLimit(10)
        XCTAssertEqual(preview, RecordingEngine.spacePreview)
        let source = try await client.editSourceURL(assetID: 4)
        XCTAssertEqual(source, .editingCopy(URL(fileURLWithPath: "/tmp/4.heic")))
        await client.noteUse(assetIDs: [4, 5])
        try await client.retrySmallCopies()
        XCTAssertEqual(engine.calls, [
            .spaceStatus, .setOriginalsLimit(nil), .setOriginalsLimit(25_000_000_000), .previewOriginalsLimit(10),
            .editSourceURL(assetID: 4), .noteUse(assetIDs: [4, 5]), .retrySmallCopies,
        ])
        // The app says this one in its own words.
        for expected in [EngineError.notEnoughSpace, .originalOutOfReach] {
            engine.failNext(with: expected)
            do {
                _ = try await client.editSourceURL(assetID: 4)
                XCTFail("expected an error")
            } catch { XCTAssertEqual(error as? EngineError, expected) }
        }
    }

    func testPresetCalls() async throws {
        let presets = AlbumPresets.all, ids = presets.map(\.id)
        try await client.savePresets(presets)
        try await client.deletePresets(ids: ids)
        XCTAssertEqual(engine.calls, [.savePresets(presets), .deletePresets(ids: ids)])
        engine.failNext(with: .notActiveMac(name: "Other"))
        do {
            try await client.savePresets(presets)
            XCTFail("expected an error")
        } catch { XCTAssertEqual(error as? EngineError, .notActiveMac(name: "Other")) }
    }

    // MARK: - Groups, location and many edits

    func testGroupLocationAndManyEditCalls() async throws {
        var recipe = EditRecipe()
        recipe.light.exposure = 0.5
        let edits = [SavedEdit(assetID: 1, recipe: recipe), SavedEdit(assetID: 2, recipe: EditRecipe())]
        try await client.groupPhotos(ids: [1, 2])
        try await client.takeOutOfGroup(ids: [2])
        try await client.putOnTop(assetID: 1)
        try await client.setLocation(assetIDs: [1, 2], place: "Rome")
        try await client.setLocation(assetIDs: [1], place: nil)
        try await client.saveEdits(edits)
        XCTAssertEqual(engine.calls, [
            .groupPhotos(ids: [1, 2]), .takeOutOfGroup(ids: [2]), .putOnTop(assetID: 1),
            .setLocation(assetIDs: [1, 2], place: "Rome"), .setLocation(assetIDs: [1], place: nil), .saveEdits(edits),
        ])
    }

    // MARK: - Empty card

    func testEmptyCardCrossesTheConnection() async throws {
        let result = try await client.emptyCard(cardID: "c", notInAlbum: 14, mark: -7)
        XCTAssertEqual(result, RecordingEngine.emptied)
        XCTAssertEqual(engine.calls, [.emptyCard(cardID: "c", notInAlbum: 14, mark: -7)])
        for refusal in [EngineError.moreFilesOnlyOnCard(15), .otherFilesOnlyOnCard] {
            engine.failNext(with: refusal)
            do {
                _ = try await client.emptyCard(cardID: "c", notInAlbum: 14, mark: -7)
                XCTFail("expected an error")
            } catch { XCTAssertEqual(error as? EngineError, refusal) }
        }
    }

    /// Each M2 request in `XPCCodecTests.allRequests` has a test here (update both when the API grows).
    func testEveryM2MethodIsCovered() {
        let m2: Set<String> = [
            "existingBackupKeys", "restoreKeys", "edit", "saveEdit", "revertEdit", "setUploadsPaused", "deleteAssets",
            "restoreAssets", "purgeDeleted", "ovhRemovalStatus", "removeFromOVH", "faceScanProgress", "mergePeople",
            "setPersonHidden", "faceCropURL",
        ]
        let m3: Set<String> = ["cancelImport", "startFileImport", "reviewRecipe", "saveReviewRecipe", "reviewEditSource",
                               "renderReviewItem"]
        let m5: Set<String> = ["setFavourite", "addAIEdit", "releaseAIEdits"]
        let m6: Set<String> = ["findLibrary", "recoverLibrary", "recoveryStatus", "testRecovery", "keysStatus",
                               "changePassphrase", "checkPaperKey", "takeOverLibrary", "takeOverLibraryWithoutNewerWork",
                               "backUpLibraryDataNow",
                               "shares", "sharePreview", "createShare", "updateShare", "stopShare", "shareStorage",
                               "testShareStorage", "forgetShare", "retryShareVideos", "connectBackupPlace", "removeBackupPlace",
                               "spaceStatus", "setOriginalsLimit", "previewOriginalsLimit", "editSourceURL", "noteUse",
                               "retrySmallCopies"]
        let m1: Set<String> = [
            "status", "cards", "reviewItems", "reviewThumbnail", "startImport", "backupProgress", "cleanCard", "ejectCard",
            "addToCollection", "removeFromCollection", "renamePerson", "originalURL", "setupKeys", "confirmRecoveryKey",
            "saveDestination", "testDestination", "catalogPath", "setupState", "importStatus",
        ]
        let m7: Set<String> = [
            "savePresets", "deletePresets", "groupPhotos", "takeOutOfGroup", "putOnTop", "setLocation", "saveEdits", "emptyCard",
        ]
        XCTAssertEqual(Set(XPCCodecTests.allRequests.map(\.method)), m1.union(m2).union(m3).union(m5).union(m6).union(m7))
    }
}

/// A `RollEngineAPI` that records each call as the `EngineRequest` the server decoded, and answers with
/// fixed values. `failNext` makes the next throwing call fail with an `EngineError`.
final class RecordingEngine: RollEngineAPI, @unchecked Sendable {
    // @unchecked: all state is in mutexes.
    static let existingKeys = ExistingKeys(
        found: [KeyFileRef(destinationID: "hot", key: "keys/daily-identity-abc.age")], unreachable: ["cold"])
    static let purgeResult = PurgeResult(purged: 2, skipped: 1, failed: 0, message: "One upload was still stopping.")
    static let ovhStatus = OVHRemovalStatus(
        ready: 3, waiting: 4, nextReadyDate: Date(timeIntervalSince1970: 1_800_000_000))
    static let ovhResult = OVHRemovalResult(removed: 3, stillLocked: 1, failed: 0, message: nil)
    static let faceProgress = FaceScanProgress(done: 10, total: 25, modelReady: true, message: "Scanning faces")
    static let editSource = EditSourceInfo(
        isRAW: true, width: 6000, height: 4000, asShotTemperature: 5200, asShotTint: 3, supportsLensCorrection: true,
        supportsEnhanced: true)
    static let rendered = Data((0..<200_000).map { UInt8(truncatingIfNeeded: $0) })
    static let fileImportID = "files-1"
    static func faceCropURL(_ id: Int64) -> URL { URL(fileURLWithPath: "/tmp/roll-tests/thumbs/faces/\(id).jpg") }

    let catalogPath = URL(fileURLWithPath: "/tmp/roll-tests/catalog.sqlite")
    private let recorded = Mutex<[EngineRequest]>([])
    private let failure = Mutex<EngineError?>(nil)
    private let paused = Mutex(false)
    private let edits = Mutex<[Int64: EditRecipe]>([:])
    private let hub = EventHub()

    var calls: [EngineRequest] { recorded.withLock { $0 } }

    func failNext(with error: EngineError) { failure.withLock { $0 = error } }

    func emit(_ event: EngineEvent) { hub.emit(event) }

    private func record(_ request: EngineRequest) { recorded.withLock { $0.append(request) } }

    /// Records the request, then throws the pending failure if there is one.
    private func recordThrowing(_ request: EngineRequest) throws {
        record(request)
        if let error = failure.withLock({ e in defer { e = nil }; return e }) { throw error }
    }

    func events() -> AsyncStream<EngineEvent> { hub.stream() }

    func status() async -> EngineStatus {
        record(.status)
        return EngineStatus(
            health: .safe, pendingUploads: 0, lastSnapshotAt: nil, destinations: [], uploadsPaused: paused.withLock { $0 })
    }

    // M1 methods are not under test here.
    func cards() async -> [CardSummary] { [] }
    func reviewItems(cardID: String) async throws -> [ReviewItem] { [] }
    func reviewThumbnail(cardID: String, itemID: String, maxPixel: Int) async throws -> Data? { nil }
    func startImport(cardID: String, decisions: [ReviewDecision]) async throws {}
    func backupProgress() async -> BackupProgress { .idle }
    func cleanCard(cardID: String, includeOlderBackedUp: Bool) async throws -> CleanResult {
        CleanResult(deleted: 0, refused: 0, skippedNotKept: 0)
    }
    func ejectCard(cardID: String) async throws {}
    func addToCollection(assetIDs: [Int64], name: String) async throws {}
    func removeFromCollection(assetIDs: [Int64], name: String, deletingIfEmpty: Bool) async throws {}
    func renamePerson(id: Int64, name: String) async throws {}
    /// Photo 99 comes from a cloud that never answers.
    let endlessDownloads = Mutex((running: 0, cancelled: 0))
    func originalURL(assetID: Int64) async throws -> URL {
        guard assetID == 99 else { return catalogPath }
        endlessDownloads.withLock { $0.running += 1 }
        defer { endlessDownloads.withLock { $0 = ($0.running - 1, $0.cancelled + 1) } }
        try await Task.sleep(for: .seconds(60))
        return catalogPath
    }
    func setupKeys(passphrase: String) async throws -> RecoveryKit {
        RecoveryKit(recoveryIdentityBech32: "", dailyRecipient: "", recoveryRecipient: "")
    }
    func confirmRecoveryKey(recoveryRecipient: String) async throws {}
    func saveDestination(_ d: DestinationSettings, secret: String?, anyway: Bool) async throws {}
    func testDestination(id: String) async throws -> DestinationTestResult { DestinationTestResult(ok: true, message: "") }
    private let stalls = Mutex(false)

    /// `setupState` (the helper probe's request) then never answers.
    func stallSetupState() { stalls.withLock { $0 = true } }

    func setupState() async -> SetupState {
        if stalls.withLock({ $0 }) { try? await Task.sleep(for: .seconds(30)) }
        return SetupState(hasKeys: true, destinations: [])
    }
    func importStatus(cardID: String) async -> CardImportStatus? { nil }

    // MARK: - Key guard

    func existingBackupKeys() async -> ExistingKeys {
        record(.existingBackupKeys)
        return Self.existingKeys
    }

    func restoreKeys(passphrase: String, recoveryIdentity: String, allowUnverifiedRecovery: Bool) async throws {
        try recordThrowing(.restoreKeys(
            passphrase: passphrase, recoveryIdentity: recoveryIdentity, allowUnverifiedRecovery: allowUnverifiedRecovery))
    }

    // MARK: - Edits

    func edit(assetID: Int64) async -> EditRecipe? {
        record(.edit(assetID: assetID))
        return edits.withLock { $0[assetID] }
    }

    func saveEdit(assetID: Int64, recipe: EditRecipe) async throws {
        try recordThrowing(.saveEdit(assetID: assetID, recipe: recipe))
        edits.withLock { $0[assetID] = recipe }
    }

    func revertEdit(assetID: Int64) async throws {
        try recordThrowing(.revertEdit(assetID: assetID))
        _ = edits.withLock { $0.removeValue(forKey: assetID) }
    }

    // MARK: - Edits in the import review

    private let reviewRecipes = Mutex<[String: EditRecipe]>([:])

    func reviewRecipe(cardID: String, itemID: String) async throws -> EditRecipe? {
        try recordThrowing(.reviewRecipe(cardID: cardID, itemID: itemID))
        return reviewRecipes.withLock { $0[itemID] }
    }

    func saveReviewRecipe(cardID: String, itemID: String, recipe: EditRecipe) async throws {
        try recordThrowing(.saveReviewRecipe(cardID: cardID, itemID: itemID, recipe: recipe))
        reviewRecipes.withLock { $0[itemID] = recipe }
    }

    func reviewEditSource(cardID: String, itemID: String) async throws -> EditSourceInfo {
        try recordThrowing(.reviewEditSource(cardID: cardID, itemID: itemID))
        return Self.editSource
    }

    func renderReviewItem(
        cardID: String, itemID: String, recipe: EditRecipe, maxPixel: Int, wholeFrame: Bool
    ) async throws -> Data {
        try recordThrowing(.renderReviewItem(
            cardID: cardID, itemID: itemID, recipe: recipe, maxPixel: maxPixel, wholeFrame: wholeFrame))
        return Self.rendered
    }

    // MARK: - Import cancel and drag-in

    func cancelImport(importID: String) async throws { try recordThrowing(.cancelImport(importID: importID)) }

    func startFileImport(urls: [URL]) async throws -> String {
        try recordThrowing(.startFileImport(urls: urls))
        return Self.fileImportID
    }

    // MARK: - Favourites and AI edits

    static let newAIEditID: Int64 = 77

    func setFavourite(assetIDs: [Int64], isFavourite: Bool) async throws {
        try recordThrowing(.setFavourite(assetIDs: assetIDs, isFavourite: isFavourite))
    }

    func addAIEdit(sourceID: Int64, imageFile: URL, prompt: String) async throws -> Int64 {
        try recordThrowing(.addAIEdit(sourceID: sourceID, imageFile: imageFile, prompt: prompt))
        return Self.newAIEditID
    }

    func releaseAIEdits(ids: [Int64]) async throws { try recordThrowing(.releaseAIEdits(ids: ids)) }

    // MARK: - Recovery

    private static let date = Date(timeIntervalSince1970: 1_800_000_000)
    static let found = FoundLibrary(id: "found", macName: "Old Mac", copies: [LibraryCopy(
        id: "copy", date: date, macName: "Old Mac", photos: 4, videos: 1, collections: 2, edits: 1, people: 1, addedLater: 1,
        isSuggested: true, note: "A note.")], needsBothKeys: true)
    static let recovery = RecoveryStatus(
        phase: .fillingIn(done: 2, total: 5),
        waiting: [WaitingPhoto(assetID: 3, name: "P1.RW2", date: date, reason: .missing)], message: "A message.")
    static let recoveryTest = RecoveryTestResult(
        ok: false, date: date, photosInCatalog: 5, photosFound: ["hot": 5, "cold": 4], filesChecked: 6, keyKind: .paperKey,
        problems: ["Cloud copy 2 has 4 of 5 photos.", "Cloud copy 2 has no library information."],
        gaps: [PlaceGap(place: "cold", parts: [.libraryInformation], state: .lost, problem: "Cloud copy 2 has no library information.")])
    static let keys = KeysStatus(
        passphraseSetAt: date, paperKeyCheckedAt: nil, lastTest: recoveryTest,
        activeMac: .init(isThisMac: false, name: "New MacBook"), movedFromAnotherMac: true, newPassphraseSince: date,
        otherMacHasNewerWork: true, oldPassphraseInBackup: true, paperKeyInBackup: false, placesWithoutPassphrase: ["Cloud copy 2"],
        keysOpenEveryPlace: false)
    static let paperKeyCheck = PaperKeyCheck(isRight: true, places: ["Cloud copy 1", "Cloud copy 2"])

    func findLibrary(key: RecoveryKey) async throws -> FoundLibrary {
        try recordThrowing(.findLibrary(key: key))
        return Self.found
    }

    func recoverLibrary(foundID: String, copyID: String) async throws {
        try recordThrowing(.recoverLibrary(foundID: foundID, copyID: copyID))
    }

    func recoveryStatus() async -> RecoveryStatus {
        record(.recoveryStatus)
        return Self.recovery
    }

    func testRecovery(key: RecoveryKey) async throws -> RecoveryTestResult {
        try recordThrowing(.testRecovery(key: key))
        return Self.recoveryTest
    }

    func keysStatus() async -> KeysStatus {
        record(.keysStatus)
        return Self.keys
    }

    func changePassphrase(_ new: String) async throws { try recordThrowing(.changePassphrase(new)) }

    func checkPaperKey(_ text: String) async throws -> PaperKeyCheck {
        try recordThrowing(.checkPaperKey(text))
        return Self.paperKeyCheck
    }

    func takeOverLibrary(withoutNewerWork: Bool) async throws {
        try recordThrowing(withoutNewerWork ? .takeOverLibraryWithoutNewerWork : .takeOverLibrary)
    }
    func backUpLibraryDataNow() async throws { try recordThrowing(.backUpLibraryDataNow) }

    // MARK: - Sharing

    static let shareStorage = ShareStorageSettings(
        endpoint: "https://s3.example.test", region: "r", bucket: "shares", accessKeyID: "AK", publicAddress: "https://p.example.test")
    static let sharePlan = SharePlan(
        collection: "Trip", photos: 3, videos: 1, rawFiles: 2, bytes: 10, rawBytes: 20, leftOut: ["Long.mov"])
    static let share = ShareSummary(
        id: "s1", collection: "Trip", title: "Trip", url: URL(string: "https://p.example.test/s/s1/index.html#key")!,
        hasPassword: true, allowsRAW: false, state: .preparing(done: 1, total: 4), changesSince: 2, leftOut: ["Long.mov"],
        problem: "The storage does not answer.", waits: .paused(.lowBattery),
        bucket: ShareBucket(endpoint: "https://s3.example.test", region: "r", bucket: "shares", publicAddress: "https://p.example.test"),
        rawFiles: 3, interrupted: ["Concert.mov"])

    func shares() async -> [ShareSummary] {
        record(.shares)
        return [Self.share]
    }

    func sharePreview(collection: String) async throws -> SharePlan {
        try recordThrowing(.sharePreview(collection: collection))
        return Self.sharePlan
    }

    func createShare(collection: String, password: String?, allowsRAW: Bool) async throws -> ShareSummary {
        try recordThrowing(.createShare(collection: collection, password: password, allowsRAW: allowsRAW))
        return Self.share
    }

    func updateShare(id: String) async throws { try recordThrowing(.updateShare(id: id)) }
    func stopShare(id: String) async throws { try recordThrowing(.stopShare(id: id)) }
    func forgetShare(id: String) async throws { try recordThrowing(.forgetShare(id: id)) }
    func retryShareVideos(id: String) async throws { try recordThrowing(.retryShareVideos(id: id)) }

    func shareStorage() async -> ShareStorageSettings? {
        record(.shareStorage)
        return Self.shareStorage
    }

    func testShareStorage(_ settings: ShareStorageSettings, secret: String?) async throws -> DestinationTestResult {
        try recordThrowing(.testShareStorage(settings, secret: secret))
        return DestinationTestResult(ok: true, message: "Sharing works.")
    }

    // MARK: - The places of a recovery

    func connectBackupPlace(_ d: DestinationSettings, secret: String?) async throws -> DestinationTestResult {
        try recordThrowing(.connectBackupPlace(d, secret: secret))
        return DestinationTestResult(ok: true, message: "Connected.")
    }

    func removeBackupPlace(id: String) async throws { try recordThrowing(.removeBackupPlace(id: id)) }

    // MARK: - Space

    static let space = SpaceStatus(
        usedBytes: 30_000_000_000, limitBytes: 25_000_000_000, originalsHere: 900, originalsOnlyInBackup: 400,
        editingCopiesReady: 1200, editingCopiesTotal: 1290, originalsWithoutCopy: 10, failedVideos: 1,
        damagedOriginals: ["P1.RW2"], blockedReason: "Test the recovery first.")
    static let spacePreview = SpacePreview(leaving: 12, leavingBytes: 400_000_000)

    func spaceStatus() async throws -> SpaceStatus {
        record(.spaceStatus)
        return Self.space
    }
    func setOriginalsLimit(_ bytes: Int64?) async throws { try recordThrowing(.setOriginalsLimit(bytes)) }
    func previewOriginalsLimit(_ bytes: Int64) async throws -> SpacePreview {
        try recordThrowing(.previewOriginalsLimit(bytes))
        return Self.spacePreview
    }
    func editSourceURL(assetID: Int64) async throws -> EditSource {
        try recordThrowing(.editSourceURL(assetID: assetID))
        return .editingCopy(URL(fileURLWithPath: "/tmp/\(assetID).heic"))
    }
    func noteUse(assetIDs: [Int64]) async { record(.noteUse(assetIDs: assetIDs)) }
    func retrySmallCopies() async throws { try recordThrowing(.retrySmallCopies) }

    // MARK: - Presets

    func savePresets(_ presets: [Preset]) async throws { try recordThrowing(.savePresets(presets)) }
    func deletePresets(ids: [UUID]) async throws { try recordThrowing(.deletePresets(ids: ids)) }

    // MARK: - Groups, location and many edits

    func groupPhotos(ids: [Int64]) async throws { try recordThrowing(.groupPhotos(ids: ids)) }
    func takeOutOfGroup(ids: [Int64]) async throws { try recordThrowing(.takeOutOfGroup(ids: ids)) }
    func putOnTop(assetID: Int64) async throws { try recordThrowing(.putOnTop(assetID: assetID)) }
    func setLocation(assetIDs: [Int64], place: String?) async throws {
        try recordThrowing(.setLocation(assetIDs: assetIDs, place: place))
    }
    func saveEdits(_ edits: [SavedEdit]) async throws { try recordThrowing(.saveEdits(edits)) }

    // MARK: - Empty card

    static let emptied = CleanResult(deleted: 126, refused: 0, skippedNotKept: 0, deletedNotInAlbum: 14)

    func emptyCard(cardID: String, notInAlbum: Int, mark: Int) async throws -> CleanResult {
        try recordThrowing(.emptyCard(cardID: cardID, notInAlbum: notInAlbum, mark: mark))
        return Self.emptied
    }

    // MARK: - Pause and delete

    func setUploadsPaused(_ value: Bool) async throws {
        try recordThrowing(.setUploadsPaused(value))
        paused.withLock { $0 = value }
    }

    func deleteAssets(ids: [Int64]) async throws { try recordThrowing(.deleteAssets(ids: ids)) }

    func restoreAssets(ids: [Int64]) async throws { try recordThrowing(.restoreAssets(ids: ids)) }

    func purgeDeleted(ids: [Int64]?) async throws -> PurgeResult {
        try recordThrowing(.purgeDeleted(ids: ids))
        return Self.purgeResult
    }

    func ovhRemovalStatus() async -> OVHRemovalStatus {
        record(.ovhRemovalStatus)
        return Self.ovhStatus
    }

    func removeFromOVH(accessKeyID: String, secret: String) async throws -> OVHRemovalResult {
        try recordThrowing(.removeFromOVH(accessKeyID: accessKeyID, secret: secret))
        return Self.ovhResult
    }

    // MARK: - Faces

    func faceScanProgress() async -> FaceScanProgress {
        record(.faceScanProgress)
        return Self.faceProgress
    }

    func mergePeople(_ ids: [Int64], into target: Int64) async throws {
        try recordThrowing(.mergePeople(ids: ids, into: target))
    }

    func setPersonHidden(id: Int64, hidden: Bool) async throws {
        try recordThrowing(.setPersonHidden(id: id, hidden: hidden))
    }

    func faceCropURL(faceID: Int64) async throws -> URL {
        try recordThrowing(.faceCropURL(faceID: faceID))
        return Self.faceCropURL(faceID)
    }
}
