import Foundation
import ImageIO
import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollShare
import RollSync
import Synchronization
import XCTest

/// What a link gives away, what it holds, and in which order it changes.
final class ShareEngineTests: XCTestCase {
    private var h: ShareHarness!

    override func setUpWithError() throws { h = try ShareHarness(self) }

    private func edit(_ id: Int64, exposure: Double) async throws {
        var recipe = EditRecipe()
        recipe.light.exposure = exposure
        try await h.engine.saveEdit(assetID: id, recipe: recipe)
    }

    // MARK: - Secrets

    func testNothingInTheStorageCanBeReadWithoutTheLink() async throws {
        let raw = try Data(contentsOf: Fixtures.require(Fixtures.rw2))
        try h.start()
        let photo = try ShareHarness.jpeg(shade: 0.3), title = "A summer in Rome"
        try h.add("Colosseum.jpg", photo, to: title)
        try h.add("P1055415.RW2", raw, to: title, size: .init(width: 6000, height: 4000))
        let password = "kanu-tobi-lise"
        let share = try await h.share(title, password: password)
        let visitor = try h.open(share.url, password: password)
        XCTAssertEqual(visitor.list.items.map(\.name), ["Colosseum.jpg", "P1055415.jpg"])

        // Everything a visitor gets, plain. None of it, and no name, may be in what the storage was given.
        var secrets = [Data(title.utf8), Data("Colosseum".utf8), Data("P1055415".utf8), Data(password.utf8), visitor.secret.linkKey,
                       visitor.secret.shareKey.withUnsafeBytes { Data($0) }, Data(visitor.secret.fragment.utf8)]
        var plain = [photo, raw]
        for item in visitor.list.items {
            plain += [try visitor.file(item.preview), try visitor.file(item.jpg)]
        }
        for data in plain {
            secrets += [0, data.count / 3, data.count / 2, data.count - 40].map { data.dropFirst($0).prefix(40) }
        }
        let page = Set(SharePage.files.map(\.data))
        XCTAssertGreaterThan(h.store.everything.count, 8)
        for (key, data) in h.store.everything where !page.contains(data) {
            for secret in secrets {
                XCTAssertNil(data.range(of: secret), "\(key) holds something that only the link may open")
                XCTAssertNil(Data(key.utf8).range(of: secret))
            }
        }
        // The one open file: enough to ask for the password, nothing about the photos.
        let open = try XCTUnwrap(h.store.objects[visitor.folder + "share.json"]?.data)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: open) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["version", "salt", "needsPassword", "iterations"])
    }

    func testPhotosOfALinkHaveNoLocationAndTheRAWFileIsUnchanged() async throws {
        let raw = try Data(contentsOf: Fixtures.require(Fixtures.rw2))
        try h.start()
        let photo = try ShareHarness.jpeg(shade: 0.3, width: 3000, height: 2000)
        XCTAssertNotNil(try ShareHarness.properties(photo)[kCGImagePropertyGPSDictionary])
        try h.add("A.jpg", photo, size: .init(width: 3000, height: 2000))
        try h.add("B.RW2", raw, size: .init(width: 6000, height: 4000))
        let visitor = try await h.open(h.share().url)
        for item in visitor.list.items {
            for id in [item.preview, item.jpg] {
                XCTAssertNil(try ShareHarness.properties(visitor.file(id))[kCGImagePropertyGPSDictionary])
            }
            let preview = try ShareHarness.properties(visitor.file(item.preview))
            XCTAssertEqual(preview[kCGImagePropertyPixelWidth] as? Int, 2048)
            let full = try ShareHarness.properties(visitor.file(item.jpg))
            XCTAssertEqual(full[kCGImagePropertyPixelWidth] as? Int, item.width)
            XCTAssertGreaterThanOrEqual(item.width, 3000)
        }
        XCTAssertNil(visitor.list.items[0].raw)
        XCTAssertEqual(visitor.list.items[1].rawName, "B.RW2")
        XCTAssertEqual(try visitor.file(visitor.list.items[1].raw), raw)
    }

    func testWithoutTheSwitchNoRAWFileLeavesTheMac() async throws {
        let raw = try Data(contentsOf: Fixtures.require(Fixtures.rw2))
        try h.start()
        try h.add("B.RW2", raw, size: .init(width: 6000, height: 4000))
        let share = try await h.share(allowsRAW: false)
        let visitor = try h.open(share.url)
        XCTAssertFalse(visitor.list.allowsRAW)
        XCTAssertNil(visitor.list.items[0].raw)
        XCTAssertNil(visitor.list.items[0].rawName)
        XCTAssertEqual(h.store.puts.filter { $0.contains("/files/") }.count, 2)
    }

    func testAPasswordIsNeverSavedAndAShortOneIsRefused() async throws {
        try h.start()
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.3))
        do {
            _ = try await h.engine.createShare(collection: "Rome", password: "sevench", allowsRAW: true)
            XCTFail("a short password was taken")
        } catch {
            XCTAssertEqual(error as? EngineError, .sharePasswordRefused("The password needs at least 8 characters."))
        }
        let none = try await h.engine.shares()
        XCTAssertEqual(none, [])
        XCTAssertEqual(h.store.calls, [])

        let password = "kanu-tobi-lise-mora"
        let share = try await h.share(password: password)
        XCTAssertTrue(share.hasPassword)
        XCTAssertThrowsError(try h.open(share.url), "the link opened without its password")
        XCTAssertNoThrow(try h.open(share.url, password: password))
        await h.engine.stop()
        for file in regularFiles(under: h.base.appSupport) {
            let data = try Data(contentsOf: h.base.appSupport.appendingPathComponent(file))
            XCTAssertNil(data.range(of: Data(password.utf8)), "\(file) holds the password")
            if !file.hasPrefix("catalog") {
                XCTAssertNil(data.range(of: Data("share-secret-key".utf8)), "\(file) holds the key of the storage")
                XCTAssertNil(data.range(of: Data(try XCTUnwrap(share.url.fragment).utf8)), "\(file) holds the key of the link")
            }
        }
        // What a log would print.
        for text in ["\(share)", "\([share])", String(reflecting: share)] {
            XCTAssertFalse(text.contains(try XCTUnwrap(share.url.fragment)))
        }
    }

    // MARK: - Order

    /// When the list arrives, the page and all files that it names are there already; also when a link is updated.
    func testTheListIsWrittenLast() async throws {
        try h.start()
        let store = h.store
        let missing = LockedList<String>()
        store.beforePut { key in
            guard key.hasSuffix("/list") else { return }
            let folder = String(key.dropLast(4))
            for name in SharePage.files.map(\.name) + ["share.json"] where !store.keys.contains(folder + name) { missing.append(name) }
            missing.append("list with \(store.keys.count { $0.contains("/files/") }) files")
        }
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.3))
        try h.add("B.jpg", ShareHarness.jpeg(shade: 0.5))
        let share = try await h.share()
        XCTAssertEqual(missing.values, ["list with 4 files"])
        XCTAssertEqual(store.puts.last, "s/\(share.id)/list")

        try h.add("C.jpg", ShareHarness.jpeg(shade: 0.7))
        try await h.engine.updateShare(id: share.id)
        try await h.waitUntilReady(share.id)
        XCTAssertEqual(missing.values.last, "list with 6 files")
        XCTAssertEqual(store.puts.last, "s/\(share.id)/list")
        XCTAssertEqual(try h.open(share.url).list.items.map(\.name), ["A.jpg", "B.jpg", "C.jpg"])
    }

    func testPagesAreNotCachedAndFilesForAnHourAtMost() async throws {
        try h.start()
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.3))
        let share = try await h.share()
        for (key, object) in h.store.objects {
            if key.contains("/files/") {
                XCTAssertEqual(object.cacheControl, "public, max-age=3600")
                XCTAssertEqual(object.contentType, "application/octet-stream")
            } else {
                XCTAssertEqual(object.cacheControl, "no-cache", key)
            }
        }
        for file in SharePage.files {
            XCTAssertEqual(h.store.objects["s/\(share.id)/\(file.name)"]?.contentType, file.contentType)
        }
    }

    // MARK: - Update

    func testAnUpdateSendsOnlyWhatIsNewAndDeletesWhatIsGone() async throws {
        let raw = try Data(contentsOf: Fixtures.require(Fixtures.rw2))
        try h.start()
        try h.add("Same.jpg", ShareHarness.jpeg(shade: 0.1))
        let edited = try h.add("Edited.RW2", raw, size: .init(width: 6000, height: 4000))
        let removed = try h.add("Removed.jpg", ShareHarness.jpeg(shade: 0.5))
        let share = try await h.share()
        let before = try h.open(share.url)
        XCTAssertEqual(share.changesSince, 0)

        try await edit(edited, exposure: 1)
        try await h.engine.removeFromCollection(assetIDs: [removed], name: "Rome", deletingIfEmpty: false)
        try h.add("New.jpg", ShareHarness.jpeg(shade: 0.9))
        let changed = try await h.summary(share.id)
        XCTAssertEqual(changed.changesSince, 3)
        XCTAssertEqual(try h.open(share.url).list, before.list, "a link changed by itself")

        h.store.forgetCalls()
        try await h.engine.updateShare(id: share.id)
        try await h.waitUntilReady(share.id)
        let after = try h.open(share.url)
        XCTAssertEqual(after.list.items.map(\.name), ["Same.jpg", "Edited.jpg", "New.jpg"])
        XCTAssertEqual(after.list.items[0], before.list.items[0])
        XCTAssertEqual(after.list.items[1].raw, before.list.items[1].raw, "an edit sent the RAW file again")
        XCTAssertNotEqual(after.list.items[1].jpg, before.list.items[1].jpg)
        XCTAssertEqual(h.store.puts.filter { $0.contains("/files/") }.count, 4)
        // Nothing of the removed photo and of the picture before the edit is left.
        let named = Set(after.list.items.flatMap { [$0.preview, $0.jpg, $0.raw].compactMap(\.self) })
        XCTAssertEqual(h.store.keys.count { $0.contains("/files/") }, named.count)
        let current = try await h.summary(share.id)
        XCTAssertEqual(current.changesSince, 0)
        XCTAssertEqual(current.url, share.url)
    }

    /// "Update link" during an upload: no visitor ever sees a list that misses photos of the older one.
    func testAnUpdateDuringAnUploadNeverShowsLess() async throws {
        try h.start()
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        let share = try await h.share()
        let gate = Gate(), names = LockedList<[String]>()
        let h = self.h!
        h.store.beforePut { key in if key.contains("/files/") { try await gate.wait() } }
        try h.add("B.jpg", ShareHarness.jpeg(shade: 0.3))
        try await h.engine.updateShare(id: share.id)
        try await h.base.wait("the upload") { gate.reached > 0 }
        try h.add("C.jpg", ShareHarness.jpeg(shade: 0.5))
        try await h.engine.updateShare(id: share.id)
        gate.open()
        h.store.beforePut { key in
            if key.hasSuffix("/list"), let data = h.store.everything.last(where: { $0.key == key })?.data {
                let secret = try h.open(share.url).secret
                names.append(try ShareManifest(stored: data, secret: secret).items.map(\.name))
            }
        }
        try await h.waitUntilReady(share.id)
        XCTAssertEqual(names.values, [["A.jpg", "B.jpg", "C.jpg"]])
    }

    func testAFileThatTheStorageLostIsSentAgainUnderANewName() async throws {
        try h.start()
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        let share = try await h.share()
        let lost = try XCTUnwrap(h.open(share.url).list.items[0].jpg)
        h.store.lose("s/\(share.id)/files/\(lost)")
        try await h.engine.updateShare(id: share.id)
        try await h.waitUntilReady(share.id)
        let visitor = try h.open(share.url)
        XCTAssertNotEqual(visitor.list.items[0].jpg, lost)
        XCTAssertNoThrow(try visitor.file(visitor.list.items[0].jpg))
    }

    // MARK: - One id, one content

    /// The Mac stops while a file goes up. The storage may have it, or a part of it; the next try takes another name.
    func testAStopInTheMiddleNeverUsesAnIDTwice() async throws {
        try h.start()
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        try h.add("B.jpg", ShareHarness.jpeg(shade: 0.5))
        let gate = Gate(), store = h.store
        store.beforePut { key in
            if key.contains("/files/"), store.puts.count(where: { $0.contains("/files/") }) == 3 {
                // The storage has the object, and nobody hears about it.
                store.add(key)
                try await gate.wait()
            }
        }
        let share = try await h.engine.createShare(collection: "Rome", password: nil, allowsRAW: true)
        try await h.base.wait("the third file") { gate.reached > 0 }
        let interrupted = try XCTUnwrap(store.puts.last)
        await h.engine.stop()
        store.beforePut(nil)
        try await h.restart()
        try await h.waitUntilReady(share.id)

        let files = store.puts.filter { $0.contains("/files/") }
        XCTAssertEqual(files.count, 5, "finished files were sent again")
        XCTAssertEqual(Set(files).count, files.count, "an id was used twice")
        XCTAssertFalse(store.keys.contains(interrupted), "the interrupted file is still public")
        let visitor = try h.open(share.url)
        XCTAssertEqual(visitor.list.items.count, 2)
        XCTAssertEqual(store.keys.count { $0.contains("/files/") }, 4)
        XCTAssertEqual(regularFiles(under: h.base.config.sharesURL), [])
    }

    // MARK: - Videos

    func testAVideoTooLargeStaysOutsideAndIsNamed() async throws {
        let clip = try Data(contentsOf: Fixtures.require(Fixtures.directory.appendingPathComponent("clip_h264.mp4")))
        // The estimate says yes, and the finished file is too large.
        h.hooks.maximumVideoBytes = 1_000_000
        let made = LockedList<String>()
        h.hooks.makeVideo = { original, copy in
            made.append(original.lastPathComponent)
            let isLarge = original.lastPathComponent.hasSuffix("Long.mp4")
            try (Data(contentsOf: original) + Data(count: isLarge ? 1_000_001 : 0)).write(to: copy)
        }
        try h.start()
        try h.add("Short.mp4", clip, kind: .video, size: .init(width: 640, height: 360))
        try h.add("Long.mp4", clip + Data([0]), kind: .video, size: .init(width: 640, height: 360))
        let share = try await h.share()
        XCTAssertEqual(share.leftOut, ["Long.mp4"])
        let visitor = try h.open(share.url)
        XCTAssertEqual(visitor.list.items.map(\.name), ["Short.mp4"])
        XCTAssertEqual(visitor.list.items[0].kind, .video)
        XCTAssertEqual(try visitor.file(visitor.list.items[0].video), clip)
        XCTAssertNotNil(try ShareHarness.properties(visitor.file(visitor.list.items[0].preview))[kCGImagePropertyPixelWidth])
        XCTAssertEqual(made.values.count, 2)
        // An update encodes neither of them again.
        try await h.engine.updateShare(id: share.id)
        try await h.waitUntilReady(share.id)
        XCTAssertEqual(made.values.count, 2)
        let after = try await h.summary(share.id)
        XCTAssertEqual(after.leftOut, ["Long.mp4"])
        XCTAssertEqual(after.changesSince, 0)
    }

    /// Two crashes in the middle of its encode are behind this video.
    func testAVideoThatStoppedTheMacIsNamedAndOnlyTriedAgainByTheUser() async throws {
        let clip = try Data(contentsOf: Fixtures.require(Fixtures.directory.appendingPathComponent("clip_h264.mp4")))
        let made = LockedList<String>()
        h.hooks.makeVideo = { original, copy in
            made.append(original.lastPathComponent)
            try FileManager.default.copyItem(at: original, to: copy)
        }
        try h.start()
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        let video = try h.add("Clip.mp4", clip, kind: .video)
        try h.engine.catalog.setShareEncodeInterruptions(assetID: video, 2)
        let share = try await h.share()
        XCTAssertEqual(share.interrupted, ["Clip.mp4"])
        XCTAssertEqual(share.leftOut, [])
        XCTAssertEqual(share.changesSince, 0)
        XCTAssertEqual(try h.open(share.url).list.items.map(\.name), ["A.jpg"])
        try await h.engine.updateShare(id: share.id)
        try await h.waitUntilReady(share.id)
        XCTAssertEqual(made.values.count, 0)

        try await h.engine.retryShareVideos(id: share.id)
        try await h.base.wait("the video") { try await h.summary(share.id).state == .ready }
        let after = try await h.summary(share.id)
        XCTAssertNil(after.interrupted)
        XCTAssertEqual(made.values.count, 1)
        XCTAssertEqual(try h.open(share.url).list.items.map(\.name), ["A.jpg", "Clip.mp4"])
        // Nothing is left to try.
        try await h.engine.retryShareVideos(id: share.id)
        let state = try await h.summary(share.id).state
        XCTAssertEqual(state, .ready)
    }

    /// Like the small copies, but on battery until uploads stop too: somebody waits for the link.
    func testWhenAVideoIsMadeForALink() async throws {
        let battery = Mutex(BatteryState(onBattery: false, level: 0.1)), isCool = Mutex(true), copying = DispatchSemaphore(value: 0)
        h.hooks.mayEncode = { isCool.withLock { $0 } }
        h.engine = try h.base.makeEngine(
            keyVault: h.vault, copySinkFactory: { handle in
                copying.wait()
                return PlainSink(handle: handle)
            }, sharing: h.hooks
        ) {
            $0.policyFactory = { keys in
                PowerNetworkPolicy(
                    keysPresent: keys, network: { .satisfied(expensive: false, constrained: false) },
                    battery: { battery.withLock { $0 } })
            }
        }
        func mayEncode() async -> Bool { await h.engine.mayEncodeForLinks }
        var may = await mayEncode()
        XCTAssertTrue(may)
        battery.withLock { $0 = BatteryState(onBattery: true, level: 0.5) }
        may = await mayEncode()
        XCTAssertTrue(may, "on battery")
        battery.withLock { $0 = BatteryState(onBattery: true, level: 0.19) }
        may = await mayEncode()
        XCTAssertFalse(may, "the battery is low")
        battery.withLock { $0 = BatteryState(onBattery: false, level: 0.19) }
        isCool.withLock { $0 = false }
        may = await mayEncode()
        XCTAssertFalse(may, "the Mac is hot")
        isCool.withLock { $0 = true }
        let card = try h.base.makeCard(names: ["P1000001.RW2"]), done = Task { [h] in try await h!.base.importCard(card, into: h!.engine) }
        try await h.base.wait("the import") { await h.engine.isImporting }
        may = await mayEncode()
        XCTAssertFalse(may, "an import runs")
        copying.signal()
        _ = try await done.value
        try await h.base.wait("the end of the import") { await h.engine.mayEncodeForLinks }
    }

    func testThePlanNamesAVideoThatIsTooLargeBeforeTheUpload() async throws {
        try h.start()
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        try h.add("B.RW2", Data("raw".utf8), size: .init(width: 6000, height: 4000))
        // An hour, only in the backup: the catalog knows its length and size.
        let long = try h.add("Concert.MOV", Data("long".utf8), kind: .video, size: .init(width: 3840, height: 2160))
        try await h.engine.catalog.database.write { db in
            try db.execute(
                sql: "UPDATE asset SET durationSeconds = 3600, byteSize = 90000000000, localPath = NULL WHERE id = ?", arguments: [long])
        }
        let plan = try await h.engine.sharePreview(collection: "Rome")
        XCTAssertEqual(plan.photos, 2)
        XCTAssertEqual(plan.videos, 0)
        XCTAssertEqual(plan.leftOut, ["Concert.MOV"])
        XCTAssertEqual(plan.rawFiles, 1)
        XCTAssertEqual(plan.rawBytes, 3)
        XCTAssertGreaterThan(plan.bytes, 5_000_000)
        XCTAssertLessThan(plan.bytes, 30_000_000)
    }

    /// The same for a damaged file: the link says what it does not have.
    func testAFileThatMacOSCannotReadIsNamed() async throws {
        try h.start()
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        try h.add("Broken.jpg", Data("no picture".utf8))
        let share = try await h.share()
        XCTAssertEqual(share.leftOut, ["Broken.jpg"])
        XCTAssertEqual(try h.open(share.url).list.items.map(\.name), ["A.jpg"])
    }

    /// An edit of a newer Album, or a damaged one. Without it the link would show what the user cut off.
    func testAPhotoWhoseEditCannotBeReadStaysOut() async throws {
        try h.start()
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        let names = ["Newer.jpg", "Damaged.jpg"], recipes = [#"{"version":99,"mask":{"face":true}}"#, "{"]
        for (index, name) in names.enumerated() {
            let id = try h.add(name, ShareHarness.jpeg(shade: 0.3 + Double(index) / 5))
            try await h.engine.catalog.database.write {
                try $0.execute(
                    sql: "INSERT INTO edit (assetID, recipe, updatedAt) VALUES (?, ?, ?)", arguments: [id, recipes[index], Date()])
            }
        }
        let share = try await h.share()
        XCTAssertEqual(share.leftOut.sorted(), names.sorted())
        XCTAssertEqual(try h.open(share.url).list.items.map(\.name), ["A.jpg"])
        XCTAssertEqual(h.store.keys.count { $0.contains("/files/") }, 2)
    }

    /// A link knows the photo of an old edit by the same text as before, and draws it with the tone that it has.
    func testOldEditsInALink() throws {
        try h.start()
        let id = try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        let catalog = h.engine.catalog
        func stored() throws -> AlbumItem { try XCTUnwrap(catalog.albumItem(assetID: id)) }
        for (version, tone, usesOlderTone) in [(1, #","contrast":20"#, true), (1, "", false), (2, #","contrast":20"#, false)] {
            let text = #"{"version":\#(version),"light":{"exposure":0.5\#(tone)}}"#
            try catalog.database.write {
                try $0.execute(
                    sql: "INSERT OR REPLACE INTO edit (assetID, recipe, updatedAt) VALUES (?, ?, ?)", arguments: [id, text, Date()])
            }
            var recipe = try XCTUnwrap(ShareContent.recipe(stored()), text)
            XCTAssertEqual(recipe.usesOlderTone, usesOlderTone, text)
            // After a save the text says the same, so the link stays as it is from then on.
            try catalog.setEdit(assetID: id, recipe: recipe, now: Date(), markThumbnailsStale: false)
            let saved = try stored()
            XCTAssertEqual(ShareContent.recipe(saved), recipe)
            XCTAssertEqual(saved.recipe?.contains(usesOlderTone ? #""version":1}"# : #""version":2}"#), true, text)

            // With a mask, the Album that has no masks refuses it (it takes version 2 at most), and this one keeps the tone.
            recipe.masks = [EditMask(parts: [.init(.linear(LinearEdge(from: .zero, to: CGPoint(x: 0, y: 1))))])]
            try catalog.setEdit(assetID: id, recipe: recipe, now: Date(), markThumbnailsStale: false)
            let masked = try stored()
            struct Head: Decodable { var version: Int }
            XCTAssertEqual(try JSONDecoder().decode(Head.self, from: Data(XCTUnwrap(masked.recipe).utf8)).version, 3, text)
            XCTAssertEqual(ShareContent.recipe(masked), recipe, text)
            XCTAssertEqual(ShareContent.recipe(masked)?.usesOlderTone, usesOlderTone, text)
        }
    }

    /// The edit of the user opens without the mask, but a link must not: the mask can cover something.
    func testAPhotoWithAMaskThatCannotBeReadStaysOut() throws {
        try h.start()
        let id = try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        var recipe = EditRecipe()
        recipe.masks = [EditMask(parts: [.init(.linear(LinearEdge(from: .zero, to: CGPoint(x: 0, y: 1))))])]
        var item = try XCTUnwrap(h.engine.catalog.albumItem(assetID: id))
        let whole = String(decoding: try JSONEncoder().encode(recipe), as: UTF8.self)
        item.recipe = whole
        XCTAssertEqual(ShareContent.recipe(item), recipe)

        for (name, other) in [("linear", "star"), ("isInverted", "isTurned")] {
            item.recipe = whole.replacingOccurrences(of: "\"\(name)\"", with: "\"\(other)\"")
            XCTAssertNotEqual(item.recipe, whole)
            XCTAssertNoThrow(try JSONDecoder().decode(EditRecipe.self, from: Data(XCTUnwrap(item.recipe).utf8)))
            XCTAssertNil(ShareContent.recipe(item), other)
            XCTAssertNotEqual(ShareContent.source(item), item.asset.contentHash, "it is not a photo without an edit")
        }
    }

    // MARK: - Originals, pauses and other Macs

    func testAPhotoThatIsOnlyInTheBackupIsFetchedAndSharingDeletesNoOriginal() async throws {
        h = try ShareHarness(self, withBackups: true)
        try h.start()
        try h.vault.storeDailyIdentity(h.base.daily)
        addTeardownBlock { [vault = h.vault] in try? vault.delete(account: KeyVault.dailyIdentityAccount) }
        try await h.base.importCard(h.base.makeCard(names: ["P1000001.RW2"]), into: h.engine, collections: ["Rome"])
        try await h.base.drain(h.engine)
        let asset = try XCTUnwrap(h.engine.catalog.albumForSharing(name: "Rome")?.items.first?.asset)
        try FileManager.default.removeItem(atPath: XCTUnwrap(asset.localPath))
        try await h.engine.catalog.database.write { try $0.execute(sql: "UPDATE asset SET localPath = NULL") }
        let share = try await h.share()
        let visitor = try h.open(share.url)
        XCTAssertEqual(try visitor.file(visitor.list.items[0].raw), try Data(contentsOf: Fixtures.rw2))
        // Another part of the engine decides what leaves this Mac.
        func originals() -> [String] {
            [h.base.config.libraryRoot, h.base.config.restoredURL].flatMap { regularFiles(under: $0) }.filter { $0.hasSuffix(".RW2") }
        }
        XCTAssertEqual(originals().count, 1)
        try await h.engine.stopShare(id: share.id)
        try await h.waitUntilGone(share.id)
        XCTAssertEqual(originals().count, 1)
    }

    func testLinksWaitWhileUploadsArePausedAndStopsDoNot() async throws {
        try h.start()
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        let first = try await h.share()
        try await h.engine.setUploadsPaused(true)
        try h.add("B.jpg", ShareHarness.jpeg(shade: 0.2), to: "Oslo")
        h.store.forgetCalls()
        let second = try await h.engine.createShare(collection: "Oslo", password: nil, allowsRAW: true)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(h.store.puts, [])
        let waiting = try await h.summary(second.id)
        XCTAssertEqual(waiting.state, .preparing(done: 0, total: 1))
        XCTAssertEqual(waiting.waits, .paused(.userPaused))
        XCTAssertFalse(waiting.isOpen)
        // People can open the first link now: that cannot wait for "Resume uploads".
        try await h.engine.stopShare(id: first.id)
        try await h.waitUntilGone(first.id)
        XCTAssertEqual(h.store.keys, [])
        try await h.engine.setUploadsPaused(false)
        try await h.waitUntilReady(second.id)
    }

    func testAPauseStopsAnUploadThatIsRunning() async throws {
        try h.start()
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        let gate = Gate()
        h.store.beforePut { key in if key.contains("/files/") { try await gate.wait() } }
        let share = try await h.engine.createShare(collection: "Rome", password: nil, allowsRAW: true)
        try await h.base.wait("the upload") { gate.reached > 0 }
        try await h.engine.setUploadsPaused(true)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(gate.reached, 1)
        XCTAssertEqual(h.store.keys, [])
        let paused = try await h.summary(share.id)
        XCTAssertEqual(paused.state, .preparing(done: 0, total: 1), "a pause is no failure")
        gate.open()
        try await h.engine.setUploadsPaused(false)
        try await h.waitUntilReady(share.id)
    }

    func testABackupGoesFirst() async throws {
        h = try ShareHarness(self, withBackups: true)
        let gate = Gate()
        h.engine = try h.base.makeEngine(
            keyVault: h.vault,
            destination: { settings, _ in
                HeldDestination(LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!)), gate)
            }, sharing: h.hooks)
        try await h.base.importCard(h.base.makeCard(names: ["P1000001.RW2"]), into: h.engine, collections: ["Rome"])
        let share = try await h.engine.createShare(collection: "Rome", password: nil, allowsRAW: false)
        try await h.base.wait("the backup") { gate.reached > 0 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(h.store.puts, [])
        let waiting = try await h.summary(share.id)
        XCTAssertEqual(waiting.waits, .backup)
        gate.open()
        try await h.waitUntilReady(share.id)
        let after = try await h.summary(share.id)
        XCTAssertNil(after.waits)
        let jobs = try h.engine.catalog.allJobs().filter { $0.role == .original }
        XCTAssertTrue(jobs.allSatisfy { $0.status == .verified })
    }

    /// The small copies of a large library take days to go up. A link does not wait for them.
    func testALinkGoesBeforeTheSmallCopies() async throws {
        h = try ShareHarness(self, withBackups: true)
        let gate = Gate(), copies = StandInCopies()
        h.engine = try h.base.makeEngine(
            keyVault: h.vault,
            destination: { settings, _ in
                HeldDestination(
                    LocalFolderDestination(id: settings.id, root: URL(fileURLWithPath: settings.path!)), gate,
                    holds: { $0.hasSuffix(".edit.age") })
            }, sharing: h.hooks
        ) {
            $0.copies = copies.maker
            $0.mayMakeCopies = { true }
        }
        try await h.base.importCard(h.base.makeCard(names: ["P1000001.RW2"]), into: h.engine, collections: ["Rome"])
        try await h.base.wait("a small copy on its way") { gate.reached > 0 }
        let share = try await h.engine.createShare(collection: "Rome", password: nil, allowsRAW: false)
        try await h.waitUntilReady(share.id)
        let waiting = try h.engine.catalog.allJobs().filter { $0.role == .editing }
        XCTAssertFalse(waiting.isEmpty)
        XCTAssertTrue(waiting.allSatisfy { $0.status != .verified }, "they still wait")
        gate.open()
    }

    func testAnInactiveMacChangesNoLink() async throws {
        try h.start()
        let photo = try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        let share = try await h.share()
        let before = h.store.objects
        h.store.forgetCalls()
        h.setActive(false)
        func refuses(_ what: String, _ body: () async throws -> Void) async {
            do {
                try await body()
                XCTFail("\(what) worked on an inactive Mac")
            } catch {
                XCTAssertEqual(error as? EngineError, .sharingOnOtherMac, what)
            }
        }
        await refuses("create") { _ = try await h.engine.createShare(collection: "Rome", password: nil, allowsRAW: true) }
        await refuses("update") { try await h.engine.updateShare(id: share.id) }
        await refuses("stop") { try await h.engine.stopShare(id: share.id) }
        await refuses("test") { _ = try await h.engine.testShareStorage(h.settings, secret: nil) }
        // Also not by itself, for work that was there before.
        try await h.engine.deleteAssets(ids: [photo])
        try h.engine.catalog.requestShareStop(id: share.id)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(h.store.calls, [])
        XCTAssertEqual(h.store.objects, before)
        h.setActive(true)
        try await h.waitUntilGone(share.id)
    }

    func testAnAlbumHasOneLinkAndNeedsPhotosAndATestedStorage() async throws {
        try h.start()
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        func refusal(_ album: String) async -> EngineError? {
            do { _ = try await h.engine.createShare(collection: album, password: nil, allowsRAW: true) } catch { return error as? EngineError }
            return nil
        }
        let empty = await refusal("Nothing")
        XCTAssertEqual(empty, .nothingToShare("Nothing"))
        _ = try await h.share()
        let twice = await refusal("Rome")
        XCTAssertEqual(twice, .alreadyShared("Rome"))
        try await h.engine.changeConfig { $0.shareStorage?.isTested = false }
        let untested = await refusal("Rome")
        XCTAssertEqual(untested, .shareStorageNotTested)
        try await h.engine.changeConfig { $0.shareStorage = nil }
        let missing = await refusal("Rome")
        XCTAssertEqual(missing, .shareStorageMissing)
    }

    /// Without this link in the answer, the app would call it gone, and people could still open it.
    func testALinkThatCannotBeReadIsNoMissingLink() async throws {
        try h.start()
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        let share = try await h.share()
        try await h.engine.catalog.database.write { try $0.execute(sql: "UPDATE share SET linkKey = x'01'") }
        do {
            _ = try await h.engine.shares()
            XCTFail("the link \(share.id) is missing without a word")
        } catch { XCTAssertEqual(error as? EngineError, .shareUnreadable("Rome")) }
    }

    /// "People can download RAW files" is true only for a link that has some.
    func testTheSummarySaysWhetherThereAreRAWFiles() async throws {
        try h.start()
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        try h.add("B.RW2", Data(contentsOf: Fixtures.require(Fixtures.rw2)), to: "Oslo", size: .init(width: 6000, height: 4000))
        try h.add("C.RW2", Data(contentsOf: Fixtures.require(Fixtures.rw2)) + Data([0]), to: "Turin", size: .init(width: 6000, height: 4000))
        let photos = try await h.share(), raw = try await h.share("Oslo"), without = try await h.share("Turin", allowsRAW: false)
        XCTAssertEqual([photos.hasRAW, raw.hasRAW, without.hasRAW], [false, true, false])
    }

    // MARK: - The copy of the library data

    /// After a recovery only what this copy has can be stopped. Several changes go into one copy.
    func testALinkAndAStopGetACopyOfTheLibraryData() async throws {
        h = try ShareHarness(self, withBackups: true)
        h.hooks.snapshotDelay = .milliseconds(600)
        try h.start()
        try await h.base.importCard(h.base.makeCard(names: ["P1000001.RW2"]), into: h.engine, collections: ["Rome", "Oslo"])
        try await h.base.drain(h.engine)
        let catalog = h.engine.catalog
        func copies() throws -> Int { try catalog.allJobs().filter { $0.role == .snapshot && $0.destinationID == "hot" }.count }
        let before = try copies(), gate = Gate()
        h.store.beforePut { key in if key.hasSuffix("/list") { try await gate.wait() } }
        let rome = try await h.engine.createShare(collection: "Rome", password: nil, allowsRAW: false)
        let oslo = try await h.engine.createShare(collection: "Oslo", password: nil, allowsRAW: false)
        try await h.base.wait("the copy") { try copies() > before }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(try copies(), before + 1, "not one for each link or file")
        // People can open them from now on. Without another copy, a recovery would not know it.
        gate.open()
        for id in [rome.id, oslo.id] { try await h.waitUntilReady(id) }
        try await Task.sleep(for: .seconds(1))
        let open = try copies()
        XCTAssertGreaterThan(open, before + 1)
        try await h.engine.updateShare(id: rome.id)
        try await h.waitUntilReady(rome.id)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(try copies(), open, "an update of an open link is no reason")
        try await h.engine.stopShare(id: rome.id)
        try await h.base.wait("the copy after the stop") { try copies() == open + 1 }

        // The Mac is off before the copy is made: it comes after the next start.
        h.hooks.snapshotDelay = .seconds(600)
        try await h.restart()
        try h.add("New.jpg", ShareHarness.jpeg(shade: 0.4), to: "Turin")
        _ = try await h.engine.createShare(collection: "Turin", password: nil, allowsRAW: false)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(try copies(), open + 1)
        h.hooks.snapshotDelay = .milliseconds(100)
        try await h.restart()
        try await h.base.wait("the copy after the start") { try h.engine.catalog.allJobs().filter { $0.role == .snapshot && $0.destinationID == "hot" }.count > open + 1 }
    }

    /// Until there is a copy, a recovery would bring back a link that was stopped.
    func testAFailedCopyOfTheLibraryDataIsTriedAgainSoon() async throws {
        h = try ShareHarness(self, withBackups: true)
        let pauses = LockedList<Int>()
        h.hooks.snapshotDelay = .milliseconds(100)
        h.hooks.retryDelay = {
            pauses.append($0)
            return .milliseconds(50)
        }
        try h.start()
        try await h.base.importCard(h.base.makeCard(names: ["P1000001.RW2"]), into: h.engine, collections: ["Rome"])
        try await h.base.drain(h.engine)
        let catalog = h.engine.catalog, before = try catalog.allJobs().filter { $0.role == .snapshot }.count
        // The disk refuses the files of the copy.
        let staging = await h.engine.stagingStore.directory, aside = h.base.root.appendingPathComponent("aside")
        try FileManager.default.moveItem(at: staging, to: aside)
        try Data().write(to: staging)
        _ = try await h.share()
        try await h.base.wait("three tries") { pauses.values.count >= 3 }
        XCTAssertEqual(pauses.values.prefix(3), [0, 1, 2], "the pause does not grow")
        XCTAssertEqual(try catalog.allJobs().filter { $0.role == .snapshot }.count, before)
        try FileManager.default.removeItem(at: staging)
        try FileManager.default.moveItem(at: aside, to: staging)
        try await h.base.wait("the copy") { try catalog.allJobs().filter { $0.role == .snapshot }.count > before }
        try await h.base.wait("no copy is due") { await h.engine.engineState.shareSnapshotDue == nil }
    }

    /// The storage has the first list, and its answer gets lost: people can open the link, and Album does not know it.
    func testALostAnswerSaysThatPeopleMayOpenTheLink() async throws {
        h.hooks.retryDelay = { _ in .seconds(600) }
        try h.start()
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        let store = h.store
        store.beforePut { key in
            guard key.hasSuffix("/list") else { return }
            store.add(key)
            throw DestinationError.unreachable("no answer")
        }
        let share = try await h.engine.createShare(collection: "Rome", password: nil, allowsRAW: true)
        XCTAssertFalse(share.mayBeOpen, "nothing is there yet")
        try await h.waitForProblem(share.id, "The storage does not answer.")
        var now = try await h.summary(share.id)
        XCTAssertEqual([now.isOpen, now.mayBeOpen], [false, true])
        store.beforePut(nil)
        try await h.engine.updateShare(id: share.id)
        try await h.waitUntilReady(share.id)
        now = try await h.summary(share.id)
        XCTAssertEqual([now.isOpen, now.mayBeOpen], [true, false])
    }

    func testAFailureIsShownAndTriedAgain() async throws {
        try h.start()
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        h.store.fail(DestinationError.unreachable("connect to https://SHAREKEY@example.test failed"))
        let share = try await h.engine.createShare(collection: "Rome", password: nil, allowsRAW: true)
        try await h.waitForProblem(share.id, "The storage does not answer.")
        h.store.fail(nil)
        try await h.waitUntilReady(share.id)
    }
}

/// Holds every upload until the gate opens.
private final class HeldDestination: Destination {
    private let base: LocalFolderDestination
    private let gate: Gate
    /// Which objects wait at the gate, by name.
    private let holds: @Sendable (String) -> Bool
    var id: String { base.id }

    init(_ base: LocalFolderDestination, _ gate: Gate, holds: @escaping @Sendable (String) -> Bool = { _ in true }) {
        (self.base, self.gate, self.holds) = (base, gate, holds)
    }

    func upload(
        _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
        progress: @escaping @Sendable (TransferProgress) -> Void
    ) async throws {
        if holds(r.key) { try await gate.wait() }
        try await base.upload(r, resume: resume, saveResume: saveResume, progress: progress)
    }

    func verify(_ r: UploadRequest) async throws -> Bool { try await base.verify(r) }
    func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
        try await base.download(key: key, to: url, progress: progress)
    }
    func list(prefix: String) async throws -> [RemoteObject] { try await base.list(prefix: prefix) }
    func checkConnection() async throws { try await base.checkConnection() }
}
