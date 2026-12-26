import AVFoundation
import Foundation
import GRDB
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
import RollShare
@testable import RollSync
import Synchronization
import XCTest

/// The complete run: all parts of Album one after the other on one library, with real pictures, real small copies, the age
/// CLI and a browser. Each run makes its own folders, keys, places and card.
///
/// Runs only with `ROLL_E2E=1`; `scripts/e2e.sh` builds, starts both runs and shows their lines. What a step compares comes
/// from outside of the app: the SHA-256 of every original is taken before Album sees it, the objects of the places are read
/// from their folders, and they are opened with the paper key.
final class E2ETests: XCTestCase {
    private let failures = RunSteps.Failures()

    override func record(_ issue: XCTIssue) {
        if failures.take(issue) { super.record(issue) }
    }

    /// One library during a run.
    private final class Story {
        let clouds: TestClouds
        /// The Mac that has the library first.
        let old: TestMac
        let passphrase: String
        let paperKey: String
        /// The files as they were before Album saw them, and their SHA-256 by name.
        let reference: URL
        private(set) var originals: [String: String]
        /// Deleted for good. Only the place with a delete lock still has them.
        let purged: Set<String>
        let places: PlaceRecord
        /// Everything in the last catalog copy of the old Mac that a user would miss.
        var content: [String: [String]] = [:]

        /// More files that Album gets now.
        func add(_ files: [URL]) throws {
            for file in files { originals[file.lastPathComponent] = try sha256Hex(of: file) }
        }

        /// The names of all originals that must exist, on a Mac or in both places.
        var names: Set<String> { Set(originals.keys).subtracting(purged) }

        func originals(_ names: Set<String>) -> [String: String] { originals.filter { names.contains($0.key) } }

        init(
            clouds: TestClouds, old: TestMac, passphrase: String, paperKey: String, reference: URL, originals: [String: String],
            purged: Set<String>
        ) throws {
            (self.clouds, self.old, self.passphrase, self.paperKey) = (clouds, old, passphrase, paperKey)
            (self.reference, self.originals, self.purged) = (reference, originals, purged)
            places = try PlaceRecord(clouds)
        }
    }

    // MARK: - The two runs

    /// From an empty Mac and a camera card to a stopped link and a restore without the app.
    func testANewLibrary() async throws {
        let steps = try prepare("new library")
        let clouds = try TestClouds(self)
        let old = try TestMac(self, clouds: clouds, name: "Old Mac")
        let passphrase = "end to end passphrase"
        var recipe = EditRecipe()
        recipe.light.exposure = 0.7
        var made: Story?

        try await steps.step("Import from the card") {
            let story = try await importCard(old, clouds, passphrase: passphrase)
            made = story
            return "\(story.originals.count) files in both places, encrypted; the card is clean"
        }
        let story = try XCTUnwrap(made)
        try await steps.step("Edit, collect, delete") {
            try await use(story, recipe: recipe)
            return "1 edit, 2 collections, 1 favourite, 1 in Recently Deleted, 1 deleted for good"
        }
        try await testRecovery(story, steps)
        let new = try await recover(story, with: .passphrase(passphrase), steps)
        try await steps.step("The old Mac is not active any more") {
            await new.quit()
            let tries = try await expectOldMacIsInactive(story)
            return "\(tries) changes refused, nothing new in the places"
        }
        try await limit(story, new, comesBack: "P1000001.RW2", stay: ["P1000006.JPG", "P1000007.JPG"], waits: 0.2, steps)
        try await steps.step("A link in a browser, then its end") {
            try await share(story, new, collection: "Rome", recipes: ["P1000001.RW2": recipe])
        }
        try await restoreWithoutTheApp(story, new, steps)
        try await lastLook(story, new, steps)
        steps.done()
    }

    /// From a library that Album 2 made, through its update.
    func testALibraryOfAlbum2() async throws {
        let steps = try prepare("Album 2 library")
        let library = try OldLibrary(self)
        let reference = OldLibrary.source.appendingPathComponent("Library", isDirectory: true)
        var originals = try Self.hashes(under: reference)
        let purged = "P1014.JPG"
        originals[purged] = try library.asset(purged).contentHash
        let story = try Story(
            clouds: library.clouds, old: library.mac, passphrase: library.keys.passphrase, paperKey: library.keys.recovery,
            reference: reference, originals: originals, purged: [purged])

        try await steps.step("Update from Album 2") {
            let objects = story.places.count, new = try await update(story)
            return "\(story.names.count) originals and \(objects) old objects are the same; \(new) new objects"
        }
        try await steps.step("Import after the update") {
            // The pictures of the old library have 2 KB each. These have a real size, so that the limit is about real files.
            let files = try Self.photos((1...5).map { "P200\($0).JPG" }, in: story.clouds.root.appendingPathComponent("new photos"))
            try story.add(files)
            try await story.old.add(files)
            try await waitForSmallCopies(story.old)
            let engine = try XCTUnwrap(story.old.engine)
            try await engine.backUpLibraryDataNow()
            try await story.old.settle()
            try assertInBothPlaces(story.names, story, engine.catalog)
            story.content = try LibraryContent.of(engine.catalog)
            try story.places.check()
            return "\(files.count) photos in both places, encrypted"
        }
        try await testRecovery(story, steps)
        await story.old.quit()
        let new = try await recover(story, with: .paperKey(library.keys.recovery), steps)
        try await limit(story, new, comesBack: "P2001.JPG", stay: ["P2003.JPG", "P1017.JPG"], waits: 0.2, steps)
        try await restoreWithoutTheApp(story, new, steps)
        try await lastLook(story, new, steps)
        steps.done()
    }

    // MARK: - The steps

    private func importCard(_ mac: TestMac, _ clouds: TestClouds, passphrase: String) async throws -> Story {
        // The card has a RAW photo and two clips; six photos more, so that some can leave this Mac later and some stay.
        let card = try RunCard.mount(), folder = card.appendingPathComponent("DCIM/100_PANA", isDirectory: true)
        addTeardownBlock { RunCard.remove() }
        try Self.photos((4...9).map { "P100000\($0).JPG" }, in: folder)
        for name in RunCard.everything(under: card) where URL(fileURLWithPath: name).lastPathComponent.hasPrefix("._") {
            try FileManager.default.removeItem(at: card.appendingPathComponent(name))
        }
        let reference = clouds.root.appendingPathComponent("reference", isDirectory: true)
        try FileManager.default.copyItem(at: folder, to: reference)
        let originals = try Self.hashes(under: reference)
        XCTAssertEqual(originals.count, 9)
        XCTAssertEqual(try Self.hashes(under: folder), originals)

        let engine = try await open(mac)
        let kit = try await engine.setupKeys(passphrase: passphrase)
        try await engine.confirmRecoveryKey(recoveryRecipient: kit.recoveryRecipient)
        await engine.handleMountedForTesting(MountedVolume.describe(card))
        let cards = await engine.cards()
        let summary = try XCTUnwrap(cards.first { $0.volumeName == "LUMIX" }, "the test card was not recognised")
        XCTAssertEqual(summary.cameraModel, "DC-S5M2X")
        XCTAssertEqual(summary.newCount, originals.count)

        let albums = ["P1000001.RW2": "Rome", "P1000004.JPG": "Rome", "P1000005.JPG": "Rome", "P1000002.MP4": "Clips"]
        let items = try await engine.reviewItems(cardID: summary.id)
        try await engine.startImport(cardID: summary.id, decisions: items.map {
            ReviewDecision(itemID: $0.id, keep: true, collections: albums[$0.fileName].map { [$0] } ?? [])
        })
        await engine.waitForImport()
        try await mac.wait("every file in both places", timeout: 300) {
            await engine.importStatus(cardID: summary.id)?.fullyBackedUp == originals.count
        }
        try await waitForSmallCopies(mac)
        let story = try Story(
            clouds: clouds, old: mac, passphrase: passphrase, paperKey: kit.recoveryIdentityBech32, reference: reference,
            originals: originals, purged: ["P1000009.JPG"])
        try assertInBothPlaces(Set(originals.keys), story, engine.catalog)
        assertIdentical(try Self.originals(on: mac), originals)

        // The card: the nine files go, and nothing else changes on it, on the Mac or in the places.
        let before = RunCard.everything(under: card)
        let result = try await engine.cleanCard(cardID: summary.id, includeOlderBackedUp: true)
        XCTAssertEqual(result, CleanResult(deleted: originals.count, refused: 0, skippedNotKept: 0))
        XCTAssertEqual(RunCard.everything(under: card), before.subtracting(originals.keys.map { "DCIM/100_PANA/\($0)" }))
        assertIdentical(try Self.originals(on: mac), originals)
        try await engine.ejectCard(cardID: summary.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        try await mac.settle()
        try story.places.check()
        return story
    }

    private func use(_ story: Story, recipe: EditRecipe) async throws {
        let mac = story.old, engine = try XCTUnwrap(mac.engine)
        try await engine.saveEdit(assetID: mac.id("P1000001.RW2"), recipe: recipe)
        try await engine.setFavourite(assetIDs: [mac.id("P1000004.JPG")], isFavourite: true)
        try await engine.deleteAssets(ids: [mac.id("P1000008.JPG"), mac.id("P1000009.JPG")])
        let gone = try mac.asset("P1000009.JPG")
        let result = try await engine.purgeDeleted(ids: [XCTUnwrap(gone.id)])
        XCTAssertEqual([result.purged, result.failed], [1, 0], result.message ?? "")
        // The place with a delete lock keeps its objects. The other one waits for a catalog copy that knows the purge.
        let objects = [RemoteKeys.original(gone), RemoteKeys.sidecar(gone), RemoteKeys.editing(gone)]
        try await mac.wait("the end of the deleted photo in place 1") {
            Set(objects).isDisjoint(with: story.clouds.hot.names())
        }
        story.places.expectRemoval(of: objects.map { "hot \($0)" })
        try await engine.backUpLibraryDataNow()
        try await mac.settle()
        XCTAssertEqual(Set(story.clouds.hot.deletes), Set(objects))
        XCTAssertEqual(story.clouds.cold.deletes, [])
        story.content = try LibraryContent.of(engine.catalog)
        XCTAssertEqual(story.content["edits"]?.count, 1)
        XCTAssertEqual(story.content["collections"]?.count, 4)
        try story.places.check()
    }

    private func update(_ story: Story) async throws -> Int {
        let mac = story.old, settings = try Data(contentsOf: mac.config.configURL)
        let queue = try DatabaseQueue(path: mac.config.catalogURL.path)
        story.content = try LibraryContent.of(queue)
        try queue.close()
        for table in ["photos", "edits", "collections", "people", "faces"] { XCTAssertEqual(story.content[table]?.isEmpty, false, table) }

        let engine = try await open(mac)
        try await mac.settle()
        try await mac.wait("the new key object in both places") {
            story.clouds.all.allSatisfy { !$0.names(KeyObjects.paperPrefix).isEmpty }
        }
        try await waitForSmallCopies(mac)
        try await engine.backUpLibraryDataNow()
        try await mac.settle()
        assertSame(try LibraryContent.of(engine.catalog), story.content)
        assertIdentical(try Self.originals(on: mac), story.originals(story.names))
        XCTAssertEqual(try Data(contentsOf: mac.config.configURL), settings)
        let safety = mac.appSupport.appendingPathComponent("\(SafetyCopies.prefix)\(Catalog.schemaVersion).sqlite")
        XCTAssertTrue(FileManager.default.fileExists(atPath: safety.path), "no copy of the catalog from before the update")
        XCTAssertEqual(story.clouds.hot.deletes + story.clouds.cold.deletes, [])
        try assertInBothPlaces(story.names, story, engine.catalog)
        return try story.places.check()
    }

    private func testRecovery(_ story: Story, _ steps: RunSteps) async throws {
        let engine = try XCTUnwrap(story.old.engine)
        let keys: [(String, RecoveryKey, RecoveryKeyKind)] = [
            ("passphrase", .passphrase(story.passphrase), .passphrase), ("paper key", .paperKey(story.paperKey), .paperKey),
        ]
        for (name, key, kind) in keys {
            try await steps.step("Test recovery with the \(name)") {
                let result = try await engine.testRecovery(key: key), photos = story.old
                assertGood(result, kind, photos: try photos.names().count)
                assertSame(try LibraryContent.of(engine.catalog), story.content)
                try story.places.check(addsNothing: true)
                return "\(result.photosInCatalog) of \(result.photosInCatalog) photos in both places, \(result.filesChecked) files opened"
            }
        }
    }

    private func recover(_ story: Story, with key: RecoveryKey, _ steps: RunSteps) async throws -> TestMac {
        let mac = try TestMac(self, clouds: story.clouds, name: "New Mac", clock: story.old.clock)
        let vault = mac.vault
        addTeardownBlock { try? vault.delete(account: Engine.shareSecretAccount) }
        let name = if case .paperKey = key { "paper key" } else { "passphrase" }
        try await steps.step("Recover on another Mac with the \(name)") {
            let engine = try await open(mac)
            XCTAssertFalse(try engine.catalog.hasAssets())
            try await mac.recover(key)
            try await mac.settle()
            try await mac.wait("a library that is safe") { await engine.status().health == .safe }
            assertSame(try LibraryContent.of(engine.catalog), story.content)
            let here = try Self.originals(on: mac)
            assertIdentical(here, story.originals(story.names))
            let keys = await engine.keysStatus()
            XCTAssertEqual(keys.activeMac, .init(isThisMac: true, name: "New Mac"))
            try story.places.check()
            return "\(here.count) of \(story.names.count) originals are identical, and the library is the same"
        }
        return mac
    }

    /// The old Mac runs while the new one takes over, and starts again a day later. Returns how many changes it refused.
    private func expectOldMacIsInactive(_ story: Story) async throws -> Int {
        let mac = story.old, running = try XCTUnwrap(mac.engine)
        try story.places.check()
        await running.readLibraryInformation()
        let isActive = await running.isActiveMac
        XCTAssertFalse(isActive)
        mac.clock.advance(days: 1.1)
        let again = try await open(mac)
        let id = try mac.id("P1000005.JPG")
        let dropped = try TestPictures.files(["LATE.JPG"], seed: 400, in: story.clouds.root.appendingPathComponent("dropped"))
        let changes: [(String, () async throws -> Void)] = [
            ("an import", { _ = try await again.startFileImport(urls: dropped) }),
            ("an edit", { try await again.saveEdit(assetID: id, recipe: EditRecipe()) }),
            ("a collection", { try await again.addToCollection(assetIDs: [id], name: "No") }),
            ("a favourite", { try await again.setFavourite(assetIDs: [id], isFavourite: true) }),
            ("a delete", { try await again.deleteAssets(ids: [id]) }),
            ("a purge", { _ = try await again.purgeDeleted(ids: nil) }),
            ("a new passphrase", { try await again.changePassphrase("another passphrase") }),
            ("a copy of the library data", { try await again.backUpLibraryDataNow() }),
        ]
        for (name, change) in changes {
            do {
                try await change()
                XCTFail("the old Mac made \(name)")
            } catch {
                XCTAssertEqual(error as? EngineError, .notActiveMac(name: "New Mac"), name)
            }
        }
        // What it does by itself: the chores of an hour and a day, and the uploads.
        await again.runHourlyChores()
        try await again.runCatalogBackup()
        try await mac.settle()
        try await Task.sleep(for: .seconds(2))
        try story.places.check(addsNothing: true)
        assertIdentical(try Self.originals(on: mac), story.originals(story.names))
        await mac.quit()
        return changes.count
    }

    /// Originals leave down to the limit: not before a recovery test, not while a place is away, and each one only after both
    /// places confirmed it. `stay` were used last. `waits`: the days from the last use to the limit.
    private func limit(
        _ story: Story, _ mac: TestMac, comesBack: String, stay: Set<String>, waits: Double, _ steps: RunSteps
    ) async throws {
        try await steps.step("Originals leave down to a limit") {
            let engine = try await open(mac)
            try await mac.settle()
            await engine.noteUse(assetIDs: try stay.map(mac.id))
            mac.clock.advance(days: waits)
            await engine.readLibraryInformation()
            let here = try engine.catalog.allAssets().filter { $0.localPath != nil }
            // The limit is so low that all of these have to go. One of the small files can go too. A photo in Recently Deleted
            // keeps its original.
            let large = Set(here.filter { $0.byteSize > 1_000_000 && $0.deletedAt == nil }.map(\.originalName)).subtracting(stay)
            XCTAssertGreaterThan(large.count, 2)
            let used = await engine.spaceStatus().usedBytes
            let limit = used - here.filter { large.contains($0.originalName) }.reduce(0) { $0 + $1.byteSize }

            // Nothing leaves before this Mac tested the recovery.
            try await expectAllStay(mac, engine, limit: limit, SpaceBlock.recoveryTest(.neverTested).message, here)
            try await engine.setOriginalsLimit(nil)
            assertGood(try await engine.testRecovery(key: .passphrase(story.passphrase)), .passphrase, photos: try mac.names().count)
            // Nothing leaves while one place does not answer.
            story.clouds.cold.isDown = true
            let place = try XCTUnwrap(mac.config.destinations.last).placeName
            try await expectAllStay(mac, engine, limit: limit, SpaceBlock.noAnswer(place: place).message, here)
            story.clouds.cold.isDown = false

            // Which place was asked for which file, while the original was still here.
            let paths = Dictionary(uniqueKeysWithValues: here.flatMap { asset in
                [RemoteKeys.original(asset), RemoteKeys.sidecar(asset)].map { ($0, asset.localPath!) }
            })
            let asked = Mutex<Set<String>>([])
            for cloud in story.clouds.all {
                cloud.onVerify { [id = cloud.id] key in
                    guard let path = paths[key], FileManager.default.fileExists(atPath: path) else { return }
                    asked.withLock { _ = $0.insert("\(id) \(key)") }
                }
            }
            try await engine.setOriginalsLimit(limit)
            try await mac.wait("the originals to leave", timeout: 120) {
                guard await engine.isSpaceWorkDone else { return false }
                return await engine.spaceStatus().usedBytes <= limit
            }
            for cloud in story.clouds.all { cloud.onVerify(nil) }

            let status = await engine.spaceStatus(), left = try Self.originals(on: mac)
            let leaving = here.filter { left[$0.originalName] == nil }, names = Set(leaving.map(\.originalName))
            XCTAssertTrue(names.isSuperset(of: large), "\(large.subtracting(names)) stayed")
            XCTAssertTrue(names.isDisjoint(with: stay), "\(names) left, and some of them were used last")
            assertIdentical(left, story.originals(Set(left.keys)))
            XCTAssertEqual(status.originalsOnlyInBackup, leaving.count)
            XCTAssertNil(status.blockedReason)
            for asset in leaving {
                let name = asset.originalName, now = try mac.asset(name)
                XCTAssertNil(now.localPath, name)
                for cloud in story.clouds.all {
                    for key in [RemoteKeys.original(asset), RemoteKeys.sidecar(asset)] {
                        XCTAssertTrue(asked.withLock { $0.contains("\(cloud.id) \(key)") }, "\(name) left before \(cloud.id) confirmed \(key)")
                    }
                }
                // Without the original, its small copy opens.
                let copy = try XCTUnwrap(engine.localCopies.readyURL(now), "\(name) has no small copy")
                switch asset.kind {
                case .photo:
                    let original = CGSize(width: try XCTUnwrap(asset.pixelWidth), height: try XCTUnwrap(asset.pixelHeight))
                    XCTAssertEqual(try EditRenderSource(editingCopy: copy).size, original, name)
                case .video:
                    let isPlayable = try await AVURLAsset(url: copy).load(.isPlayable)
                    XCTAssertTrue(isPlayable, name)
                }
            }
            try assertInBothPlaces(names, story, engine.catalog)
            try story.places.check()
            let videos = leaving.count { $0.kind == .video }
            return "\(leaving.count) of \(here.count) (\(videos) video) left after both places confirmed them; \(status.usedBytes) of \(limit) bytes used"
        }
        try await steps.step("One original comes back") {
            let engine = try XCTUnwrap(mac.engine), before = try mac.asset(comesBack)
            XCTAssertNil(before.localPath)
            let file = try await engine.originalURL(assetID: XCTUnwrap(before.id))
            XCTAssertTrue(file.path.hasPrefix(mac.library.path + "/"), file.path)
            XCTAssertEqual(try sha256Hex(of: file), story.originals[comesBack])
            XCTAssertEqual(try mac.asset(comesBack).localPath, file.path)
            try story.places.check()
            return "\(comesBack) is identical"
        }
    }

    /// A link with a password on a bucket on this Mac. A browser opens it and saves every file; then it is stopped.
    private func share(_ story: Story, _ mac: TestMac, collection: String, recipes: [String: EditRecipe]) async throws -> String {
        let engine = try XCTUnwrap(mac.engine), bucket = try RunBucket()
        defer { bucket.close() }
        let photos = try engine.catalog.search(SearchQuery(tokens: [.collection(collection)]))
        XCTAssertEqual(photos.count, 3)
        XCTAssertTrue(photos.contains { $0.localPath == nil }, "one original of the link must come from the backup")

        let tested = try await engine.testShareStorage(
            ShareStorageSettings(endpoint: bucket.endpoint, region: "r1", bucket: RunBucket.name, accessKeyID: "SHAREKEY"),
            secret: "share-secret-key")
        XCTAssertEqual(tested, DestinationTestResult(ok: true, message: "Sharing works."))
        let password = SharePasswordRules.suggestion()
        let id = try await engine.createShare(collection: collection, password: password, allowsRAW: true).id
        try await mac.wait("the link", timeout: 180) { try await engine.shares().first { $0.id == id }?.state == .ready }
        let ready = try await engine.shares()
        var link = try ShareWebTests.Link(XCTUnwrap(ready.first), password: password)
        let read = try await ShareWebTests.read(link)
        (link.items, link.plain) = (read.list.items, read.plain)
        link.names = SharePage.files.map(\.name) + [ShareFiles.openFile, ShareFiles.list] + read.plain.keys.map(ShareFiles.path)
        XCTAssertEqual(try bucket.names(), Set(link.names.map { "s/\(id)/\($0)" }))

        struct Made: Encodable { var address: String, shares: [String: ShareWebTests.Link] }
        let made = String(
            decoding: try JSONEncoder().encode(Made(address: bucket.address, shares: ["album": link])), as: UTF8.self)
        let downloads = story.clouds.root.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        try RunBucket.browse("open", link: made, downloads: downloads)
        // The RAW file is the original. Each JPG is what Album exports from the original with its edit, byte for byte.
        var saved = try Self.hashes(under: downloads), raws = 0
        for photo in photos {
            let name = photo.originalName, original = story.reference.appendingPathComponent(name)
            if ShareContent.isRAW(name) {
                raws += 1
                XCTAssertEqual(saved.removeValue(forKey: name), story.originals[name], name)
            }
            let jpg = try await PhotoExporter(url: original).jpeg(recipe: recipes[name] ?? EditRecipe(), longEdge: nil, keepsLocation: false)
            XCTAssertEqual(saved.removeValue(forKey: ShareContent.jpgName(name)), sha256Hex(jpg), "the JPG of \(name)")
        }
        XCTAssertEqual(raws, 1)
        XCTAssertEqual(saved, [:], "other files were saved")

        try await engine.stopShare(id: id)
        try await mac.wait("the end of the link") { try await engine.shares().isEmpty }
        XCTAssertEqual(try bucket.names(), [], "the bucket still has files of the link")
        try RunBucket.browse("gone", link: made, downloads: downloads)
        try await mac.settle()
        try story.places.check()
        return "\(photos.count) previews, \(photos.count) JPG and \(raws) RAW are right; after the stop \(link.names.count) addresses are closed"
    }

    private func restoreWithoutTheApp(_ story: Story, _ new: TestMac, _ steps: RunSteps) async throws {
        await new.quit()
        let root = story.clouds.root
        try await steps.step("restore.sh with the passphrase, place 1") {
            let out = root.appendingPathComponent("restored-1", isDirectory: true)
            let output = try RunProgram.restore(from: story.clouds.hot.folder, passphrase: story.passphrase, to: out)
            return try expectRestored(story, story.names, in: out, output)
        }
        try await steps.step("restore.sh with the paper key, place 2") {
            let out = root.appendingPathComponent("restored-2", isDirectory: true), key = root.appendingPathComponent("paper-key.txt")
            try Data((story.paperKey + "\n").utf8).write(to: key)
            let output = try RunProgram.restore(from: story.clouds.cold.folder, identity: key, to: out)
            // The delete lock keeps what was deleted for good.
            return try expectRestored(story, Set(story.originals.keys), in: out, output)
        }
    }

    private func expectRestored(_ story: Story, _ names: Set<String>, in folder: URL, _ output: String) throws -> String {
        XCTAssertTrue(output.hasSuffix("OK \(names.count) files"), String(output.suffix(400)))
        assertIdentical(try Self.hashes(under: folder), story.originals(names))
        try story.places.check(addsNothing: true)
        return "\(names.count) of \(names.count) originals are identical"
    }

    /// Every original of the run is somewhere, and complete; the places only gained objects.
    private func lastLook(_ story: Story, _ new: TestMac, _ steps: RunSteps) async throws {
        try await steps.step("Nothing is missing or changed") {
            assertIdentical(try Self.originals(on: story.old), story.originals(story.names))
            let catalog = try Catalog.openReadOnly(path: new.config.catalogURL)
            let assets = try catalog.allAssets().filter { $0.purgedAt == nil }
            XCTAssertEqual(Set(assets.map(\.originalName)), story.names)
            let here = try Self.originals(on: new)
            XCTAssertEqual(Set(here.keys), Set(assets.filter { $0.localPath != nil }.map(\.originalName)))
            assertIdentical(here, story.originals(Set(here.keys)))
            try assertInBothPlaces(story.names, story, catalog)
            try story.places.check(addsNothing: true)
            XCTAssertEqual(Set(story.clouds.hot.deletes.map { "hot \($0)" }), story.places.removed)
            XCTAssertEqual(story.clouds.cold.deletes, [])
            for cloud in story.clouds.all {
                XCTAssertEqual(regularFiles(under: cloud.folder), cloud.names(), "\(cloud.id) has an upload without an end")
            }
            return "\(story.names.count) originals, \(story.places.count) objects in the places"
        }
    }

    // MARK: - Helpers

    private func prepare(_ run: String) throws -> RunSteps {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["ROLL_E2E"] == "1", "set ROLL_E2E=1 (scripts/e2e.sh)")
        return RunSteps(run, failures)
    }

    /// Album with everything that the other tests replace: small copies, and the client of the storage for links. It does not
    /// wait for power or for free space, so a run says the same on every Mac.
    @discardableResult
    private func open(_ mac: TestMac) async throws -> Engine {
        try await mac.open {
            $0.copies = .forTheRun
            $0.mayMakeCopies = { true }
            $0.freeBytes = { _ in 500_000_000_000 }
            $0.sharing.allowsHTTP = true
            $0.sharing.idle = .milliseconds(100)
            $0.sharing.settle = .milliseconds(200)
            $0.sharing.snapshotDelay = .seconds(1)
        }
    }

    /// Every photo has its small copy in both places, or can have none: P1015.JPG of the old library, where the copy is not
    /// close enough to the original. Such an original never leaves.
    private func waitForSmallCopies(_ mac: TestMac) async throws {
        let engine = try XCTUnwrap(mac.engine)
        let photos = try engine.catalog.search(SearchQuery()).filter { $0.kind == .photo }
        try await mac.wait("the small copies in both places", timeout: 180) {
            try photos.allSatisfy { photo in
                switch try engine.catalog.localCopy(assetID: XCTUnwrap(photo.id))?.state {
                case .impossible: photo.originalName == "P1015.JPG"
                case .ready: mac.clouds.all.allSatisfy { FileManager.default.fileExists(atPath: $0.file(RemoteKeys.editing(photo)).path) }
                default: false
                }
            }
        }
        try await mac.settle()
    }

    /// Photos of a real size, each with its own content: some bytes more after the end of the picture.
    @discardableResult
    private static func photos(_ names: [String], in folder: URL) throws -> [URL] {
        let pictures = try ["face-ochoa.jpg", "face-armstrong.jpg"].map {
            try Data(contentsOf: Fixtures.directory.appendingPathComponent($0))
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try names.enumerated().map { index, name in
            let file = folder.appendingPathComponent(name)
            try (pictures[index % 2] + Data("photo \(index)".utf8)).write(to: file)
            return file
        }
    }

    /// With this limit, the reason is shown and every original stays.
    private func expectAllStay(
        _ mac: TestMac, _ engine: Engine, limit: Int64, _ reason: String, _ here: [Asset], file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try await engine.setOriginalsLimit(limit)
        try await mac.wait("the reason: \(reason)", file: file, line: line) {
            guard await engine.isSpaceWorkDone else { return false }
            return await engine.spaceStatus().blockedReason == reason
        }
        let now = try engine.catalog.allAssets().filter { $0.localPath != nil }
        XCTAssertEqual(now.map(\.originalName).sorted(), here.map(\.originalName).sorted(), reason, file: file, line: line)
        for path in here.compactMap(\.localPath) {
            XCTAssertTrue(FileManager.default.fileExists(atPath: path), "\(path): \(reason)", file: file, line: line)
        }
    }

    private func assertGood(
        _ result: RecoveryTestResult, _ kind: RecoveryKeyKind, photos: Int, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertTrue(result.ok, file: file, line: line)
        XCTAssertEqual(result.problems, [], file: file, line: line)
        XCTAssertEqual(result.keyKind, kind, file: file, line: line)
        XCTAssertEqual(result.photosInCatalog, photos, file: file, line: line)
        XCTAssertEqual(result.photosFound, ["hot": photos, "cold": photos], file: file, line: line)
        XCTAssertEqual(result.filesChecked, 2 * Engine.testedOriginals, file: file, line: line)
    }

    /// Every object in both places is an age file. The paper key opens the original of each photo, and it is the file from
    /// before the import; its details file names it.
    private func assertInBothPlaces(
        _ names: Set<String>, _ story: Story, _ catalog: Catalog, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let key = try AgeIdentity(bech32: story.paperKey)
        let assets = try catalog.allAssets().filter { names.contains($0.originalName) }
        XCTAssertEqual(Set(assets.map(\.originalName)), names, file: file, line: line)
        for cloud in story.clouds.all {
            for name in cloud.names() {
                let handle = try FileHandle(forReadingFrom: cloud.file(name))
                defer { try? handle.close() }
                XCTAssertEqual(
                    try handle.read(upToCount: 21), Data("age-encryption.org/v1".utf8), "\(cloud.id) \(name) is not encrypted",
                    file: file, line: line)
            }
            for asset in assets {
                let what = "\(asset.originalName) in \(cloud.id)", original = cloud.file(RemoteKeys.original(asset))
                guard FileManager.default.fileExists(atPath: original.path) else {
                    XCTFail("\(what) is missing", file: file, line: line)
                    continue
                }
                let plain = try Age.decrypt(Data(contentsOf: original), identities: [key])
                XCTAssertEqual(sha256Hex(plain), story.originals[asset.originalName], what, file: file, line: line)
                let details = try Age.decrypt(Data(contentsOf: cloud.file(RemoteKeys.sidecar(asset))), identities: [key])
                XCTAssertNotNil(details.range(of: Data(asset.originalName.utf8)), what, file: file, line: line)
            }
        }
    }

    /// The same names with the same SHA-256. The message names the files that are not right.
    private func assertIdentical(
        _ found: [String: String], _ expected: [String: String], file: StaticString = #filePath, line: UInt = #line
    ) {
        for name in Set(found.keys).union(expected.keys).sorted() where found[name] != expected[name] {
            let what = found[name] == nil ? "is missing" : expected[name] == nil ? "should not be there" : "is not identical"
            XCTFail("\(name) \(what)", file: file, line: line)
        }
    }

    /// The files in the library folder of a Mac.
    private static func originals(on mac: TestMac) throws -> [String: String] { try hashes(under: mac.library) }

    /// SHA-256 by file name. A name that is there twice is an error: no run has two files with one name.
    private static func hashes(under folder: URL) throws -> [String: String] {
        try Dictionary(regularFiles(under: folder).map {
            (($0 as NSString).lastPathComponent, try sha256Hex(of: folder.appendingPathComponent($0)))
        }) { first, _ in
            XCTFail("a file is there twice in \(folder.lastPathComponent)")
            return first
        }
    }
}
