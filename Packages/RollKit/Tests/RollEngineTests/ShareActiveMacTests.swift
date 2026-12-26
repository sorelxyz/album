import Foundation
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollSync
import Synchronization
import XCTest

/// Links on two Macs with one library. Only the active Mac may change what people see, and only a backup place can say which
/// one that is. A link that only one of the Macs knows is never forgotten: people can have it.
final class ShareActiveMacTests: XCTestCase {
    private let settings = ShareStorageSettings(
        endpoint: "https://s3.example.test", region: "r1", bucket: "album-shares", accessKeyID: "SHAREKEY")
    private let store = MemoryShareStore()

    @discardableResult
    private func open(_ mac: TestMac, change: (inout EngineTestHooks) -> Void = { _ in }) async throws -> Engine {
        let vault = mac.vault
        addTeardownBlock { try? vault.delete(account: Engine.shareSecretAccount) }
        let engine = try await mac.open {
            $0.sharing = ShareTestHooks(quickWith: store)
            change(&$0)
        }
        if await engine.shareStorage() == nil {
            let result = try await engine.testShareStorage(settings, secret: "share-secret-key")
            XCTAssertEqual(result.message, "Sharing works.")
        }
        return engine
    }

    private func link(_ mac: TestMac, _ photo: String, _ album: String) async throws -> ShareSummary {
        let engine = try XCTUnwrap(mac.engine)
        try await engine.addToCollection(assetIDs: [mac.id(photo)], name: album)
        return try await engine.createShare(collection: album, password: nil, allowsRAW: false)
    }

    private func summary(_ mac: TestMac, _ id: String) async throws -> ShareSummary? {
        try await mac.engine?.shares().first { $0.id == id }
    }

    private func waitUntilReady(_ mac: TestMac, _ id: String) async throws {
        try await mac.wait("the link") { try await summary(mac, id)?.state == .ready }
    }

    private func stop(_ mac: TestMac, _ id: String) async throws {
        try await mac.engine?.stopShare(id: id)
        try await mac.wait("the end of the link") { try await summary(mac, id) == nil }
        XCTAssertFalse(store.keys.contains { $0.contains(id) })
    }

    /// The news arrives: another Mac is the active one.
    private func hearTheNews(_ mac: TestMac) async throws {
        try await mac.wait("the news") {
            await mac.engine?.readLibraryInformation()
            return await mac.engine?.isActiveMac == false
        }
    }

    /// Whatever would go up now has the time for it.
    private func letItTry() async throws { try await Task.sleep(for: .milliseconds(500)) }

    /// What visitors would see of the link: its page and its list.
    private func written(_ id: String) -> [String] { store.puts.filter { $0.hasPrefix("s/\(id)/") && !$0.contains("/files/") } }

    // MARK: - Before a backup place answers

    /// The old Mac was off in the middle of an upload, and the user stopped this link on the new Mac.
    func testAStoppedLinkStaysClosedWhenTheOldMacStarts() async throws {
        for isSilent in [false, true] {
            let old = try OldLibrary(self), gate = Gate()
            try await old.update()
            try await open(old.mac)
            store.beforePut { key in if key.contains("/files/") { try await gate.wait() } }
            let share = try await link(old.mac, "P1010.JPG", "Rome")
            try await old.mac.wait("the upload") { gate.reached > 0 }
            try await old.copyCatalog()
            await old.mac.quit()
            store.beforePut(nil)

            let new = try old.newMac(self)
            try await open(new)
            try await new.recover(old.passphrase)
            try await new.settle()
            try await stop(new, share.id)
            await new.quit()
            store.forgetCalls()

            for cloud in old.clouds.all {
                if isSilent { cloud.isDown = true } else { cloud.slow(uploads: nil, lists: .milliseconds(300)) }
            }
            try await open(old.mac)
            if isSilent {
                try await letItTry()
                XCTAssertEqual(store.puts, [], "it went up before anybody said that this is the active Mac")
                try await old.mac.wait("the reason") { try await summary(old.mac, share.id)?.waits == .backupPlace }
                for cloud in old.clouds.all { cloud.isDown = false }
            }
            try await hearTheNews(old.mac)
            try await letItTry()
            XCTAssertEqual(store.puts, [], "silent: \(isSilent)")
            XCTAssertFalse(store.keys.contains { $0.contains(share.id) }, "the stopped link is open again, silent: \(isSilent)")
            let after = try await summary(old.mac, share.id)
            XCTAssertNil(after?.waits, "it does not wait for a place any more")
            await old.mac.quit()
        }
    }

    /// The Mac slept for a day: what the places said before that is old. The link goes on by itself when one answers.
    func testALinkWaitsAfterASleepUntilAPlaceAnswers() async throws {
        let old = try OldLibrary(self), slept = Mutex(Duration.zero)
        try await old.update()
        let engine = try await open(old.mac) {
            $0.timeAsleep = { slept.withLock { $0 } }
            // Nothing but the answer wakes the runner.
            $0.sharing.idle = .seconds(600)
        }
        let first = try await link(old.mac, "P1010.JPG", "Rome")
        try await waitUntilReady(old.mac, first.id)
        let photo = store.keys.filter { $0.hasPrefix("s/\(first.id)/files/") }
        XCTAssertEqual(photo.count, 2)
        for cloud in old.clouds.all { cloud.isDown = true }
        slept.withLock { $0 = .seconds(86_400) }
        store.forgetCalls()
        let second = try await link(old.mac, "P1011.JPG", "Lisbon")
        // The files of a deleted photo go. The new list of its link has to wait.
        try await engine.deleteAssets(ids: [old.mac.id("P1010.JPG")])
        try await old.mac.wait("the files to go", timeout: 10) { !store.keys.contains { photo.contains($0) } }
        try await letItTry()
        XCTAssertEqual(store.puts, [])
        XCTAssertTrue(store.keys.contains("s/\(first.id)/list"))
        try await old.mac.wait("the reason") { try await summary(old.mac, second.id)?.waits == .backupPlace }
        let shown = try await summary(old.mac, first.id)
        XCTAssertEqual(shown?.waits, .listOfPhotos, "the name of the deleted photo is still in the link, and nothing says so")

        for cloud in old.clouds.all { cloud.isDown = false }
        old.mac.clock.advance(days: 0.1)
        try await waitUntilReady(old.mac, second.id)
        try await old.mac.wait("the photo to leave") { try engine.catalog.deletedAssetsInShares().isEmpty }
        let after = try await summary(old.mac, first.id)
        XCTAssertNil(after?.waits)
        XCTAssertEqual(try engine.catalog.shareFiles(shareID: first.id), [])
    }

    /// The user takes the deletion back before a backup place answers. The link says that the photo left, and it can get it again.
    func testAPhotoThatIsRestoredDuringTheWaitLeftTheLink() async throws {
        let old = try OldLibrary(self), slept = Mutex(Duration.zero)
        try await old.update()
        let engine = try await open(old.mac) { $0.timeAsleep = { slept.withLock { $0 } } }
        let share = try await link(old.mac, "P1010.JPG", "Rome"), photo = try old.mac.id("P1010.JPG")
        try await waitUntilReady(old.mac, share.id)
        for cloud in old.clouds.all { cloud.isDown = true }
        slept.withLock { $0 = .seconds(86_400) }
        try await engine.addToCollection(assetIDs: [old.mac.id("P1011.JPG")], name: "Rome")
        try await engine.updateShare(id: share.id)
        try await engine.deleteAssets(ids: [photo])
        try await old.mac.wait("the files to go", timeout: 10) { !store.keys.contains { $0.contains("\(share.id)/files/") } }
        let shown = try await summary(old.mac, share.id)
        XCTAssertEqual(shown?.waits, .listOfPhotos, "an upload that waits says nothing about the photo")
        try await engine.restoreAssets(ids: [photo])
        for cloud in old.clouds.all { cloud.isDown = false }
        old.mac.clock.advance(days: 0.1)
        try await waitUntilReady(old.mac, share.id)
        let ready = try await summary(old.mac, share.id)
        XCTAssertEqual(ready?.changesSince, 1, "the link does not have the photo any more, and nothing says so")
        try await engine.updateShare(id: share.id)
        try await waitUntilReady(old.mac, share.id)
        XCTAssertEqual(store.keys.count { $0.contains("\(share.id)/files/") }, 4)
    }

    /// The storage for sharing does not answer either. When it does again, this Mac knows that another one is active.
    func testAMacThatIsNotActiveDeletesNoFileOfADeletedPhoto() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let (share, new) = try await linkOnBothMacs(old)
        await new.quit()
        for cloud in old.clouds.all { cloud.isDown = true }
        let engine = try await open(old.mac)
        store.fail(DestinationError.unreachable("offline"))
        try await engine.deleteAssets(ids: [old.mac.id("P1010.JPG")])
        try await old.mac.wait("the first try") { try engine.catalog.share(id: share.id)?.problem != nil }
        for cloud in old.clouds.all { cloud.isDown = false }
        try await hearTheNews(old.mac)
        store.fail(nil)
        try await letItTry()
        XCTAssertEqual(store.keys.count { $0.contains("\(share.id)/files/") }, 2)
    }

    // MARK: - Right before a list is written

    /// The old Mac runs, and nobody asked a backup place for an hour. Meanwhile the user stopped both links on the new Mac: one that
    /// goes up on the old Mac, and one that loses a photo there.
    func testAnOldAnswerIsAskedAgainBeforeEachList() async throws {
        XCTAssertLessThanOrEqual(ShareTestHooks().answerLasts, .seconds(60))
        for isUpload in [true, false] {
            let old = try OldLibrary(self), gate = Gate()
            try await old.update()
            let engine = try await open(old.mac) { $0.sharing.answerLasts = .milliseconds(1) }
            if isUpload { store.beforePut { key in if key.contains("/files/") { await gate.waitInAnyCase() } } }
            let share = try await link(old.mac, "P1010.JPG", "Rome")
            if isUpload {
                try await old.mac.wait("the upload") { gate.reached > 0 }
            } else {
                try await waitUntilReady(old.mac, share.id)
            }
            try await old.copyCatalog()

            let new = try old.newMac(self)
            try await open(new)
            try await new.recover(old.passphrase)
            try await new.settle()
            try await stop(new, share.id)
            await new.quit()
            store.forgetCalls()
            var isActive = await engine.isActiveMac
            XCTAssertTrue(isActive, "the old Mac heard it too early for this test")

            if isUpload {
                store.beforePut(nil)
                gate.open()
            } else {
                try await engine.deleteAssets(ids: [old.mac.id("P1010.JPG")])
            }
            try await old.mac.wait("the question") { await !engine.isActiveMac || !written(share.id).isEmpty }
            try await letItTry()
            XCTAssertEqual(written(share.id), [], "upload: \(isUpload)")
            XCTAssertFalse(store.keys.contains("s/\(share.id)/list"), "the stopped link is open again, upload: \(isUpload)")
            isActive = await engine.isActiveMac
            XCTAssertFalse(isActive)
            await old.mac.quit()
        }
    }

    /// The last question took some seconds: it ended less than a minute ago, and began before that. It is too old for a list, and
    /// too young for the usual rule. A new question follows, and the link does not wait for the one in an hour.
    func testAnAnswerThatWasLongOnItsWayIsAskedAgain() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let engine = try await open(old.mac)
        try await old.mac.settle()
        await engine.pretend(askedBefore: .seconds(62), readBefore: .seconds(57))
        let share = try await link(old.mac, "P1010.JPG", "Rome")
        try await old.mac.wait("the link", timeout: 10) { try await summary(old.mac, share.id)?.state == .ready }

        // Nobody said who is active, and no question is due: the wait ends by itself.
        await engine.holdLinks(for: .seconds(1))
        let next = try await link(old.mac, "P1011.JPG", "Lisbon")
        try await old.mac.wait("the reason") { try await summary(old.mac, next.id)?.waits == .backupPlace }
        try await old.mac.wait("the next link", timeout: 10) { try await summary(old.mac, next.id)?.state == .ready }
    }

    /// The places take the question and stay silent. A stop does not wait for them.
    func testAStopDoesNotWaitForAQuestion() async throws {
        for isUpload in [true, false] {
            let old = try OldLibrary(self), gate = Gate()
            try await old.update()
            let engine = try await open(old.mac) { $0.sharing.answerLasts = .milliseconds(1) }
            defer { for cloud in old.clouds.all { cloud.hangs = false } }
            let other = try await link(old.mac, "P1011.JPG", "Lisbon")
            try await waitUntilReady(old.mac, other.id)
            if isUpload { store.beforePut { key in if key.contains("/files/") { try await gate.wait() } } }
            let share = try await link(old.mac, "P1010.JPG", "Rome")
            if isUpload {
                try await old.mac.wait("the upload") { gate.reached > 0 }
            } else {
                try await waitUntilReady(old.mac, share.id)
            }
            try await old.mac.settle()
            for cloud in old.clouds.all { cloud.hangs = true }
            let hung = old.clouds.hot.hung
            if isUpload { gate.open() } else { try await engine.deleteAssets(ids: [old.mac.id("P1010.JPG")]) }
            try await old.mac.wait("the question") { old.clouds.hot.hung > hung }
            let asked = ContinuousClock.now
            try await stop(old.mac, share.id)
            try await stop(old.mac, other.id)
            XCTAssertLessThan(ContinuousClock.now - asked, .seconds(5), "upload: \(isUpload)")
            for cloud in old.clouds.all { cloud.hangs = false }
            store.beforePut(nil)
            await old.mac.quit()
        }
    }

    // MARK: - The news arrives

    /// This Mac hears that another one is active while an upload, or the list without a deleted photo, is on its way.
    func testRunningWorkEndsAtOnceWhenAnotherMacIsActive() async throws {
        for isUpload in [true, false] {
            let old = try OldLibrary(self), gate = Gate(), ended = Mutex(false)
            try await old.update()
            // Nothing but the news ends it.
            let engine = try await open(old.mac) { $0.sharing.watch = .seconds(600) }
            let share = try await link(old.mac, "P1010.JPG", "Rome")
            try await waitUntilReady(old.mac, share.id)
            let list = store.objects["s/\(share.id)/list"]
            let new = try old.newMac(self)
            try await open(new)
            try await new.recover(old.passphrase)
            try await new.settle()

            store.beforePut { key in
                guard isUpload ? key.contains("/files/") : key.hasSuffix("/list") else { return }
                do { try await gate.wait() } catch {
                    ended.withLock { $0 = true }
                    throw error
                }
            }
            if isUpload {
                _ = try await link(old.mac, "P1011.JPG", "Lisbon")
            } else {
                try await engine.deleteAssets(ids: [old.mac.id("P1010.JPG")])
            }
            try await old.mac.wait("the work") { gate.reached > 0 }
            store.forgetCalls()
            try await hearTheNews(old.mac)
            try await old.mac.wait("the end of the work", timeout: 5) { ended.withLock { $0 } }
            store.beforePut(nil)
            try await letItTry()
            XCTAssertEqual(store.calls, [], "it wrote more, upload: \(isUpload)")
            XCTAssertEqual(store.objects["s/\(share.id)/list"], list)
            await old.mac.quit()
        }
    }

    // MARK: - Use this Mac again

    /// The user makes a link on the old Mac after the new one took the library, and before the old one knows it.
    func testALinkThatOnlyThisMacKnowsStays() async throws {
        let old = try OldLibrary(self), new = try old.newMac(self), isSilent = Mutex(true), store = self.store
        try await old.update()
        let engine = try await open(old.mac) {
            $0.sharing.read = { url in
                guard url.query() != nil || !url.path().hasSuffix("/list") || !isSilent.withLock({ $0 }) else { throw URLError(.timedOut) }
                return try ShareVisitor(store: store).read(url)
            }
        }
        let both = try await link(old.mac, "P1012.JPG", "Both")
        try await waitUntilReady(old.mac, both.id)
        try await old.copyCatalog()
        let newEngine = try await open(new)
        try await new.recover(old.passphrase)
        try await new.settle()
        let mine = try await link(old.mac, "P1010.JPG", "Rome")
        try await waitUntilReady(old.mac, mine.id)
        try await hearTheNews(old.mac)
        do {
            try await engine.stopShare(id: mine.id)
            XCTFail("this Mac is not the active one")
        } catch { XCTAssertEqual(error as? EngineError, .notActiveMac(name: "New Mac")) }

        for turn in 1...2 {
            try await old.mac.settle()
            try await engine.takeOverLibrary()
            let shares = try await engine.shares()
            XCTAssertEqual(shares.map(\.id), [both.id, mine.id], "turn \(turn)")
            XCTAssertEqual(shares.last?.url, mine.url, "the link has another key")
            try await old.mac.wait("the first look") { try await summary(old.mac, mine.id)?.waits == .user }
            XCTAssertEqual(shares.last?.state, .failed("This link is from before your library moved. Update it or stop it."))
            if turn == 1 {
                XCTAssertEqual(shares.last?.isOpen, false)
                XCTAssertEqual(shares.last?.mayBeOpen, true, "nothing says that people can have it")
            }
            // The storage shows it to a visitor.
            isSilent.withLock { $0 = false }
            try await old.mac.wait("the look") { try await summary(old.mac, mine.id)?.isOpen == true }
            guard turn == 1 else { break }
            // The library goes to the new Mac once more, and back.
            try await old.mac.settle()
            try await old.copyCatalog()
            try await hearTheNews(new)
            try await newEngine.takeOverLibrary()
            try await new.settle()
            try await hearTheNews(old.mac)
        }
        for share in try await engine.shares() { try await stop(old.mac, share.id) }
        XCTAssertEqual(store.keys.filter { $0.hasPrefix("s/") }, [])
    }

    /// A new Mac makes a link before its claim is in a cloud. The old Mac went on meanwhile, so the claim is dropped.
    func testALinkFromBeforeALateClaimStays() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let oldEngine = try await old.mac.open()
        try await old.mac.settle()
        let before = Set(old.clouds.hot.names("library/"))
        for cloud in old.clouds.all { cloud.holdUploads { $0.hasPrefix("library/") && !before.contains($0) } }
        let new = try old.newMac(self), engine = try await open(new)
        try await new.recover(old.passphrase)
        let share = try await link(new, "P1010.JPG", "Rome")
        try await waitUntilReady(new, share.id)
        try await oldEngine.addToCollection(assetIDs: [old.mac.id("P1012.JPG")], name: "Work of the old Mac")
        try await old.copyCatalog()
        for cloud in old.clouds.all { cloud.holdUploads(nil) }
        new.clock.advance(days: 0.1)
        try await new.wait("the late claim") { await !engine.isActiveMac }
        try await new.wait("no open upload") { try !engine.catalog.hasOpenPhotoUploads() }

        try await engine.takeOverLibrary()
        XCTAssertEqual(try engine.catalog.search(SearchQuery(text: "Work of the old Mac")).count, 1)
        let kept = try await summary(new, share.id)
        XCTAssertEqual(kept?.url, share.url)
        try await new.wait("the look") { try await summary(new, share.id)?.waits == .user }
        // Its photo is deleted: the list goes, because this Mac does not know any more what is in it.
        try await engine.deleteAssets(ids: [new.id("P1010.JPG")])
        try await new.wait("the photo to leave") { try engine.catalog.deletedAssetsInShares().isEmpty }
        XCTAssertFalse(store.keys.contains("s/\(share.id)/list"))
        let closed = try await summary(new, share.id)
        XCTAssertEqual(closed?.state, .failed("This link is from before your library moved. Update it or stop it."))
        try await stop(new, share.id)
    }

    // MARK: - Stopped on the other Mac

    /// A link that both Macs have. The old Mac does not run any more when this returns.
    private func linkOnBothMacs(_ old: OldLibrary) async throws -> (share: ShareSummary, new: TestMac) {
        try await open(old.mac)
        let share = try await link(old.mac, "P1010.JPG", "Rome")
        try await waitUntilReady(old.mac, share.id)
        try await old.copyCatalog()
        await old.mac.quit()
        let new = try old.newMac(self)
        try await open(new)
        try await new.recover(old.passphrase)
        try await new.settle()
        return (share, new)
    }

    /// "Stop sharing" has no way back: the old address never opens again, whatever this Mac still knows of it.
    func testALinkThatWasStoppedOnTheOtherMacDoesNotComeBack() async throws {
        for isPhotoDeleted in [false, true] {
            let old = try OldLibrary(self)
            try await old.update()
            let (share, new) = try await linkOnBothMacs(old)
            try await stop(new, share.id)
            if isPhotoDeleted { try await new.engine?.deleteAssets(ids: [new.id("P1010.JPG")]) }
            try await new.copyCatalog()
            await new.quit()
            store.forgetCalls()

            let engine = try await open(old.mac)
            try await hearTheNews(old.mac)
            try await old.mac.settle()
            try await engine.takeOverLibrary()
            try await old.mac.wait("the link to go", timeout: 10) { try await engine.shares().isEmpty }
            XCTAssertEqual(store.puts, [], "photo deleted: \(isPhotoDeleted)")
            if !isPhotoDeleted {
                // The album is free for a new link, with a new address.
                let next = try await engine.createShare(collection: "Rome", password: nil, allowsRAW: false)
                try await waitUntilReady(old.mac, next.id)
                XCTAssertNotEqual(next.id, share.id)
            }
            XCTAssertFalse(store.keys.contains { $0.contains(share.id) })
            await old.mac.quit()
        }
    }

    /// The storage does not say whether the link still exists: it is offline, it refuses the list, or it refuses the key. The user
    /// presses "Update link" meanwhile.
    func testAnUpdateWaitsUntilTheStorageSaysThatTheLinkExists() async throws {
        let silent: [(name: String, set: (MemoryShareStore, Bool) -> Void)] = [
            ("offline", { $0.fail($1 ? DestinationError.unreachable("offline") : nil) }),
            ("no list", { $0.failLists($1 ? DestinationError.accessDenied : nil) }),
            ("wrong key", { $0.fail($1 ? DestinationError.authenticationFailed : nil) }),
        ]
        for (name, set) in silent {
            let old = try OldLibrary(self)
            try await old.update()
            let (share, new) = try await linkOnBothMacs(old)
            try await stop(new, share.id)
            try await new.copyCatalog()
            await new.quit()
            store.forgetCalls()

            var engine = try await open(old.mac)
            try await hearTheNews(old.mac)
            try await old.mac.settle()
            set(store, true)
            try await engine.takeOverLibrary()
            try await letItTry()
            let kept = try await summary(old.mac, share.id)
            XCTAssertEqual(kept?.waits, .look, name)
            try await engine.updateShare(id: share.id)
            try await letItTry()
            XCTAssertEqual(store.puts, [], name)
            // A restart forgets nothing of it.
            engine = try await open(old.mac)
            try await letItTry()
            let waiting = try await summary(old.mac, share.id)
            XCTAssertNotNil(waiting, "no answer is not an end, \(name)")
            XCTAssertEqual(store.puts, [], name)

            set(store, false)
            try await old.mac.wait("the link to go", timeout: 10) { try await engine.shares().isEmpty }
            XCTAssertEqual(store.puts, [], "the old address is open again, \(name)")
            await old.mac.quit()
        }
    }

    /// A public link that only the old Mac knows. It heard that the new Mac is active.
    private func linkOnTheOldMac(_ old: OldLibrary) async throws -> (share: ShareSummary, engine: Engine) {
        let new = try old.newMac(self)
        try await old.update()
        let engine = try await open(old.mac)
        try await engine.addToCollection(assetIDs: [old.mac.id("P1010.JPG")], name: "Rome")
        try await old.copyCatalog()
        try await open(new)
        try await new.recover(old.passphrase)
        try await new.settle()
        let share = try await engine.createShare(collection: "Rome", password: nil, allowsRAW: false)
        try await waitUntilReady(old.mac, share.id)
        try await hearTheNews(old.mac)
        try await old.mac.settle()
        return (share, engine)
    }

    /// The user stops the link while Album still looks for it, with an update that waits.
    func testAStopDoesNotWaitForTheLook() async throws {
        let old = try OldLibrary(self)
        let (share, engine) = try await linkOnTheOldMac(old)
        store.failLists(DestinationError.accessDenied)
        try await engine.takeOverLibrary()
        try await letItTry()
        try await engine.updateShare(id: share.id)
        let waiting = try await summary(old.mac, share.id)
        XCTAssertEqual(waiting?.waits, .look)
        try await engine.stopShare(id: share.id)
        try await old.mac.wait("the end of the list") { !store.keys.contains("s/\(share.id)/list") }
        let stopping = try await summary(old.mac, share.id)
        XCTAssertEqual(stopping?.state, .stopping)
        store.failLists(nil)
        try await old.mac.wait("the end of the link", timeout: 10) { try await engine.shares().isEmpty }
        XCTAssertFalse(store.keys.contains { $0.contains(share.id) })
    }

    /// The other side: the link is public, and only this Mac knows it. One wrong list of the storage does not end it.
    func testAPublicLinkThatOnlyThisMacKnowsCanBeUpdated() async throws {
        let old = try OldLibrary(self)
        let (share, engine) = try await linkOnTheOldMac(old)
        store.answerEmptyLists(1)
        try await engine.takeOverLibrary()
        try await old.mac.wait("the look") { try await summary(old.mac, share.id)?.waits == .user }
        let kept = try await summary(old.mac, share.id)
        XCTAssertEqual(kept?.collection, "Rome")
        XCTAssertTrue(store.keys.contains("s/\(share.id)/list"), "a look changed the link")

        store.forgetCalls()
        try await engine.addToCollection(assetIDs: [old.mac.id("P1011.JPG")], name: "Rome")
        try await engine.updateShare(id: share.id)
        try await waitUntilReady(old.mac, share.id)
        let updated = try await summary(old.mac, share.id)
        XCTAssertEqual(updated?.url, share.url)
        XCTAssertEqual(written(share.id).last, "s/\(share.id)/list")
        try await stop(old.mac, share.id)
    }

    /// The old Mac sent files of a link that the user stopped on the new Mac meanwhile. They are all that is left of it.
    func testFilesThatCameAfterTheStopDoNotKeepTheLink() async throws {
        let old = try OldLibrary(self), gate = Gate(), end = Gate(), files = Mutex(0)
        try await old.update()
        let engine = try await open(old.mac)
        try await engine.addToCollection(assetIDs: [old.mac.id("P1010.JPG"), old.mac.id("P1011.JPG")], name: "Rome")
        store.beforePut { key in
            guard key.contains("/files/") else { return }
            // Both files of the first photo go up. The third file is on its way during the stop, and the news ends the fourth one.
            switch files.withLock({ $0 += 1; return $0 }) {
            case 3: await gate.waitInAnyCase()
            case 4: try await end.wait()
            default: break
            }
        }
        let share = try await engine.createShare(collection: "Rome", password: nil, allowsRAW: false)
        try await old.mac.wait("the third file") { gate.reached > 0 }
        try await old.copyCatalog()
        let new = try old.newMac(self)
        try await open(new)
        try await new.recover(old.passphrase)
        try await new.settle()
        try await stop(new, share.id)
        try await new.copyCatalog()
        await new.quit()
        gate.open()
        try await old.mac.wait("the fourth file") { end.reached > 0 }
        XCTAssertTrue(store.keys.contains { $0.contains(share.id) })
        try await hearTheNews(old.mac)
        try await old.mac.settle()
        store.beforePut(nil)
        try await engine.takeOverLibrary()
        try await old.mac.wait("the link to go", timeout: 10) { try await engine.shares().isEmpty }
        XCTAssertFalse(store.keys.contains { $0.contains(share.id) }, "something of the stopped link is left")
        XCTAssertEqual(written(share.id), [])
    }

    /// The user stops a link on the old Mac, and the news that another Mac is active ends this work in the middle. The library that
    /// comes back calls the link ready.
    func testAStopInTheMiddleIsNotForgotten() async throws {
        let old = try OldLibrary(self)
        try await old.update()
        let (share, new) = try await linkOnBothMacs(old)
        try await new.copyCatalog()
        // It hears nothing for now.
        for cloud in old.clouds.all { cloud.isDown = true }
        let engine = try await open(old.mac)
        store.failDeletes(DestinationError.unreachable("offline"))
        try await engine.stopShare(id: share.id)
        try await old.mac.wait("the first try") { try await summary(old.mac, share.id)?.problem != nil }
        for cloud in old.clouds.all { cloud.isDown = false }
        try await hearTheNews(old.mac)
        store.failDeletes(nil)
        try await letItTry()
        XCTAssertTrue(store.keys.contains("s/\(share.id)/list"), "a Mac that is not active stops nothing")
        await new.quit()
        try await old.mac.settle()
        try await engine.takeOverLibrary()
        try await old.mac.wait("the end of the link", timeout: 10) { try await engine.shares().isEmpty }
        XCTAssertFalse(store.keys.contains { $0.contains(share.id) })
    }
}

private extension Engine {
    /// The last question began and ended so long ago.
    func pretend(askedBefore: Duration, readBefore: Duration) {
        recovery.understoodAt = .now - askedBefore
        recovery.informationReadAt = .now - readBefore
    }

    func holdLinks(for duration: Duration) { recovery.linksWaitUntil = .now + duration }
}
