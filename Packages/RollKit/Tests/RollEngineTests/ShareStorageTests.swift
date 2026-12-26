import Foundation
import RollCore
@testable import RollEngine
import RollShare
import RollSync
import Synchronization
import XCTest

/// The public bucket: never a backup place, its key only in the keychain, and "Test sharing" finds each mistake.
final class ShareStorageTests: XCTestCase {
    private var h: ShareHarness!

    override func setUpWithError() throws { h = try ShareHarness(self) }

    private func error(_ body: () async throws -> Void) async -> EngineError? {
        do { try await body() } catch { return error as? EngineError }
        return nil
    }

    // MARK: - Backup places

    func testTheSameBucketIsFoundHoweverItIsWritten() {
        let share = ShareStorageSettings(
            endpoint: "https://s3.us-east-va.io.cloud.ovh.us", region: "us-east-va", bucket: "my-photos", accessKeyID: "A")
        for endpoint in [
            "https://s3.us-east-va.io.cloud.ovh.us", "https://s3.us-east-va.io.cloud.ovh.us/", "HTTPS://S3.US-EAST-VA.IO.CLOUD.OVH.US",
            "s3.us-east-va.io.cloud.ovh.us", "http://s3.us-east-va.io.cloud.ovh.us:443", " https://s3.us-east-va.io.cloud.ovh.us ",
            "https://s3.us-east-va.perf.cloud.ovh.us", "https://my-photos.s3.us-east-va.io.cloud.ovh.us",
        ] {
            XCTAssertTrue(SharePlace.isSameBucket(endpoint, "my-photos", as: share), endpoint)
            XCTAssertTrue(SharePlace.isSameBucket(endpoint, "My-Photos ", as: share), endpoint)
            XCTAssertFalse(SharePlace.isSameBucket(endpoint, "my-photos-2", as: share), endpoint)
        }
        XCTAssertFalse(SharePlace.isSameBucket("https://s3.eu-central-1.amazonaws.com", "my-photos", as: share))
        XCTAssertFalse(SharePlace.isSameBucket(nil, nil, as: share))
    }

    func testABackupPlaceIsRefusedInBothDirections() async throws {
        let backup = DestinationSettings(
            id: "cold", kind: .s3, endpoint: "https://S3.example.test/", region: "r1", bucket: "Album-Shares", accessKeyID: "BACKUPKEY")
        h.base.config.shareStorage = nil
        h.base.config.destinations = [backup]
        try h.start()
        let refused = await error { _ = try await h.engine.testShareStorage(h.settings, secret: "SECRET") }
        XCTAssertEqual(refused, .shareStorageIsBackup)
        let none = await h.engine.shareStorage()
        XCTAssertNil(none)
        XCTAssertEqual(try h.vault.secret(account: Engine.shareSecretAccount), "share-secret-key", "a refused key was saved")
        // A key that also opens the backup is no key only for sharing.
        var sameKey = h.settings
        sameKey.bucket = "other"
        sameKey.accessKeyID = " BACKUPKEY "
        let key = await error { _ = try await h.engine.testShareStorage(sameKey, secret: "SECRET") }
        XCTAssertEqual(key, .invalidShareStorage("This key is for your backup. Make a key only for sharing."))
        XCTAssertEqual(h.store.calls, [], "a backup place was opened for a test")

        // A config that somebody changed by hand.
        let settings = h.settings
        try await h.engine.changeConfig { $0.shareStorage = settings }
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        let create = await error { _ = try await h.engine.createShare(collection: "Rome", password: nil, allowsRAW: true) }
        XCTAssertEqual(create, .shareStorageIsBackup)

        // The other way round: a new backup place in the public bucket, or with the key for sharing.
        try await h.engine.changeConfig { $0.destinations = [] }
        let destination = await error { try await h.engine.saveDestination(backup, secret: "B") }
        XCTAssertEqual(destination, .backupInShareStorage)
        var shareKey = backup
        shareKey.bucket = "my-backup"
        shareKey.accessKeyID = " SHAREKEY"
        let keyOfLinks = await error { try await h.engine.saveDestination(shareKey, secret: "B") }
        XCTAssertEqual(keyOfLinks, .invalidDestination("This key is for shared albums. Make another key for the backup."))
        let places = await h.engine.currentConfig.destinations
        XCTAssertEqual(places, [])
    }

    /// Two saves at once, one of each kind, for the same bucket or the same key: one of them has to lose.
    func testTwoSavesAtOnceNeverMakeOneBucketBoth() async throws {
        h.base.config.shareStorage = nil
        try h.start()
        let engine = h.engine!, settings = h.settings
        for (sameBucket, sharingFirst) in [(true, true), (true, false), (false, true), (false, false)] {
            try await engine.changeConfig { ($0.destinations, $0.shareStorage) = ([], nil) }
            let backup = DestinationSettings(
                id: "cold", kind: .s3, endpoint: settings.endpoint, region: "r1", bucket: sameBucket ? settings.bucket : "my-backup",
                accessKeyID: sameBucket ? "BACKUPKEY" : settings.accessKeyID)
            let gate = Gate()
            let lock = Task { await engine.withDestinationsLockHeld { try? await gate.wait() } }
            try await h.base.wait("the lock") { gate.reached > 0 }
            // Both are past their first look when the lock opens, in this order.
            let saveBackup: @Sendable () async throws -> Void = { try await engine.saveDestination(backup, secret: "B") }
            let saveSharing: @Sendable () async throws -> Void = { _ = try await engine.testShareStorage(settings, secret: "S") }
            let first = Task(operation: sharingFirst ? saveSharing : saveBackup)
            try await Task.sleep(for: .milliseconds(200))
            let second = Task(operation: sharingFirst ? saveBackup : saveSharing)
            try await Task.sleep(for: .milliseconds(200))
            gate.open()
            await lock.value
            _ = await first.result
            _ = await second.result
            let config = await engine.currentConfig
            XCTAssertEqual(
                config.destinations.count + (config.shareStorage == nil ? 0 : 1), 1,
                "same bucket: \(sameBucket), sharing first: \(sharingFirst)")
        }
    }

    // MARK: - Settings

    func testTheSecretKeyIsOnlyInTheKeychain() async throws {
        h.base.config.shareStorage = nil
        try h.start()
        let result = try await h.engine.testShareStorage(
            .init(endpoint: " S3.Example.test/ ", region: "r1", bucket: "album-shares ", accessKeyID: "SHAREKEY", publicAddress: ""),
            secret: " new-secret ")
        XCTAssertEqual(result, DestinationTestResult(ok: true, message: "Sharing works."))
        XCTAssertEqual(try h.vault.secret(account: Engine.shareSecretAccount), "new-secret")
        let config = try Data(contentsOf: h.base.config.configURL)
        XCTAssertNil(config.range(of: Data("new-secret".utf8)))
        let loaded = try EngineConfig.load(from: h.base.config.configURL).shareStorage
        XCTAssertEqual(loaded, .init(
            endpoint: "https://s3.example.test", region: "r1", bucket: "album-shares", accessKeyID: "SHAREKEY", isTested: true))
    }

    /// The good key and the address of every link stay when the new values do not work.
    func testAFailedTestChangesNothing() async throws {
        let store = h.store, status = StatusBox(), tried = LockedList<String>()
        h.hooks.store = { settings, secret in
            tried.append("\(settings.accessKeyID) \(secret)")
            return store
        }
        h.hooks.read = { url in
            var visitor = ShareVisitor(store: store)
            visitor.status = status.value
            return try visitor.read(url)
        }
        try h.start()
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        let share = try await h.share()
        try h.base.config.save(to: h.base.config.configURL)
        let before = try Data(contentsOf: h.base.config.configURL)
        status.set(404)
        var new = h.settings
        (new.accessKeyID, new.publicAddress) = ("NEWKEY", "https://photos.example.test")
        let result = try await h.engine.testShareStorage(new, secret: "new-secret")
        XCTAssertFalse(result.ok)
        XCTAssertEqual(tried.values.last, "NEWKEY new-secret", "the test has to use the new values")
        let storage = await h.engine.shareStorage()
        XCTAssertEqual(storage, h.settings)
        XCTAssertEqual(try h.vault.secret(account: Engine.shareSecretAccount), "share-secret-key")
        XCTAssertEqual(try Data(contentsOf: h.base.config.configURL), before)
        let same = try await h.summary(share.id)
        XCTAssertEqual(same.url, share.url)
        // Also the settings that work stay "tested": the storage can be away for an hour.
        let again = try await h.engine.testShareStorage(h.settings, secret: nil)
        XCTAssertFalse(again.ok)
        let still = await h.engine.shareStorage()
        XCTAssertEqual(still?.isTested, true)

        status.set(200)
        let works = try await h.engine.testShareStorage(new, secret: "new-secret")
        XCTAssertTrue(works.ok)
        XCTAssertEqual(try h.vault.secret(account: Engine.shareSecretAccount), "new-secret")
        let moved = try await h.summary(share.id)
        XCTAssertTrue(moved.url.absoluteString.hasPrefix("https://photos.example.test/s/\(share.id)/"))
    }

    /// The key of settings that could not be saved would not fit the ones that stay.
    func testAKeyIsNotSavedWithoutItsSettings() async throws {
        try h.start()
        let config = h.base.config.configURL
        try? FileManager.default.removeItem(at: config)
        try FileManager.default.createDirectory(at: config.appending(path: "in the way"), withIntermediateDirectories: true)
        var new = h.settings
        new.accessKeyID = "NEWKEY"
        let engine = h.engine!, settings = new
        do {
            _ = try await engine.testShareStorage(settings, secret: "new-secret")
            XCTFail("the config cannot be written")
        } catch {}
        XCTAssertEqual(try h.vault.secret(account: Engine.shareSecretAccount), "share-secret-key")
        let storage = await engine.shareStorage()
        XCTAssertEqual(storage, h.settings)
    }

    func testANewStorageNeedsItsSecretKey() async throws {
        h.base.config.shareStorage = nil
        try h.vault.delete(account: Engine.shareSecretAccount)
        try h.start()
        let refused = await error { _ = try await h.engine.testShareStorage(h.settings, secret: "  ") }
        XCTAssertEqual(refused, .invalidShareStorage("Enter the secret key."))
        XCTAssertEqual(h.store.calls, [])
    }

    func testAConfigWithoutSharingStillLoads() throws {
        h.base.config.shareStorage = nil
        try h.base.config.save(to: h.base.config.configURL)
        XCTAssertNil(try EngineConfig.load(from: h.base.config.configURL).shareStorage)
        let old = Data(#"{"endpoint":"https://e.test","region":"r","bucket":"b","accessKeyID":"a"}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(ShareStorageSettings.self, from: old).isTested, false)
    }

    func testWhatIsNoAddressIsRefused() async throws {
        try h.start()
        for change: (inout ShareStorageSettings) -> Void in [
            { $0.endpoint = "" }, { $0.endpoint = "http://s3.example.test" }, { $0.endpoint = "https://s3.example.test/bucket" },
            { $0.region = " " }, { $0.bucket = "" }, { $0.bucket = "a/b" }, { $0.bucket = "Album" }, { $0.accessKeyID = "" },
            { $0.publicAddress = "http://photos.example.test" }, { $0.publicAddress = "https://photos.example.test/?a=b" },
            { $0.publicAddress = "https://photos.example.test/#a" }, { $0.publicAddress = "https://me:pw@photos.example.test" },
        ] {
            var settings = h.settings
            change(&settings)
            let refused = await error { _ = try await h.engine.testShareStorage(settings, secret: "x") }
            guard case .invalidShareStorage? = refused else { return XCTFail("\(settings) was taken") }
        }
    }

    func testThePublicAddress() {
        var settings = h.settings
        XCTAssertEqual(SharePlace.publicAddress(settings), "https://album-shares.s3.example.test")
        settings.bucket = "album.shares"
        XCTAssertEqual(SharePlace.publicAddress(settings), "https://s3.example.test/album.shares")
        settings.publicAddress = "https://photos.example.test/x"
        XCTAssertEqual(SharePlace.publicAddress(settings), "https://photos.example.test/x")
    }

    /// Files in a Local Zone cannot be public one by one, and every key of the project opens every bucket there.
    func testALocalZoneIsRefused() async throws {
        try h.start()
        for (endpoint, region) in [
            ("https://s3.us-east-lz-nyc-a.cloud.ovh.us", "us-east-lz-nyc-a"), ("s3.us-west-lz-sea-a.cloud.ovh.us/", "us-west"),
            ("https://s3.us-east-va.io.cloud.ovh.us", "US-EAST-LZ-NYC-A"),
        ] {
            var settings = h.settings
            (settings.endpoint, settings.region) = (endpoint, region)
            XCTAssertTrue(settings.isInLocalZone, endpoint)
            let refused = await error { _ = try await h.engine.testShareStorage(settings, secret: "x") }
            XCTAssertEqual(refused, .invalidShareStorage("Sharing does not work in a Local Zone, so make the bucket in another region."))
        }
        for endpoint in ["https://s3.us-east-va.io.cloud.ovh.us", "https://s3.gra.io.cloud.ovh.net", "https://my-lz-files.example.test"] {
            var settings = h.settings
            (settings.endpoint, settings.region) = (endpoint, "gra")
            XCTAssertFalse(settings.isInLocalZone, endpoint)
        }
    }

    func testAPlaceWithLinksStaysAndItsAddressCanChange() async throws {
        try h.start()
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        let share = try await h.share()
        XCTAssertEqual(share.bucket, ShareBucket(endpoint: "https://s3.example.test", region: "r1", bucket: "album-shares"))
        var other = h.settings
        other.bucket = "another-bucket"
        let refused = await error { _ = try await h.engine.testShareStorage(other, secret: "x") }
        XCTAssertEqual(refused, .shareStorageInUse("album-shares"))
        XCTAssertEqual(
            refused?.localizedDescription,
            "Your links are in the bucket “album-shares”. Enter this bucket again, or stop the links first.")
        XCTAssertEqual(try h.vault.secret(account: Engine.shareSecretAccount), "share-secret-key")
        // The right bucket at another endpoint: "Enter this bucket again" would be about the wrong field.
        other = h.settings
        other.endpoint = "https://s3.other.test"
        let moved = await error { _ = try await h.engine.testShareStorage(other, secret: "x") }
        XCTAssertEqual(
            moved?.localizedDescription,
            "Your links use the endpoint “https://s3.example.test”. Enter this endpoint again, or stop the links first.")
        var address = h.settings
        address.publicAddress = "https://photos.example.test/"
        let result = try await h.engine.testShareStorage(address, secret: nil)
        XCTAssertTrue(result.ok)
        let changed = try await h.summary(share.id)
        XCTAssertEqual(changed.url.absoluteString, "https://photos.example.test/s/\(share.id)/index.html#\(try XCTUnwrap(share.url.fragment))")
        // A new Mac finds this address again.
        XCTAssertEqual(changed.bucket?.publicAddress, "https://photos.example.test")
        try await h.engine.stopShare(id: share.id)
        try await h.waitUntilGone(share.id)
    }

    /// A new Mac has the links from the copy of the library data, and no storage for them.
    func testLinksWithoutAStorageNameTheirBucket() async throws {
        try h.start()
        try h.add("A.jpg", ShareHarness.jpeg(shade: 0.1))
        let share = try await h.share()
        try await h.engine.changeConfig { $0.shareStorage = nil }
        try await h.engine.stopShare(id: share.id)
        try await h.waitForProblem(share.id, "The settings do not have the bucket of this link. Enter its key there.")
        let waiting = try await h.summary(share.id)
        XCTAssertEqual(waiting.bucket?.bucket, "album-shares")
        let result = try await h.engine.testShareStorage(h.settings, secret: "share-secret-key")
        XCTAssertTrue(result.ok)
        try await h.waitUntilGone(share.id)
        XCTAssertEqual(h.store.keys, [])
    }

    // MARK: - Test sharing

    private func test(
        publicAddress: String? = nil, limit: Duration = .seconds(60), _ change: (inout ShareVisitor) -> Void = { _ in }
    ) async -> DestinationTestResult {
        var visitor = ShareVisitor(store: h.store), settings = h.settings
        settings.publicAddress = publicAddress
        visitor.address = publicAddress
        change(&visitor)
        let fixed = visitor
        return await ShareStorageTest(
            settings: settings, store: h.store, read: { try fixed.read($0) }, settle: .milliseconds(1), limit: limit).run()
    }

    func testAGoodStoragePassesAndKeepsNothing() async {
        let result = await test()
        XCTAssertEqual(result, DestinationTestResult(ok: true, message: "Sharing works."))
        XCTAssertEqual(h.store.keys, [])
        XCTAssertEqual(h.store.puts.count, 1)
    }

    /// Every sentence says what to do. Only a person who typed a public address is told to empty the field.
    func testEachMistakeHasItsSentence() async {
        let own = "https://photos.example.test", changed = "Something changes the files on the way. "
        let mistakes: [(own: String?, empty: String?, (inout ShareVisitor) -> Void)] = [
            ("This address does not show the bucket. Check the bucket and the region, or empty “Public address”.",
             "The key may not upload public files. Import the policy file again.", { $0.status = 403 }),
            ("The key may not upload public files. Import the policy file again.", nil, { $0.status = 403; $0.isPublic = false }),
            ("This address does not show the bucket. Check the bucket and the region, or empty “Public address”.",
             "This address does not show the bucket. Check the bucket and the region.", { $0.status = 404 }),
            ("This address does not show the bucket. Check the bucket and the region, or empty “Public address”.",
             "This address does not show the bucket. Check the bucket and the region.", { $0.body = Data("hello".utf8) }),
            ("The storage does not answer now. Test again in some minutes.",
             "The storage does not answer now. Test again in some minutes.", { $0.status = 500 }),
            ("The public address leads to another address. Enter the last address of that chain.",
             "This address does not show the bucket. Check the bucket and the region.", { $0.leadsAway = true; $0.status = 301 }),
            (changed + "Empty “Public address”, then test again.", changed + "Check the endpoint, then test again.",
             { $0.added = Data("<script>".utf8) }),
            (changed + "Empty “Public address”, then test again.", changed + "Check the endpoint, then test again.",
             { $0.type = "application/octet-stream" }),
            (changed + "Empty “Public address”, then test again.", changed + "Check the endpoint, then test again.", { $0.type = nil }),
            ("Everybody can list the files in this bucket. Make the bucket itself private.",
             "Everybody can list the files in this bucket. Make the bucket itself private.", { $0.isListed = true }),
            ("Everybody can list the files in this bucket. Make the bucket itself private.",
             "Everybody can list the files in this bucket. Make the bucket itself private.", { $0.isListedOnlyAtTheEndpoint = true }),
            ("People can still open a file that Album deleted. Turn off the cache of the public address.",
             "People can still open a file that Album deleted. Test again in some minutes.", { $0.cached = true }),
            ("This address does not exist. Check the endpoint, or empty “Public address”.",
             "This address does not exist. Check the endpoint.", { $0.error = URLError(.cannotFindHost) }),
            ("This address has no valid certificate. Empty “Public address” to use the address of the bucket.",
             "This address has no valid certificate. Check the endpoint.", { $0.error = URLError(.serverCertificateUntrusted) }),
            ("This Mac is not connected to the internet. Connect it, then test again.",
             "This Mac is not connected to the internet. Connect it, then test again.", { $0.error = URLError(.notConnectedToInternet) }),
            ("The storage does not answer now. Test again in some minutes.",
             "The storage does not answer now. Test again in some minutes.", { $0.error = URLError(.timedOut) }),
        ]
        for (withAddress, without, change) in mistakes {
            for (address, sentence) in [(own, withAddress), (nil, without)] {
                guard let sentence else { continue }
                let result = await test(publicAddress: address, change)
                XCTAssertEqual(result, DestinationTestResult(ok: false, message: sentence), "address: \(address ?? "none")")
                XCTAssertEqual(h.store.keys, [], "the test page stayed after: \(sentence)")
                if address == nil { XCTAssertFalse(result.message.contains("Public address"), result.message) }
            }
        }
    }

    /// Can everybody list the bucket? A storage that does not answer this said nothing, and that is no pass.
    func testAListThatGetsNoAnswerIsNoPass() async {
        let own = "https://photos.example.test", noAnswer = "The storage does not answer now. Test again in some minutes."
        let hosts = ["photos.example.test", "album-shares.s3.example.test", "s3.example.test"]
        for silent in hosts {
            let address = silent == hosts[0] ? own : nil
            for status in [429, 500, 503] {
                let result = await test(publicAddress: address) { $0.listStatus = { $0 == silent ? status : nil } }
                XCTAssertEqual(result, DestinationTestResult(ok: false, message: noAnswer), "\(status) at \(silent)")
            }
            let result = await test(publicAddress: address) {
                $0.listStatus = { if $0 == silent { throw URLError(.timedOut) } else { nil } }
            }
            XCTAssertEqual(result, DestinationTestResult(ok: false, message: noAnswer), "no answer at \(silent)")
        }
        // Not every storage has both addresses of a bucket. The other one says it then.
        let one = await test(publicAddress: own) {
            $0.listStatus = { if $0 == hosts[1] { throw URLError(.cannotFindHost) } else { nil } }
        }
        XCTAssertTrue(one.ok, one.message)
        let none = await test(publicAddress: own) {
            $0.listStatus = { if $0 != hosts[0] { throw URLError(.cannotFindHost) } else { nil } }
        }
        XCTAssertEqual(none, DestinationTestResult(ok: false, message: noAnswer))
        XCTAssertEqual(h.store.keys, [])
    }

    func testMistakesOfTheKeyAndTheBucket() async {
        func message(_ error: any Error, _ change: (inout ShareVisitor) -> Void = { _ in }) async -> String {
            h.store.fail(error)
            defer { h.store.fail(nil) }
            return await test(change).message
        }
        let noBucket = "There is no bucket with this name in this region. Check the bucket, the region and the endpoint."
        var said = await message(DestinationError.authenticationFailed)
        XCTAssertEqual(said, "The storage refused the key. Check both keys, then import the policy file again.")
        for detail in ["NoSuchBucket: x", "InvalidBucketName: x"] {
            said = await message(DestinationError.misconfigured(detail))
            XCTAssertEqual(said, noBucket)
        }
        // A wrong region: the storage answers, with an error that is about it.
        for detail in ["AuthorizationHeaderMalformed: the region is wrong", "PermanentRedirect: x", "IllegalLocationConstraintException: x"] {
            said = await message(DestinationError.unreachable(detail))
            XCTAssertEqual(said, noBucket)
        }
        said = await message(DestinationError.unreachable("connect timed out"))
        XCTAssertEqual(said, "The storage does not answer now. Test again in some minutes.")
        said = await message(DestinationError.unreachable("no such host")) { $0.error = URLError(.cannotFindHost) }
        XCTAssertEqual(said, "This address does not exist. Check the endpoint.")

        h.store.beforePut { _ in throw DestinationError.authenticationFailed }
        said = await test().message
        XCTAssertEqual(said, "The key may not upload public files. Import the policy file again.")
        h.store.beforePut(nil)

        h.store.failDeletes(DestinationError.authenticationFailed)
        said = await test().message
        XCTAssertEqual(said, "The key may not delete files. Import the policy file again.")
        h.store.failDeletes(DestinationError.locked(until: nil))
        said = await test().message
        XCTAssertEqual(said, "The storage keeps deleted files. Make a new bucket without Object Lock and versioning.")
        h.store.failDeletes(nil)
        h.store.keepFiles(true)
        said = await test().message
        XCTAssertEqual(said, "The storage keeps deleted files. Make a new bucket without Object Lock and versioning.")
    }

    /// The key may delete a file by its name, and no version of it. The policy file is right, and the bucket is not.
    func testABucketThatKeepsVersionsIsNamedAndNotTheKey() async {
        h.store.keepVersions(true)
        let said = await test().message
        XCTAssertEqual(said, "The storage keeps deleted files. Make a new bucket without Object Lock and versioning.")
    }

    func testATestThatDoesNotEndSaysSo() async {
        let gate = Gate()
        h.store.beforePut { _ in try await gate.wait() }
        let result = await test(limit: .milliseconds(200))
        XCTAssertEqual(result, DestinationTestResult(ok: false, message: "The test did not end. Test again."))
    }

    func testABucketWithOtherFilesIsRefusedUntouched() async {
        h.store.add("catalog/roll-1.sqlite.age")
        let result = await test()
        XCTAssertEqual(result.message, "This bucket has other files. Make a new bucket only for sharing.")
        XCTAssertEqual(h.store.keys, ["catalog/roll-1.sqlite.age"])
        XCTAssertEqual(h.store.puts, [])
    }

    private final class StatusBox: Sendable {
        private let state = Mutex(200)
        var value: Int { state.withLock { $0 } }
        func set(_ value: Int) { state.withLock { $0 = value } }
    }
}
