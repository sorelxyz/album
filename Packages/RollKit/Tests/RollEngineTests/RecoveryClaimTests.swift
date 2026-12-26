import Foundation
import GRDB
@testable import RollCore
@testable import RollCrypto
@testable import RollEngine
@testable import RollSync
import Synchronization
import XCTest

/// When a new Mac may say in a cloud that it is the active one (`Engine+LateClaim.swift`).
final class RecoveryClaimTests: XCTestCase {
    /// Runs a step in the middle of the upload of library information.
    private struct StoppedUpload: Destination, RootChecking {
        let inner: any Destination
        let step: @Sendable (_ key: String) async throws -> Void
        var id: String { inner.id }

        func upload(
            _ r: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
            progress: @escaping @Sendable (TransferProgress) -> Void
        ) async throws {
            if r.key.hasPrefix(LibraryInformation.prefix) { try await step(r.key) }
            try await inner.upload(r, resume: resume, saveResume: saveResume, progress: progress)
        }

        func verify(_ r: UploadRequest) async throws -> Bool { try await inner.verify(r) }
        func download(key: String, to url: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
            try await inner.download(key: key, to: url, progress: progress)
        }
        func list(prefix: String) async throws -> [RemoteObject] { try await inner.list(prefix: prefix) }
        func checkConnection() async throws { try await inner.checkConnection() }
        func delete(key: String) async throws { try await inner.delete(key: key) }
        func rootExists() async throws -> Bool { try await (inner as? any RootChecking)?.rootExists() ?? true }
    }

    /// Two Macs with one library: the new one has it back and its claim did not leave yet.
    private func prepare() async throws -> (old: OldLibrary, before: Set<String>) {
        let old = try OldLibrary(self)
        try await old.update()
        try await old.mac.open()
        try await old.mac.settle()
        return (old, Set(old.clouds.hot.names("library/")))
    }

    private func workOnTheOldMac(_ old: OldLibrary) async throws {
        let engine = try XCTUnwrap(old.mac.engine)
        try await engine.addToCollection(assetIDs: [old.mac.id("P1012.JPG")], name: "Work of the old Mac")
        try await old.copyCatalog()
    }

    /// The claim is dropped: it is in no cloud, and the old Mac is the active one.
    private func assertDropped(_ new: TestMac, _ old: OldLibrary, before: Set<String>) async throws {
        let engine = try XCTUnwrap(new.engine)
        try await new.wait("the news") { await !engine.isActiveMac }
        try await new.wait("no open upload") { try !engine.catalog.allJobs().contains { $0.role == .library && $0.isOpen } }
        for cloud in old.clouds.all { XCTAssertEqual(Set(cloud.names("library/")), before, cloud.id) }
    }

    /// The power goes while the claim leaves. Days later the Mac starts again: the row still says that the upload runs, and the old
    /// Mac went on with the library.
    func testAClaimThatWasCutOffIsCheckedAgain() async throws {
        let (old, before) = try await prepare()
        let new = try old.newMac(self)
        let image = old.clouds.root.appendingPathComponent("image", isDirectory: true)
        let source = new.root, running = Mutex<Engine?>(nil), isTaken = Mutex(false)
        new.wrap = { inner in
            StoppedUpload(inner: inner) { key in
                // Nothing writes to the catalog while its files are copied.
                try await running.withLock { $0 }?.catalog.database.barrierWriteWithoutTransaction { db in
                    let isLeaving = try Bool.fetchOne(
                        db, sql: "SELECT EXISTS (SELECT 1 FROM uploadJob WHERE remoteKey = ? AND status = 'uploading')", arguments: [key])
                    guard isLeaving == true, !isTaken.withLock({ $0 }) else { return }
                    try FileManager.default.copyItem(at: source, to: image)
                    isTaken.withLock { $0 = true }
                }
                throw DestinationError.unreachable("the power is gone")
            }
        }
        let first = try await new.open()
        running.withLock { $0 = first }
        try await new.recover(old.passphrase)
        try await new.wait("the claim on its way") { isTaken.withLock { $0 } }
        await new.quit()
        running.withLock { $0 = nil }
        try FileManager.default.removeItem(at: source)
        try FileManager.default.copyItem(at: image, to: source)

        try await workOnTheOldMac(old)
        new.wrap = { $0 }
        new.clock.advance(days: 3)
        let engine = try await new.open(start: false)
        XCTAssertTrue(try engine.catalog.allJobs().contains { $0.role == .library && $0.status == .uploading })
        await engine.start()
        try await assertDropped(new, old, before: before)
    }

    /// The Mac sleeps in the middle of the check, for a day. What the clouds said before that is old.
    func testACheckFromBeforeASleepDoesNotCount() async throws {
        let (old, before) = try await prepare()
        for cloud in old.clouds.all { cloud.holdUploads { $0.hasPrefix("library/") && !before.contains($0) } }
        let new = try old.newMac(self)
        let slept = Mutex(Duration.zero)
        let engine = try await new.open { $0.timeAsleep = { slept.withLock { $0 } } }
        try await new.recover(old.passphrase)
        try await new.wait("a claim on its way") { try engine.catalog.allJobs().contains { $0.role == .library && $0.attempts > 0 } }
        try await workOnTheOldMac(old)
        let work = try XCTUnwrap(old.clouds.hot.names("catalog/").last)
        // The first list is from before the work of the old Mac; then the Mac sleeps.
        let lists = Mutex<[String: Int]>([:])
        for cloud in old.clouds.all {
            let id = cloud.id
            cloud.refuseLists { prefix in
                guard prefix == "catalog/" else { return false }
                lists.withLock { $0[id, default: 0] += 1 }
                return false
            }
            cloud.hideFromLists { key in
                guard key == work, lists.withLock({ $0[id] == 1 }) else { return false }
                slept.withLock { $0 = .seconds(86_400) }
                return true
            }
            cloud.holdUploads(nil)
        }
        new.clock.advance(days: 1)
        try await assertDropped(new, old, before: before)
        XCTAssertEqual(slept.withLock { $0 }, .seconds(86_400), "a check saw the list from before")
    }

    /// Cloud copy 2 is away during the recovery, and it alone has the last work of the old Mac. The recovery goes on, and Album names
    /// the place. When the place is back, Album says what is there, and changes nothing.
    func testAPlaceThatWasSilentCanHaveNewerWork() async throws {
        for hasNewerWork in [true, false] {
            let (old, _) = try await prepare()
            if hasNewerWork {
                old.clouds.hot.isDown = true
                let oldEngine = try XCTUnwrap(old.mac.engine)
                try await oldEngine.addToCollection(assetIDs: [old.mac.id("P1012.JPG")], name: "Work of the old Mac")
                let copies = old.clouds.cold.names("catalog/").count
                try await oldEngine.runCatalogBackup()
                try await old.mac.wait("the copy in cloud copy 2") { old.clouds.cold.names("catalog/").count == copies + 1 }
                await old.mac.quit()
                old.clouds.hot.isDown = false
            }
            let work = try XCTUnwrap(old.clouds.cold.names("catalog/").last)
            old.clouds.cold.isDown = true
            let new = try old.newMac(self)
            var engine = try await new.open()
            try await new.recover(old.passphrase)
            try await new.wait("the claim in cloud copy 1") { try engine.catalog.libraryRow()?.mustClaim == false }
            var message = await engine.recoveryStatus().message
            // Fill in also says that the place does not answer.
            XCTAssertTrue(try XCTUnwrap(message).hasSuffix(Engine.unheardMessage("Cloud copy 2")), message ?? "")
            // It is still silent after a restart.
            engine = try await new.open()
            await engine.tendLibrary()
            message = await engine.recoveryStatus().message
            // Fill in also says that the place does not answer.
            XCTAssertTrue(try XCTUnwrap(message).hasSuffix(Engine.unheardMessage("Cloud copy 2")), message ?? "")

            old.clouds.cold.isDown = false
            await engine.tendLibrary()
            try await new.settle()
            message = await engine.recoveryStatus().message
            let date = try XCTUnwrap(RemoteKeys.snapshotDate(work))
            XCTAssertEqual(message, hasNewerWork ? Engine.newerWorkMessage(name: "Old Mac", place: "Cloud copy 2", date: date) : nil)
            if hasNewerWork {
                XCTAssertTrue(try XCTUnwrap(message).hasPrefix("“Old Mac” saved newer work in Cloud copy 2 on "), message ?? "")
            }
            let isActive = await engine.isActiveMac
            XCTAssertTrue(isActive)
            XCTAssertEqual(try engine.catalog.search(SearchQuery(text: "Work of the old Mac")).count, 0)
            XCTAssertEqual(old.clouds.cold.names(work), [work])
            await new.quit()
        }
    }

    /// One place takes the claim. The other one was away and gets it later, also after new work of the old Mac: it counts already.
    func testAClaimThatArrivedGoesToEveryPlace() async throws {
        let (old, before) = try await prepare()
        old.clouds.cold.holdUploads { $0.hasPrefix("library/") && !before.contains($0) }
        let new = try old.newMac(self)
        let engine = try await new.open()
        try await new.recover(old.passphrase)
        try await new.wait("the claim in one place") { old.clouds.hot.names("library/").count == before.count + 1 }
        old.clouds.cold.holdUploads(nil)
        new.clock.advance(days: 0.1)
        try await new.settle()
        XCTAssertEqual(old.clouds.hot.names("library/"), old.clouds.cold.names("library/"))
        let isActive = await engine.isActiveMac
        XCTAssertTrue(isActive)
    }
}
