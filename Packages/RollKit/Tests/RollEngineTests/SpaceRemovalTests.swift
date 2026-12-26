import Foundation
import GRDB
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import Synchronization
import XCTest

/// The space rule (A3): one test for each line that shows that the file stays. The first test shows that the original goes
/// when every line holds, so each of the others proves its own line.
final class SpaceRemovalTests: XCTestCase {
    /// Asks for the removal of the photo and expects that it stays for this reason.
    private func assertStays(
        _ library: SpaceLibrary, _ wanted: StayReason, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let engine = try XCTUnwrap(library.mac.engine)
        let path = try library.mac.asset("A.JPG").localPath
        let reason = await engine.removeOriginal(assetID: try library.mac.id("A.JPG"))
        XCTAssertEqual(reason, wanted, file: file, line: line)
        try library.assertStays(at: path, file: file, line: line)
        XCTAssertEqual(try engine.catalog.leavingOriginals().count, 0, file: file, line: line)
    }

    func testAnOriginalGoesWhenEverythingIsRight() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open()
        let path = try library.path()
        let reason = await engine.removeOriginal(assetID: try library.mac.id("A.JPG"))
        XCTAssertNil(reason)
        try library.assertGone(from: path)
        XCTAssertEqual(try engine.catalog.leavingOriginals().count, 0)
        let folder = URL(fileURLWithPath: path).deletingLastPathComponent()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [], "nothing is left over")
        XCTAssertEqual(library.clouds.all.flatMap(\.deletes), [])
    }

    // MARK: - The library

    func testKeepAllOriginals() async throws {
        let library = try await SpaceLibrary(self)
        try await library.open(limit: nil)
        try await assertStays(library, .noNeed)
    }

    func testTheOriginalsFitIntoTheLimit() async throws {
        let library = try await SpaceLibrary(self)
        try await library.open(limit: Int64(library.bytes["A.JPG"]!.count))
        try await assertStays(library, .noNeed)
    }

    func testOnePlaceIsNotEnough() async throws {
        let library = try await SpaceLibrary(self)
        try await library.open()
        try await library.mac.engine?.changeConfig { $0.destinations.removeAll { $0.id == "cold" } }
        try await assertStays(library, .blocked(.needsTwoPlaces))
    }

    /// Two cold archives: the original could come back only after hours.
    func testNoPlaceThatAnswersAtOnce() async throws {
        let library = try await SpaceLibrary(self)
        try await library.open()
        try await library.mac.engine?.changeConfig {
            for index in $0.destinations.indices {
                $0.destinations[index].kind = .s3
                $0.destinations[index].storageClass = "DEEP_ARCHIVE"
            }
        }
        try await assertStays(library, .blocked(.needsReadablePlace))
    }

    func testNoRecoveryTest() async throws {
        let library = try await SpaceLibrary(self)
        try await library.open()
        await library.mac.engine?.changeLibraryState { $0.lastTest = nil }
        try await assertStays(library, .blocked(.recoveryTest(.neverTested)))
    }

    func testTheLastRecoveryTestFailed() async throws {
        let library = try await SpaceLibrary(self)
        try await library.open()
        await library.mac.engine?.changeLibraryState { $0.lastTest?.ok = false }
        try await assertStays(library, .blocked(.recoveryTest(.lastTestFailed)))
        // The good test before one that stopped does not count either.
        await library.mac.engine?.changeLibraryState { $0.lastTest?.ending = .stopped }
        try await assertStays(library, .blocked(.recoveryTest(.lastTestStopped)))
        // A test of a version that did not save what it was made with.
        await library.mac.engine?.changeLibraryState { $0.lastTestSetup = nil }
        try await assertStays(library, .blocked(.recoveryTest(.lastTestStopped)))
    }

    func testTheRecoveryTestWasMadeWithOtherKeys() async throws {
        let library = try await SpaceLibrary(self)
        try await library.open()
        await library.mac.engine?.changeLibraryState { $0.lastTestRecipient = "age1other" }
        try await assertStays(library, .blocked(.recoveryTest(.neverTested)))
    }

    func testAnotherMacIsTheActiveOne() async throws {
        let library = try await SpaceLibrary(self)
        try await library.open()
        await library.mac.engine?.changeLibraryState {
            $0.active = LibraryState.Active(number: 99, suffix: "zzzz", macID: "another", macName: "Other Mac")
        }
        try await assertStays(library, .blocked(.notActiveMac))
    }

    /// The other Mac took over a moment ago: only the clouds know it.
    func testAnotherMacTookOverWhileThisOneWasClosed() async throws {
        let library = try await SpaceLibrary(self)
        let other = try TestMac(self, clouds: library.clouds, name: "Other Mac", clock: library.mac.clock)
        try await other.open()
        try await other.recover(.passphrase(SpaceLibrary.passphrase))
        try await other.settle()
        await other.quit()
        try await library.open()
        try await assertStays(library, .blocked(.notActiveMac))
    }

    func testTheCatalogCameFromAnotherMac() async throws {
        let library = try await SpaceLibrary(self)
        library.mac.hardware = "new hardware"
        try await library.open()
        try await assertStays(library, .blocked(.notActiveMac))
    }

    func testARecoveryRuns() async throws {
        let library = try await SpaceLibrary(self, names: ["A.JPG", "B.JPG"])
        let engine = try await library.open()
        try engine.catalog.saveRecoveryItem(RecoveryItem(assetID: library.mac.id("B.JPG"), state: .fill))
        try await assertStays(library, .blocked(.recovering))
    }

    func testTheUserPausedTheUploads() async throws {
        let library = try await SpaceLibrary(self)
        try await library.open()
        try await library.mac.engine?.changeConfig { $0.uploadsPaused = true }
        try await assertStays(library, .blocked(.uploadsPaused))
    }

    /// Without the key nothing that left could come back.
    func testTheKeyCannotBeRead() async throws {
        let library = try await SpaceLibrary(self)
        try await library.open()
        try library.mac.vault.delete(account: KeyVault.dailyIdentityAccount)
        try await assertStays(library, .blocked(.keysNotReadable))
    }

    /// The new photos could need the room, and the same photo can be on this card.
    func testAnImportRuns() async throws {
        let library = try await SpaceLibrary(self)
        let gate = CopyGate(holdCopy: 1)
        let engine = try await library.open(change: { $0.copySinkFactory = gate.factory })
        // The second picture: the first one is the same as A.JPG.
        let files = try TestPictures.files(["A.JPG", "B.JPG"], in: library.mac.root.appendingPathComponent("New"))
        _ = try await engine.startFileImport(urls: [files[1]])
        try await library.mac.wait("the import") { gate.isHolding }
        try await assertStays(library, .blocked(.importing))
        gate.release()
        await engine.waitForImport()
    }

    // MARK: - The places, now

    func testAPlaceDoesNotAnswer() async throws {
        for down in ["hot", "cold"] {
            let library = try await SpaceLibrary(self)
            try await library.open()
            library.clouds[down].isDown = true
            try await assertStays(library, .notConfirmed(place: DestinationSettings.placeName(id: down, kind: nil)))
            // It is not a photo that the place lacks: nothing is uploaded again.
            XCTAssertFalse(try library.mac.engine!.catalog.allJobs().contains { $0.status == .retired })
        }
    }

    func testAPlaceSaysNo() async throws {
        for role in [ObjectRole.original, .sidecar] {
            for id in ["hot", "cold"] {
                for damaged in [true, false] {
                    let library = try await SpaceLibrary(self)
                    let engine = try await library.open()
                    let asset = try library.mac.asset("A.JPG")
                    let key = role == .original ? RemoteKeys.original(asset) : RemoteKeys.sidecar(asset)
                    if damaged { try library.clouds[id].damage(key) } else { try library.clouds[id].remove(key) }
                    try await assertStays(library, .missing(place: DestinationSettings.placeName(id: id, kind: nil)))
                    // The photo goes there again, from the original that stayed.
                    await engine.start()
                    try await library.mac.settle()
                    try library.assertInBothPlaces()
                    try library.assertStays()
                }
            }
        }
    }

    /// The Mac slept between the answers and the removal, for example. They do not count any more.
    func testTheAnswersAreTooOld() async throws {
        let library = try await SpaceLibrary(self)
        try await library.open(change: { $0.answersCount = { _ in .zero } })
        try await assertStays(library, .answersTooOld)
    }

    /// A folder that is not there answers "no" to every question. It is no answer.
    func testThePlaceIsGoneAltogether() async throws {
        let library = try await SpaceLibrary(self)
        try await library.open()
        let folder = library.clouds.cold.folder
        try FileManager.default.moveItem(at: folder, to: folder.appendingPathExtension("away"))
        let reason = await library.mac.engine?.removeOriginal(assetID: try library.mac.id("A.JPG"))
        XCTAssertEqual(reason, .notConfirmed(place: DestinationSettings.placeName(id: "cold", kind: nil)))
        try library.assertStays()
        XCTAssertFalse(try library.mac.engine!.catalog.allJobs().contains { $0.status == .retired })
    }

    /// A drive that nobody looked at in this visit has every file by the catalog. It is no answer.
    func testADriveThatWasNotLookedAtYet() async throws {
        for id in ["hot", "cold"] {
            let library = try await SpaceLibrary(self)
            library.mac.wrap = { $0.id == id ? NewlyConnectedDrive(inner: $0) : $0 }
            let engine = try await library.open()
            let places = await engine.confirmedIDs
            XCTAssertFalse(places.contains(id))
            try await assertStays(library, .notConfirmed(place: DestinationSettings.placeName(id: id, kind: nil)))
        }
    }

    /// The settings change while the places are asked: the answers were given for another place.
    func testAPlaceIsReplacedMeanwhile() async throws {
        let library = try await SpaceLibrary(self)
        let box = Mutex<Engine?>(nil)
        let changed = library.clouds.root.appendingPathComponent("elsewhere").path
        try await library.open(change: { hooks in
            hooks.removalStep = { step in
                guard step == .placesConfirmed, let engine = box.withLock({ $0 }) else { return }
                try engine.assumeIsolated { engine in
                    try engine.changeConfig { $0.destinations[0].path = changed }
                }
            }
        })
        box.withLock { $0 = library.mac.engine }
        try await assertStays(library, .placesChanged)
        box.withLock { $0 = nil }
    }

    // MARK: - The file on this Mac

    func testADamagedOriginalIsReportedAndStays() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open()
        let path = try library.path()
        var bytes = library.bytes["A.JPG"]!
        bytes[bytes.count / 2] ^= 1
        try bytes.write(to: URL(fileURLWithPath: path))
        let reason = await engine.removeOriginal(assetID: try library.mac.id("A.JPG"))
        XCTAssertEqual(reason, .damaged)
        XCTAssertEqual(try library.path(), path)
        XCTAssertEqual(FileManager.default.contents(atPath: path), bytes, "the damaged file is not touched")
        let status = await engine.spaceStatus()
        XCTAssertEqual(status.damagedOriginals, ["A.JPG"])
    }

    /// Another file takes the name after the hash was read: that file is not the one that goes.
    func testAnotherFileTookThePlace() async throws {
        for step in [RemovalStep.fileChecked, .copyChecked, .placesConfirmed] {
            let library = try await SpaceLibrary(self)
            let path = Mutex("")
            let other = Data("another picture of the user".utf8)
            try await library.open(change: {
                $0.removalStep = { now in
                    guard now == step else { return }
                    try other.write(to: URL(fileURLWithPath: path.withLock { $0 }), options: .atomic)
                }
            })
            path.withLock { $0 = (try? library.path()) ?? "" }
            let reason = await library.mac.engine?.removeOriginal(assetID: try library.mac.id("A.JPG"))
            XCTAssertEqual(reason, .fileChanged)
            XCTAssertEqual(FileManager.default.contents(atPath: path.withLock { $0 }), other)
            XCTAssertNotNil(try library.mac.asset("A.JPG").localPath)
        }
    }

    /// The same, in the shortest moment there is: after the catalog changed.
    func testAnotherFileTookThePlaceAtTheLastMoment() async throws {
        let library = try await SpaceLibrary(self)
        let path = Mutex("")
        let other = Data("another picture of the user".utf8)
        let engine = try await library.open(change: {
            $0.removalStep = { now in
                guard now == .catalogChanged else { return }
                try other.write(to: URL(fileURLWithPath: path.withLock { $0 }), options: .atomic)
            }
        })
        path.withLock { $0 = (try? library.path()) ?? "" }
        let reason = await engine.removeOriginal(assetID: try library.mac.id("A.JPG"))
        XCTAssertEqual(reason, .fileChanged)
        XCTAssertEqual(FileManager.default.contents(atPath: path.withLock { $0 }), other)
        // The original was replaced by somebody else, and both clouds have it: the photo comes back from there.
        await engine.settleLeavingOriginals()
        XCTAssertEqual(try engine.catalog.leavingOriginals().count, 0)
        let url = try await engine.originalURL(assetID: try library.mac.id("A.JPG"))
        XCTAssertEqual(try Data(contentsOf: url), library.bytes["A.JPG"])
        XCTAssertEqual(FileManager.default.contents(atPath: path.withLock { $0 }), other, "the other file is not replaced")
    }

    /// Somebody writes into the same file: same inode, same size, other bytes.
    func testTheFileWasWrittenToMeanwhile() async throws {
        let library = try await SpaceLibrary(self)
        let path = Mutex("")
        try await library.open(change: {
            $0.removalStep = { now in
                guard now == .placesConfirmed else { return }
                let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path.withLock { $0 }))
                try handle.seek(toOffset: 100)
                try handle.write(contentsOf: Data("changed".utf8))
                try handle.close()
            }
        })
        path.withLock { $0 = (try? library.path()) ?? "" }
        let reason = await library.mac.engine?.removeOriginal(assetID: try library.mac.id("A.JPG"))
        XCTAssertEqual(reason, .fileChanged)
        XCTAssertTrue(FileManager.default.fileExists(atPath: path.withLock { $0 }))
        XCTAssertNotNil(try library.mac.asset("A.JPG").localPath)
    }

    func testNoLinkIsFollowed() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open()
        let files = FileManager.default
        let path = URL(fileURLWithPath: try library.path())
        let outside = library.mac.root.appendingPathComponent("Outside", isDirectory: true)
        try files.createDirectory(at: outside, withIntermediateDirectories: true)

        // The file is a link to the original.
        let moved = outside.appendingPathComponent("A.JPG")
        try files.moveItem(at: path, to: moved)
        try files.createSymbolicLink(at: path, withDestinationURL: moved)
        var reason = await engine.removeOriginal(assetID: try library.mac.id("A.JPG"))
        XCTAssertEqual(reason, .fileChanged)
        XCTAssertEqual(files.contents(atPath: moved.path), library.bytes["A.JPG"])

        // Its folder is a link.
        try files.removeItem(at: path)
        try files.moveItem(at: moved, to: path)
        let folder = path.deletingLastPathComponent(), elsewhere = outside.appendingPathComponent("month", isDirectory: true)
        try files.moveItem(at: folder, to: elsewhere)
        try files.createSymbolicLink(at: folder, withDestinationURL: elsewhere)
        reason = await engine.removeOriginal(assetID: try library.mac.id("A.JPG"))
        XCTAssertEqual(reason, .fileChanged)
        XCTAssertEqual(files.contents(atPath: elsewhere.appendingPathComponent("A.JPG").path), library.bytes["A.JPG"])
        try library.assertStays()
    }

    func testOnlyAFileInTheLibraryFolder() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open()
        let outside = library.mac.root.appendingPathComponent("A.JPG")
        try FileManager.default.moveItem(atPath: try library.path(), toPath: outside.path)
        for path in [outside.path, library.mac.library.path + "/../A.JPG", library.mac.library.path + "/./2025"] {
            try library.change("UPDATE asset SET localPath = ?", [path])
            let reason = await engine.removeOriginal(assetID: try library.mac.id("A.JPG"))
            XCTAssertEqual(reason, .fileChanged, path)
        }
        XCTAssertEqual(FileManager.default.contents(atPath: outside.path), library.bytes["A.JPG"])
        // A folder is no original.
        try library.change("UPDATE asset SET localPath = ?", [library.mac.library.path + "/2025"])
        let reason = await engine.removeOriginal(assetID: try library.mac.id("A.JPG"))
        XCTAssertEqual(reason, .fileChanged)
        XCTAssertTrue(FileManager.default.fileExists(atPath: library.mac.library.path + "/2025"))
    }

    // MARK: - The small copy

    func testNoSmallCopy() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open()
        let copy = engine.localCopies.url(try library.mac.asset("A.JPG"))
        let right = try Data(contentsOf: copy)
        // It belongs to other content.
        try Data(StandInCopies.text("0000").utf8).write(to: copy)
        try await assertStays(library, .noCopy)
        // Its file is gone.
        try FileManager.default.removeItem(at: copy)
        try await assertStays(library, .noCopy)
        // It was never made, or cannot be made. The file that is there does not change that.
        try right.write(to: copy)
        for change in ["UPDATE localCopy SET state = 'impossible'", "UPDATE localCopy SET state = 'failed'", "DELETE FROM localCopy"] {
            try library.change(change)
            try await assertStays(library, .noCopy)
        }
    }

    // MARK: - The photo

    func testItsCardIsNotCleanYet() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open()
        let id = try library.mac.id("A.JPG"), now = library.mac.clock.now()
        try library.change("UPDATE asset SET importedAt = ?", [now.addingTimeInterval(-6.9 * 86_400)])
        let card = try engine.catalog.upsertCardFile(CardFile(
            cameraSerial: "S", quickKey: "K", relativePath: "DCIM/A.JPG", assetID: id, firstSeenAt: now.addingTimeInterval(-8 * 86_400)))
        try await assertStays(library, .onItsCard)
        // Album deleted the file from the card.
        try engine.catalog.noteCleaned(cardFileIDs: [XCTUnwrap(card.id)], at: now)
        XCTAssertNil(try engine.catalog.reasonToStay(assetID: id, placeIDs: ["hot", "cold"], now: now))
        // The card has it again: seen by the scan of the next insert.
        _ = try engine.catalog.upsertCardFile(CardFile(cameraSerial: "S", quickKey: "K", relativePath: "DCIM/A.JPG", assetID: id))
        try await assertStays(library, .onItsCard)
        // A week after the import the card is not waited for any more.
        try library.change("UPDATE asset SET importedAt = ?", [now.addingTimeInterval(-7.1 * 86_400)])
        XCTAssertNil(try engine.catalog.reasonToStay(assetID: id, placeIDs: ["hot", "cold"], now: now))
    }

    func testThePhotoWaitsForSomethingOrIsHeld() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open()
        let id = try library.mac.id("A.JPG"), now = library.mac.clock.now()
        for (change, undo, reason) in [
            ("UPDATE asset SET deletedAt = importedAt", "UPDATE asset SET deletedAt = NULL", StayReason.deleted),
            ("UPDATE asset SET pinned = 1", "UPDATE asset SET pinned = 0", .held),
            ("UPDATE asset SET aiHeld = 1", "UPDATE asset SET aiHeld = 0", .held),
            ("UPDATE asset SET localVerified = 0", "UPDATE asset SET localVerified = 1", .notHere),
            ("UPDATE uploadJob SET status = 'pending' WHERE role = 'editing' AND destinationID = 'hot'",
             "UPDATE uploadJob SET status = 'verified' WHERE role = 'editing'", .uploading),
            ("UPDATE uploadJob SET status = 'uploading' WHERE role = 'original' AND destinationID = 'hot'",
             "UPDATE uploadJob SET status = 'verified' WHERE role = 'original'", .uploading),
            ("UPDATE uploadJob SET status = 'failed' WHERE role = 'sidecar' AND destinationID = 'cold'",
             "UPDATE uploadJob SET status = 'verified' WHERE role = 'sidecar'", .uploading),
            ("UPDATE uploadJob SET status = 'unchecked' WHERE role = 'original' AND destinationID = 'cold'",
             "UPDATE uploadJob SET status = 'verified' WHERE role = 'original'", .uploading),
            ("UPDATE uploadJob SET status = 'retired' WHERE role = 'sidecar' AND destinationID = 'cold'",
             "UPDATE uploadJob SET status = 'verified' WHERE role = 'sidecar'", .notInBothPlaces),
            ("UPDATE uploadJob SET status = 'retired' WHERE role = 'original' AND destinationID = 'hot'",
             "UPDATE uploadJob SET status = 'verified' WHERE role = 'original'", .notInBothPlaces),
        ] {
            try library.change(change)
            try await assertStays(library, reason)
            try library.change(undo)
        }
        for state in [RecoveryItem.State.fill, .check, .waiting] {
            XCTAssertNil(try engine.catalog.reasonToStay(assetID: id, placeIDs: ["hot", "cold"], now: now))
            try engine.catalog.saveRecoveryItem(RecoveryItem(assetID: id, state: state))
            XCTAssertEqual(try engine.catalog.reasonToStay(assetID: id, placeIDs: ["hot", "cold"], now: now), .recovering)
            try library.change("DELETE FROM recoveryItem")
        }
    }

    func testAPhotoInUse() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open()
        let id = try library.mac.id("A.JPG")
        // Looked at, edited, exported, opened in the Finder folder.
        let uses: [(String, () async throws -> Void)] = [
            ("opened", { await engine.noteUse(assetIDs: [id]) }),
            ("shown in the edit panel", { _ = try await engine.editSourceURL(assetID: id) }),
            ("edited", { var recipe = EditRecipe(); recipe.light.exposure = 0.5; try await engine.saveEdit(assetID: id, recipe: recipe) }),
            ("exported", { _ = try await engine.originalURL(assetID: id) }),
            ("opened in the Finder", { _ = try await engine.finderOriginal(assetID: id) }),
        ]
        for (name, use) in uses {
            library.mac.clock.advance(days: 1)
            XCTAssertNil(
                try engine.catalog.reasonToStay(assetID: id, placeIDs: ["hot", "cold"], now: library.mac.clock.now()), name)
            try await use()
            try await assertStays(library, .inUse)
        }
        // Just imported.
        library.mac.clock.advance(days: 1)
        try library.change("UPDATE asset SET importedAt = ?", [library.mac.clock.now()])
        try await assertStays(library, .inUse)
    }

    /// An export that takes longer than any time limit.
    func testAnOriginalThatIsHeldByAnExport() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open()
        let id = try library.mac.id("A.JPG")
        let clock = library.mac.clock
        let reason = try await engine.withOriginal(assetID: id) { _ in
            clock.advance(days: 1)
            return await engine.removeOriginal(assetID: id)
        }
        XCTAssertEqual(reason, .inUse)
        try library.assertStays()
        let after = await engine.removeOriginal(assetID: id)
        XCTAssertNil(after)
    }

    /// Everything is asked again after the places answered: what the user does meanwhile counts.
    func testTheUserComesInBetween() async throws {
        let changes: [(String, StayReason)] = [
            ("UPDATE asset SET pinned = 1", .held),
            ("UPDATE asset SET deletedAt = importedAt", .deleted),
            ("UPDATE uploadJob SET status = 'pending' WHERE destinationID = 'hot'", .uploading),
            ("DELETE FROM localCopy", .noCopy),
        ]
        for (sql, wanted) in changes {
            let library = try await SpaceLibrary(self)
            let box = Mutex<Catalog?>(nil)
            let engine = try await library.open(change: {
                $0.removalStep = { step in
                    guard step == .placesConfirmed else { return }
                    try box.withLock { $0 }?.database.write { try $0.execute(sql: sql) }
                }
            })
            box.withLock { $0 = engine.catalog }
            try await assertStays(library, wanted)
        }
    }

    // MARK: - A stop at any moment

    struct Stop: Error {}

    /// Album stops between each two steps. The catalog never says that an original is here that is not, and nothing is lost.
    func testAStopBetweenEachTwoSteps() async throws {
        for step in RemovalStep.allCases {
            let library = try await SpaceLibrary(self)
            let engine = try await library.open(change: { $0.removalStep = { if $0 == step { throw Stop() } } })
            let path = try library.path()
            _ = await engine.removeOriginal(assetID: try library.mac.id("A.JPG"))

            // As the crash left it.
            if let known = try library.mac.asset("A.JPG").localPath {
                XCTAssertEqual(FileManager.default.contents(atPath: known), library.bytes["A.JPG"], "\(step)")
            }
            try library.assertInBothPlaces()

            // The next start.
            let next = try await library.open(limit: nil)
            await next.settleLeavingOriginals()
            XCTAssertEqual(try next.catalog.leavingOriginals().count, 0, "\(step)")
            switch step {
            case .fileChecked, .copyChecked, .placesConfirmed, .catalogChanged, .renamed:
                try library.assertStays(at: path)
            case .fileRemoved, .finished:
                try library.assertGone(from: path)
            }
            let folder = URL(fileURLWithPath: path).deletingLastPathComponent()
            XCTAssertLessThanOrEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).count, 1, "\(step)")
            // The photo opens in every case, byte for byte.
            let url = try await next.originalURL(assetID: try library.mac.id("A.JPG"))
            XCTAssertEqual(try Data(contentsOf: url), library.bytes["A.JPG"], "\(step)")
            XCTAssertEqual(url.path, path, "\(step)")
        }
    }

    /// The disk refuses the removal: the photo has its original again at once.
    func testTheFileCannotBeRemoved() async throws {
        let library = try await SpaceLibrary(self)
        let engine = try await library.open()
        let path = try library.path()
        let folder = URL(fileURLWithPath: path).deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: folder)
        let reason = await engine.removeOriginal(assetID: try library.mac.id("A.JPG"))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
        XCTAssertEqual(reason, .refused)
        try library.assertStays(at: path)
        XCTAssertEqual(try engine.catalog.leavingOriginals().count, 0)
    }
}
