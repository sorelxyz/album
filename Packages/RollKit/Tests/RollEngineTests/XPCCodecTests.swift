import Foundation
import RollCore
@testable import RollEngine
import XCTest

final class XPCCodecTests: XCTestCase {
    static let allRequests: [EngineRequest] = [
        .status,
        .cards,
        .reviewItems(cardID: "c"),
        .reviewThumbnail(cardID: "c", itemID: "DCIM/100_PANA/P1000001.RW2", maxPixel: 256),
        .startImport(cardID: "c", decisions: [ReviewDecision(itemID: "i", keep: true, collections: ["Trip"])]),
        .backupProgress,
        .cleanCard(cardID: "c", includeOlderBackedUp: true),
        .ejectCard(cardID: "c"),
        .addToCollection(assetIDs: [1, 2], name: "Trip"),
        .removeFromCollection(assetIDs: [1, 2], name: "Trip", deletingIfEmpty: true),
        .renamePerson(id: 3, name: "Nora"),
        .originalURL(assetID: 4),
        .setupKeys(passphrase: "secret"),
        .confirmRecoveryKey(recoveryRecipient: "age1b"),
        .saveDestination(
            DestinationSettings(id: "hot", kind: .sftp, host: "h", port: 23, username: "u", path: "roll", hostKey: "ssh-ed25519 AAAA"),
            secret: "pw"),
        .saveDestination(DestinationSettings(id: "cold", kind: .s3, bucket: "b"), secret: nil),
        .saveDestination(DestinationSettings(id: "cold", kind: .s3, bucket: "b"), secret: nil, anyway: true),
        .testDestination(id: "hot"),
        .catalogPath,
        .setupState,
        .importStatus(cardID: "c"),
        .existingBackupKeys,
        .restoreKeys(passphrase: "p", recoveryIdentity: "AGE-SECRET-KEY-1X", allowUnverifiedRecovery: true),
        .edit(assetID: 5),
        .saveEdit(assetID: 5, recipe: EditRecipe()),
        .revertEdit(assetID: 5),
        .reviewRecipe(cardID: "c", itemID: "DCIM/100_PANA/P1000001.RW2"),
        .saveReviewRecipe(cardID: "c", itemID: "i", recipe: EditRecipe()),
        .reviewEditSource(cardID: "c", itemID: "i"),
        .renderReviewItem(cardID: "c", itemID: "i", recipe: EditRecipe(), maxPixel: 1024, wholeFrame: true),
        .setUploadsPaused(true),
        .deleteAssets(ids: [1, 2]),
        .restoreAssets(ids: [1]),
        .purgeDeleted(ids: nil),
        .purgeDeleted(ids: [2]),
        .ovhRemovalStatus,
        .removeFromOVH(accessKeyID: "AK", secret: "SK"),
        .faceScanProgress,
        .mergePeople(ids: [1, 2], into: 3),
        .setPersonHidden(id: 3, hidden: true),
        .faceCropURL(faceID: 7),
        // MARK: - Import cancel and drag-in
        .cancelImport(importID: "c"),
        .startFileImport(urls: [URL(fileURLWithPath: "/Users/me/Desktop/Trip"), URL(fileURLWithPath: "/tmp/a b.RW2")]),
        // MARK: - Favourites and AI edits
        .setFavourite(assetIDs: [1, 2], isFavourite: true),
        .addAIEdit(sourceID: 1, imageFile: URL(fileURLWithPath: "/tmp/an answer.jpg"), prompt: "Remove the car"),
        .releaseAIEdits(ids: [3]),
        // MARK: - Recovery
        .findLibrary(key: .passphrase("p")),
        .findLibrary(key: .both(passphrase: "p", paperKey: "AGE-SECRET-KEY-1X")),
        .recoverLibrary(foundID: "f", copyID: "catalog/a"),
        .recoveryStatus,
        .testRecovery(key: .paperKey("AGE-SECRET-KEY-1X")),
        .keysStatus,
        .changePassphrase("new"),
        .checkPaperKey("AGE-SECRET-KEY-1X"),
        .takeOverLibrary,
        .takeOverLibraryWithoutNewerWork,
        .backUpLibraryDataNow,
        // MARK: - Sharing
        .shares,
        .sharePreview(collection: "Trip"),
        .createShare(collection: "Trip", password: "kanu-tobi", allowsRAW: true),
        .createShare(collection: "Trip", password: nil, allowsRAW: false),
        .updateShare(id: "s1"),
        .stopShare(id: "s1"),
        .shareStorage,
        .testShareStorage(RecordingEngine.shareStorage, secret: "SK"),
        .forgetShare(id: "s1"),
        .retryShareVideos(id: "s1"),
        .connectBackupPlace(DestinationSettings(id: "hot", kind: .sftp, host: "nas.example.net", username: "photos"), secret: "pw"),
        .removeBackupPlace(id: "hot"),
        // MARK: - Space
        .spaceStatus,
        .setOriginalsLimit(nil),
        .setOriginalsLimit(25_000_000_000),
        .previewOriginalsLimit(10),
        .editSourceURL(assetID: 4),
        .noteUse(assetIDs: [4, 5]),
        .retrySmallCopies,
        // MARK: - Presets
        .savePresets(AlbumPresets.all),
        .deletePresets(ids: AlbumPresets.all.map(\.id)),
        // MARK: - Groups
        .groupPhotos(ids: [1, 2]),
        .takeOutOfGroup(ids: [2]),
        .putOnTop(assetID: 1),
        // MARK: - Location
        .setLocation(assetIDs: [1, 2], place: "Trattoria da Enzo"),
        .setLocation(assetIDs: [1], place: nil),
        // MARK: - Many edits
        .saveEdits([SavedEdit(assetID: 1, recipe: EditRecipe())]),
        // MARK: - Empty card
        .emptyCard(cardID: "c", notInAlbum: 14, mark: -7),
    ]

    func testEveryRequestRoundTripsJSON() throws {
        let data = try JSONEncoder().encode(Self.allRequests)
        XCTAssertEqual(try JSONDecoder().decode([EngineRequest].self, from: data), Self.allRequests)
        // Every API method has a request.
        XCTAssertEqual(Set(Self.allRequests.map(\.method)).count, 78)
    }

    /// Drives and one place: the new cases, and a test result with and without what it learned.
    func testBackupPlacesRoundTrip() throws {
        let status = EngineStatus(
            health: .onePlace, pendingUploads: 0, lastSnapshotAt: nil,
            destinations: [
                DestinationStatus(
                    id: "hot", kind: .local, reachable: nil, verifiedBytes: 1, missingDrive: "Photos", isUnchecked: true, sharesDisk: true, riskyDisk: .library),
            ])
        XCTAssertEqual(try JSONDecoder().decode(EngineStatus.self, from: JSONEncoder().encode(status)), status)
        // A helper of an earlier version says nothing about it.
        let old = try JSONDecoder().decode(
            DestinationStatus.self, from: Data(#"{"id":"hot","kind":"sftp","verifiedBytes":9}"#.utf8))
        XCTAssertEqual(old, DestinationStatus(id: "hot", kind: .sftp, reachable: nil, verifiedBytes: 9))
        let pause = PauseReason.placeNotConnected(id: "hot", name: "Photos")
        XCTAssertEqual(try JSONDecoder().decode(PauseReason.self, from: JSONEncoder().encode(pause)), pause)
        let result = DestinationTestResult(
            ok: true, message: "Connected.", deleteLock: false, verifiesByReading: true, suggestsReading: true)
        XCTAssertEqual(try JSONDecoder().decode(DestinationTestResult.self, from: JSONEncoder().encode(result)), result)
        XCTAssertEqual(
            try JSONDecoder().decode(DestinationTestResult.self, from: Data(#"{"ok":true,"message":"Connected."}"#.utf8)),
            DestinationTestResult(ok: true, message: "Connected."))
    }

    /// The final fix wave: the thumbnails event, the engine's build in the status, the typed timeout.
    func testThumbnailsEventBuildAndTimeoutRoundTrip() throws {
        let events: [EngineEvent] = [.assetsChanged, .thumbnailsChanged(contentHashes: ["aa11", "bb22"])]
        XCTAssertEqual(try JSONDecoder().decode([EngineEvent].self, from: JSONEncoder().encode(events)), events)
        let status = EngineStatus(
            health: .safe, pendingUploads: 0, lastSnapshotAt: nil, destinations: [], uploadsPaused: true,
            build: "0.1.0 (1) 7c8c4d5 20261223010203")
        XCTAssertEqual(try JSONDecoder().decode(EngineStatus.self, from: JSONEncoder().encode(status)), status)
        // A status from an older helper has no build.
        let old = Data(#"{"health":{"safe":{}},"pendingUploads":0,"destinations":[]}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(EngineStatus.self, from: old).build)
        XCTAssertEqual(XPCEngineError.timedOut("status").errorDescription, "The backup helper did not answer in time.")
    }

    /// After an update the old helper can answer for a moment.
    func testAnswersOfAnOlderHelperAboutSpaceAndKeys() throws {
        let space = try JSONDecoder().decode(
            SpaceStatus.self, from: Data(#"{"usedBytes":5,"limitBytes":9,"originalsHere":2,"failedVideos":1}"#.utf8))
        XCTAssertEqual(space, SpaceStatus(usedBytes: 5, limitBytes: 9, originalsHere: 2, failedVideos: 1))
        let preview = try JSONDecoder().decode(SpacePreview.self, from: Data(#"{"leaving":5,"leavingBytes":9}"#.utf8))
        XCTAssertEqual(preview, SpacePreview(leaving: 5, leavingBytes: 9))
        let keys = try JSONDecoder().decode(KeysStatus.self, from: Data(#"{"activeMac":{"isThisMac":true}}"#.utf8))
        XCTAssertEqual(keys, KeysStatus(activeMac: .init(isThisMac: true, name: nil)))
        for reason in RecoveryTestReason.allCases {
            let status = KeysStatus(testReason: reason, activeMac: .init(isThisMac: true, name: nil))
            XCTAssertEqual(try JSONDecoder().decode(KeysStatus.self, from: JSONEncoder().encode(status)), status)
            let preview = SpacePreview(
                leaving: 1, afterCopies: 3, afterCopiesBytes: 4, waiting: 2, block: .recoveryTest(reason), copiesBlock: .lowSpace(gigabytes: 10))
            XCTAssertEqual(try JSONDecoder().decode(SpacePreview.self, from: JSONEncoder().encode(preview)), preview)
        }
    }

    /// The old helper reads a request with an id as before, and it takes a cancel for a request that it does not know.
    func testAnOlderHelperReadsARequestThatCanBeTakenBack() throws {
        for request in [EngineRequest.originalURL(assetID: 4), .editSourceURL(assetID: 5)] {
            let data = try CancellableCall.data(request, id: "a")
            XCTAssertEqual(try JSONDecoder().decode(EngineRequest.self, from: data), request)
            XCTAssertEqual(try JSONDecoder().decode(CancellableCall.self, from: data).id, "a")
        }
        XCTAssertThrowsError(try JSONDecoder().decode(EngineRequest.self, from: JSONEncoder().encode(CancellableCall(cancel: "a"))))
        let plain = try JSONDecoder().decode(CancellableCall.self, from: JSONEncoder().encode(EngineRequest.status))
        XCTAssertNil(plain.id ?? plain.cancel)
    }

    /// The app has to know that an edit is saved, also when its thumbnails are not made.
    func testAnErrorOfAnEditStaysTyped() {
        for error in [EditError.thumbnailsFailed("no \"network\""), .notAPhoto("CLIP.MP4")] {
            let there = XPCErrorWire.decode(XPCErrorWire.encode(error))
            XCTAssertEqual(there as? EditError, error)
            XCTAssertEqual(there.localizedDescription, error.localizedDescription)
        }
        XCTAssertEqual(XPCErrorWire.decode("Something else.").localizedDescription, "Something else.")
    }

    func testBuildTextNamesVersionCommitAndStamp() {
        XCTAssertEqual(RollBuild.describe(["CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "1"]), "0.1.0 (1)")
        XCTAssertEqual(RollBuild.describe([
            "CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "1", "RollBuildCommit": "7c8c4d5",
            "RollBuildStamp": "20261223010203",
        ]), "0.1.0 (1) 7c8c4d5 20261223010203")
        XCTAssertEqual(RollBuild.describe(["CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "1", "RollBuildCommit": ""]),
                       "0.1.0 (1)")
    }

    func testEveryResponseRoundTripsJSON() throws {
        let stage = StageProgress(done: 1, total: 2, bytesDone: 3, bytesTotal: 4, bytesPerSecond: 5)
        let responses: [EngineResponse] = [
            .void,
            .status(EngineStatus(health: .backingUp, pendingUploads: 2, lastSnapshotAt: nil, destinations: [])),
            .cards([CardSummary(id: "c", volumeName: "LUMIX", cameraModel: "DC-S5M2X", cameraSerial: "X",
                                newCount: 1, newBytes: 2, alreadyBackedUpCount: 3)]),
            .reviewItems([ReviewItem(id: "i", fileName: "P1.RW2", kind: .photo, captureDate: Date(timeIntervalSince1970: 9),
                                     byteSize: 10, alreadyBackedUp: false)]),
            .thumbnail(Data([1, 2, 3])),
            .thumbnail(nil),
            .backupProgress(BackupProgress(local: stage, hot: stage, cold: .idle, files: [], pause: .lowBattery)),
            .cleanResult(CleanResult(deleted: 1, refused: 2, skippedNotKept: 3)),
            .cleanResult(CleanResult(
                deleted: 126, refused: 2, skippedNotKept: 0, otherFiles: 4, deletedNotInAlbum: 14, notDeleted: 1)),
            .url(URL(fileURLWithPath: "/tmp/a b.RW2")),
            .recoveryKit(RecoveryKit(recoveryIdentityBech32: "AGE-SECRET-KEY-1X", dailyRecipient: "age1a", recoveryRecipient: "age1b")),
            .destinationTest(DestinationTestResult(ok: false, message: "No route")),
            .destinationTest(DestinationTestResult(ok: true, message: "Connected.", hostKeyFingerprint: "SHA256:abc")),
            .setupState(SetupState(
                hasKeys: true, destinations: [DestinationSettings(id: "hot", kind: .sftp, host: "h", hostKey: "ssh-ed25519 AAAA")])),
            .importStatus(CardImportStatus(
                kept: 3, localVerified: 3, fullyBackedUp: 2, deletableNow: 2, olderBackedUp: 4,
                olderBackedUpSince: Date(timeIntervalSince1970: 1_800_000_000))),
            .importStatus(CardImportStatus(
                kept: 3, localVerified: 3, fullyBackedUp: 2, deletableNow: 2, olderBackedUp: 4, olderBackedUpSince: nil,
                onCard: 20, notInAlbum: 13, inAlbumNotSafe: 1, notInAlbumMark: -7)),
            .importStatus(nil),
            .existingKeys(ExistingKeys(found: [KeyFileRef(destinationID: "hot", key: "keys/daily-identity-aaaaaaaa.age")], unreachable: ["cold"])),
            .editRecipe(EditRecipe()),
            .editRecipe(nil),
            .purgeResult(PurgeResult(purged: 1, skipped: 2, failed: 3, message: "m")),
            .ovhRemovalStatus(OVHRemovalStatus(ready: 1, waiting: 2, nextReadyDate: Date(timeIntervalSince1970: 1_800_000_000))),
            .ovhRemovalStatus(OVHRemovalStatus(ready: 1, waiting: 0, nextReadyDate: nil, refusingPlaces: ["cold"])),
            .ovhRemovalResult(OVHRemovalResult(removed: 1, stillLocked: 2, failed: 0, message: nil)),
            .faceScanProgress(FaceScanProgress(done: 1, total: 2, modelReady: false, message: "Downloading the face model")),
            .importID("files-1"),
            // MARK: - Recovery
            .foundLibrary(RecordingEngine.found),
            .recoveryStatus(RecordingEngine.recovery),
            .recoveryTest(RecordingEngine.recoveryTest),
            .keysStatus(RecordingEngine.keys),
            .isRight(true, places: ["Cloud copy 1"]),
            .isRight(false, places: nil),
            // MARK: - Space
            .spaceStatus(RecordingEngine.space),
            .spacePreview(RecordingEngine.spacePreview),
            .shownFile(.editingCopy(URL(fileURLWithPath: "/tmp/a.heic"))),
            .shownFile(.original(URL(fileURLWithPath: "/tmp/a b.RW2"))),
            .assetID(7),
            .backupProgress(BackupProgress(
                local: stage, hot: stage, cold: stage,
                files: [FileBackupState(assetID: 1, fileName: "a", local: 1, hot: 1, cold: 1, note: nil, fullyBackedUp: true)],
                pause: nil)),
        ]
        let data = try JSONEncoder().encode(responses)
        XCTAssertEqual(try JSONDecoder().decode([EngineResponse].self, from: data), responses)
    }

    /// After an update the helper of the earlier version can answer for a moment, and saved files are older too. Each type that
    /// this version gave a new field decodes without it.
    func testAnAnswerWithoutTheNewFieldsDecodes() throws {
        func check<T: Codable & Equatable>(_ new: T, without fields: [String], is old: T, line: UInt = #line) throws {
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(new)) as? [String: Any], line: line)
            for field in fields { XCTAssertNotNil(json.removeValue(forKey: field), field, line: line) }
            XCTAssertEqual(try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: json)), old, line: line)
        }
        let file = KeyFileRef(destinationID: "hot", key: "keys/daily-identity-aaaaaaaa.age")
        try check(
            ExistingKeys(found: [file], unreachable: ["cold"], reasons: ["cold": .loginRefused]), without: ["reasons"],
            is: ExistingKeys(found: [file], unreachable: ["cold"]))
        try check(
            DestinationStatus(id: "hot", kind: .local, reachable: false, verifiedBytes: 1, missingDrive: "Photos", isUnchecked: true),
            without: ["missingDrive", "isUnchecked"], is: DestinationStatus(id: "hot", kind: .local, reachable: false, verifiedBytes: 1))
        try check(
            DestinationTestResult(ok: true, message: "m", deleteLock: true, verifiesByReading: true, suggestsReading: true),
            without: ["deleteLock", "verifiesByReading", "suggestsReading"], is: DestinationTestResult(ok: true, message: "m"))
        try check(
            DestinationSettings(
                id: "hot", kind: .local, path: "p", volumeID: "v", volumeName: "Photos", deleteLock: false, verifiesByReading: true,
                refusesChecksums: true),
            without: ["volumeID", "volumeName", "deleteLock", "verifiesByReading", "refusesChecksums"],
            is: DestinationSettings(id: "hot", kind: .local, path: "p"))
        // Not zero: "0 photos are only on this card" would be a wrong answer.
        try check(
            CardImportStatus(
                kept: 1, localVerified: 1, fullyBackedUp: 1, deletableNow: 1, olderBackedUp: 0, olderBackedUpSince: nil,
                onCard: 3, notInAlbum: 2, inAlbumNotSafe: 1, notInAlbumMark: 7),
            without: ["onCard", "notInAlbum", "inAlbumNotSafe", "notInAlbumMark"],
            is: CardImportStatus(
                kept: 1, localVerified: 1, fullyBackedUp: 1, deletableNow: 1, olderBackedUp: 0, olderBackedUpSince: nil))
        try check(
            CleanResult(deleted: 3, refused: 0, skippedNotKept: 0, deletedNotInAlbum: 2, notDeleted: 1),
            without: ["deletedNotInAlbum", "notDeleted"], is: CleanResult(deleted: 3, refused: 0, skippedNotKept: 0))
        try check(
            OVHRemovalStatus(ready: 1, waiting: 0, nextReadyDate: nil, refusingPlaces: ["cold"]), without: ["refusingPlaces"],
            is: OVHRemovalStatus(ready: 1, waiting: 0, nextReadyDate: nil))
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        func test(old: Bool?, ending: RecoveryTestResult.Ending? = nil, gaps: [PlaceGap]? = nil) -> RecoveryTestResult {
            RecoveryTestResult(
                ok: true, date: date, photosInCatalog: 1, photosFound: ["hot": 1], filesChecked: 1, keyKind: .passphrase, problems: [],
                usedOldPassphrase: old, ending: ending, gaps: gaps)
        }
        try check(test(old: false, ending: .stopped, gaps: []), without: ["usedOldPassphrase", "ending", "gaps"], is: test(old: nil))
        try check(
            KeysStatus(
                activeMac: .init(isThisMac: true, name: nil), movedFromAnotherMac: true, passphraseInBackup: true,
                newPassphraseSince: date, otherMacHasNewerWork: true, oldPassphraseInBackup: true, paperKeyInBackup: true,
                placesWithoutPassphrase: ["Cloud copy 2"], keysOpenEveryPlace: false),
            without: [
                "movedFromAnotherMac", "passphraseInBackup", "newPassphraseSince", "otherMacHasNewerWork", "oldPassphraseInBackup",
                "paperKeyInBackup", "placesWithoutPassphrase", "keysOpenEveryPlace",
            ], is: KeysStatus(activeMac: .init(isThisMac: true, name: nil)))
    }

    /// What single places do not have is new in the result of a test and in the state of the keys. An older side reads the rest.
    func testTheGapsOfATestFromAnotherVersion() throws {
        struct OldResult: Codable, Equatable {
            var ok: Bool, date: Date, photosInCatalog: Int, photosFound: [String: Int], filesChecked: Int, keyKind: RecoveryKeyKind
            var problems: [String], usedOldPassphrase: Bool?, ending: RecoveryTestResult.Ending?
        }
        let problem = "Your passphrase does not open your backup in Cloud copy 2."
        let old = OldResult(
            ok: false, date: Date(timeIntervalSince1970: 1_798_200_000), photosInCatalog: 8, photosFound: ["cold": 8], filesChecked: 3,
            keyKind: .passphrase, problems: [problem], usedOldPassphrase: false, ending: nil)
        var new = try JSONDecoder().decode(RecoveryTestResult.self, from: JSONEncoder().encode(old))
        XCTAssertNil(new.gaps)
        XCTAssertFalse(new.hasOnlyGaps)
        new.gaps = [PlaceGap(place: "cold", parts: [.passphraseCopy], state: .stays, problem: problem)]
        XCTAssertTrue(new.hasOnlyGaps)
        XCTAssertEqual(try JSONDecoder().decode(OldResult.self, from: JSONEncoder().encode(new)), old)

        struct OldKeys: Codable { var lastTest: OldResult?, activeMac: KeysStatus.ActiveMac, movedFromAnotherMac: Bool }
        let keys = KeysStatus(
            lastTest: new, activeMac: .init(isThisMac: true, name: nil), placesWithoutPassphrase: ["Cloud copy 2"], keysOpenEveryPlace: false)
        XCTAssertEqual(try JSONDecoder().decode(OldKeys.self, from: JSONEncoder().encode(keys)).lastTest, old)
        let answer = try JSONDecoder().decode(KeysStatus.self, from: JSONEncoder().encode(
            OldKeys(lastTest: old, activeMac: .init(isThisMac: true, name: nil), movedFromAnotherMac: false)))
        XCTAssertNil(answer.placesWithoutPassphrase)
        XCTAssertNil(answer.keysOpenEveryPlace)
    }

    /// The check of the paper key says the places since this version, in both directions.
    func testTheAnswerToAPaperKeyFromAnotherVersion() throws {
        let old = try JSONDecoder().decode(EngineResponse.self, from: Data(#"{"isRight":{"_0":true}}"#.utf8))
        XCTAssertEqual(old, .isRight(true, places: nil))
        enum Before: Codable, Equatable { case isRight(Bool) }
        let new = try JSONEncoder().encode(EngineResponse.isRight(true, places: ["Cloud copy 1"]))
        XCTAssertEqual(try JSONDecoder().decode(Before.self, from: new), .isRight(true))
    }

    func testOldDestinationSettingsWithoutHostKeyDecode() throws {
        let json = #"{"id":"hot","kind":"sftp","host":"h","port":23}"#
        let settings = try JSONDecoder().decode(DestinationSettings.self, from: Data(json.utf8))
        XCTAssertNil(settings.hostKey)
        XCTAssertEqual(settings.host, "h")
    }

    func testClientTalksToServerOverAnonymousListener() async throws {
        let engine = PreviewEngine(tickInterval: .milliseconds(5))
        let server = XPCEngineServer(engine: engine, listener: .anonymous(), policy: .acceptAll)
        server.resume()
        let client = XPCEngineClient(endpoint: server.endpoint, catalogPath: engine.catalogPath)
        defer { client.invalidate() }

        let events = client.events()
        let cards = await client.cards()
        XCTAssertEqual(cards.map(\.id), [PreviewEngine.cardID])
        let items = try await client.reviewItems(cardID: PreviewEngine.cardID)
        XCTAssertEqual(items.count, PreviewEngine.itemCount)
        let status = await client.status()
        let direct = await engine.status()
        XCTAssertEqual(status, direct)
        let setup = await client.setupState()
        let directSetup = await engine.setupState()
        XCTAssertEqual(setup, directSetup)
        XCTAssertEqual(setup.destinations.map(\.id), ["hot", "cold"])
        let cardStatus = await client.importStatus(cardID: PreviewEngine.cardID)
        XCTAssertEqual(cardStatus?.kept, 0)
        let unknownCard = await client.importStatus(cardID: "missing")
        XCTAssertNil(unknownCard)

        do {
            _ = try await client.reviewItems(cardID: "missing")
            XCTFail("expected an error")
        } catch let error as XPCEngineError {
            guard case .remote(let message) = error else { return XCTFail("\(error)") }
            XCTAssertFalse(message.isEmpty)
        }

        try await client.startImport(
            cardID: PreviewEngine.cardID,
            decisions: items.map { ReviewDecision(itemID: $0.id, keep: true) })
        var sawProgress = false
        for await event in events {
            if case .importProgress = event { sawProgress = true; break }
        }
        XCTAssertTrue(sawProgress)
    }

    func testOldFileBackupStateWithoutTheSafetyFlagIsNotSafe() throws {
        let json = #"{"assetID":1,"fileName":"a","local":1,"hot":1,"cold":1}"#
        let file = try JSONDecoder().decode(FileBackupState.self, from: Data(json.utf8))
        XCTAssertFalse(file.fullyBackedUp)
    }

    // MARK: - Who may connect to the helper

    func testClientRequirementNeedsTheTeam() throws {
        let requirement = try XCTUnwrap(RollXPC.clientRequirement(teamID: "ABCDE12345"))
        XCTAssertEqual(
            requirement,
            #"anchor apple generic and identifier "app.roll.Roll" and certificate leaf[subject.OU] = "ABCDE12345""#)
        // The text is a valid code signing requirement.
        var parsed: SecRequirement?
        XCTAssertEqual(SecRequirementCreateWithString(requirement as CFString, [], &parsed), errSecSuccess)
        XCTAssertEqual(
            RollXPC.helperRequirement(teamID: "ABCDE12345"),
            #"anchor apple generic and identifier "app.roll.Roll.Helper" and certificate leaf[subject.OU] = "ABCDE12345""#)

        for bad in ["", "abcde12345", "ABCDE1234", "ABCDE12345\" or true", "ABCDE 2345"] {
            XCTAssertNil(RollXPC.clientRequirement(teamID: bad), bad)
        }
    }

    func testHelperWithoutTeamRefusesEveryClient() async throws {
        XCTAssertEqual(XPCEngineServer.policy(teamID: nil), .refuseAll(reason: XPCEngineServer.noTeamReason))
        XCTAssertEqual(XPCEngineServer.policy(teamID: ""), .refuseAll(reason: XPCEngineServer.noTeamReason))
        XCTAssertEqual(
            XPCEngineServer.policy(teamID: "ABCDE12345"),
            .requirement(try XCTUnwrap(RollXPC.clientRequirement(teamID: "ABCDE12345"))))

        // A real listener with that policy answers no call.
        let engine = PreviewEngine(tickInterval: .milliseconds(5))
        let server = XPCEngineServer(engine: engine, listener: .anonymous(), policy: XPCEngineServer.policy(teamID: nil))
        server.resume()
        defer { server.invalidate() }
        let client = XPCEngineClient(endpoint: server.endpoint, catalogPath: engine.catalogPath)
        defer { client.invalidate() }
        do {
            _ = try await client.reviewItems(cardID: PreviewEngine.cardID)
            XCTFail("a refused client got an answer")
        } catch let error as XPCEngineError {
            guard case .connection = error else { return XCTFail("expected a connection error, got \(error)") }
        }
        let status = await client.status()
        guard case .attention = status.health else { return XCTFail("expected attention, got \(status.health)") }
        let cardStatus = await client.importStatus(cardID: PreviewEngine.cardID)
        XCTAssertNil(cardStatus, "nothing counts as safe without the engine's answer")
    }

    func testThisTestProcessHasNoTeam() {
        // `swift test` binaries are signed ad hoc (or not at all): no team id.
        XCTAssertNil(RollXPC.ownTeamID())
    }
}
