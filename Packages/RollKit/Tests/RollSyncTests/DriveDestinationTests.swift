import Foundation
import Synchronization
import XCTest
@testable import RollSync

/// Folders that play mounted disks.
final class FakeVolumes: VolumeFinding, Sendable {
    func areOnOneDisk(_ a: DriveVolume, _ b: DriveVolume) -> Bool { a.id == b.id }
    func isDiskImage(_ volume: DriveVolume) -> Bool { false }
    func mountChanges() -> UInt64 { 0 }
    private struct State {
        var mounted: [String: DriveVolume] = [:]
        /// After this many lookups by id, the disk is gone.
        var lookupsLeft: Int?
    }
    private let state = Mutex(State())

    func mount(_ volume: DriveVolume) { state.withLock { $0.mounted[volume.id] = volume } }
    func unmount(_ id: String) { state.withLock { $0.mounted[id] = nil } }
    /// The disk goes away after the next `count` lookups.
    func unmountAfter(lookups count: Int) { state.withLock { $0.lookupsLeft = count } }

    func volume(id: String) -> DriveVolume? {
        state.withLock { s in
            if let left = s.lookupsLeft {
                if left == 0 { s.mounted = [:] } else { s.lookupsLeft = left - 1 }
            }
            return s.mounted[id]
        }
    }

    func volume(containing folder: URL) -> DriveVolume? {
        // The nearest folder that exists, without links: like `statfs`.
        var path = folder.path
        while !FileManager.default.fileExists(atPath: path), path != "/" {
            path = (path as NSString).deletingLastPathComponent
        }
        guard let real = realpath(path, nil) else { return nil }
        defer { free(real) }
        let resolved = String(cString: real)
        return state.withLock { s in
            s.mounted.values.first { volume in
                guard let root = realpath(volume.url.path, nil) else { return false }
                defer { free(root) }
                let base = String(cString: root)
                return resolved == base || resolved.hasPrefix(base + "/")
            }
        }
    }
}

final class DriveDestinationTests: XCTestCase {
    private var directory: URL!
    /// Plays `/Volumes`.
    private var mounts: URL!
    private var volumes: FakeVolumes!
    private var photos: DriveVolume!

    override func setUpWithError() throws {
        directory = try TestFiles.makeTempDirectory()
        mounts = directory.appendingPathComponent("Volumes", isDirectory: true)
        volumes = FakeVolumes()
        photos = DriveVolume(id: "UUID-1", name: "Photos", url: mounts.appendingPathComponent("Photos", isDirectory: true))
        try FileManager.default.createDirectory(at: photos.url, withIntermediateDirectories: true)
        volumes.mount(photos)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func drive(folder: String = "Album Backup", failAfterBytes: Int64? = nil) -> DriveDestination {
        DriveDestination(
            id: "hot", volumeID: "UUID-1", volumeName: "Photos", folder: folder, volumes: volumes,
            failAfterBytes: failAfterBytes)
    }

    private func request(_ count: Int = 100_000, key: String = "2026/12/abc.age") throws -> UploadRequest {
        try TestFiles.makeRequest(data: TestFiles.randomData(count: count), in: directory, key: key)
    }

    private func everyFile(in folder: URL) -> [String] {
        (FileManager.default.enumerator(atPath: folder.path)?.allObjects as? [String] ?? []).sorted()
    }

    private func assertNotConnected(
        _ what: String, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("\(what) must say that the drive is not connected", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? DestinationError, .notConnected(name: "Photos"), what, file: file, line: line)
        }
    }

    /// Every call that the engine makes.
    private func assertEveryCallWaits(_ drive: DriveDestination, _ r: UploadRequest, line: UInt = #line) async {
        await assertNotConnected("upload", line: line) {
            try await drive.upload(r, resume: nil, saveResume: { _ in }, progress: { _ in })
        }
        await assertNotConnected("verify", line: line) { _ = try await drive.verify(r) }
        await assertNotConnected("list", line: line) { _ = try await drive.list(prefix: "") }
        await assertNotConnected("test", line: line) { try await drive.checkConnection() }
        await assertNotConnected("delete", line: line) { try await drive.delete(key: r.key) }
        await assertNotConnected("folder", line: line) { try await drive.makeFolder() }
        await assertNotConnected("download", line: line) {
            try await drive.download(key: r.key, to: self.directory.appendingPathComponent("out"), progress: { _ in })
        }
    }

    // MARK: - A drive that is there

    func testStoresVerifiesAndReadsBack() async throws {
        let drive = drive()
        try await drive.makeFolder()
        try await drive.checkConnection()
        let r = try request(3 << 20)
        try await drive.upload(r, resume: nil, saveResume: { _ in }, progress: { _ in })

        let read = ProgressRecorder()
        let verified = try await drive.verify(r, progress: { read.record($0) })
        XCTAssertTrue(verified)
        XCTAssertEqual(read.values.last?.bytesDone, r.byteCount, "the file is read back")
        let listed = try await drive.list(prefix: "2026/")
        XCTAssertEqual(listed, [RemoteObject(key: r.key, size: r.byteCount)])
        XCTAssertTrue(FileManager.default.fileExists(atPath: photos.url.path + "/Album Backup/2026/12/abc.age"))

        let out = directory.appendingPathComponent("out")
        try await drive.download(key: r.key, to: out, progress: { _ in })
        XCTAssertEqual(try Data(contentsOf: out), try Data(contentsOf: r.localFile))

        // The drive can come back under another mount point, e.g. next to another "Photos".
        volumes.unmount("UUID-1")
        let elsewhere = mounts.appendingPathComponent("Photos 1", isDirectory: true)
        try FileManager.default.moveItem(at: photos.url, to: elsewhere)
        volumes.mount(DriveVolume(id: "UUID-1", name: "Photos", url: elsewhere))
        let again = try await drive.verify(r)
        XCTAssertTrue(again)
    }

    func testAChangedFileIsNoCopyAndIsNotReplaced() async throws {
        let drive = drive()
        try await drive.makeFolder()
        let r = try request()
        try await drive.upload(r, resume: nil, saveResume: { _ in }, progress: { _ in })
        let stored = photos.url.appendingPathComponent("Album Backup/2026/12/abc.age")
        var bytes = try Data(contentsOf: stored)
        bytes[500] ^= 1
        try bytes.write(to: stored)

        let verified = try await drive.verify(r)
        XCTAssertFalse(verified)
        do {
            try await drive.upload(r, resume: nil, saveResume: { _ in }, progress: { _ in })
            XCTFail("a different file must not be taken for the copy")
        } catch {
            XCTAssertEqual(error as? DestinationError, .remoteFileChanged)
        }
        XCTAssertEqual(try Data(contentsOf: stored), bytes, "nothing is replaced")
    }

    /// One plain sentence for each thing that only the user can change.
    func testADriveThatTakesNoFileSaysWhy() throws {
        let local = LocalFolderDestination(id: "hot", root: photos.url, failAfterBytes: nil, driveName: "Photos")
        let full = DestinationError.takesNoFiles("Photos is full. Make space on it, or choose another drive.")
        XCTAssertEqual(local.posixError("pwrite", code: ENOSPC) as? DestinationError, full)
        XCTAssertEqual(local.posixError("pwrite", code: EDQUOT) as? DestinationError, full)
        XCTAssertEqual(
            local.posixError("open", code: EROFS) as? DestinationError,
            .takesNoFiles("Photos is read-only, so Album cannot copy files to it."))
        XCTAssertEqual(
            local.posixError("pwrite", code: EFBIG) as? DestinationError,
            .misconfigured("Photos cannot store a file larger than 4 GB. Format the drive as exFAT or APFS, or choose another one."))
        // FAT32 says 33 bits (with the sign), exFAT and APFS say 64.
        XCTAssertEqual(LocalFolderDestination.largestFile(bits: 33), 4_294_967_295)
        XCTAssertNil(LocalFolderDestination.largestFile(bits: 64))
        XCTAssertNil(LocalFolderDestination.largestFile(bits: -1))
    }

    /// A file counts as stored only when its name is on the disk too.
    func testAFolderThatCannotBeFlushedIsAFailure() async throws {
        let drive = drive()
        try await drive.makeFolder()
        let r = try request()
        let month = photos.url.appendingPathComponent("Album Backup/2026/12", isDirectory: true)
        try FileManager.default.createDirectory(at: month, withIntermediateDirectories: true)
        // Files can be made in it, but it cannot be opened, so nobody can flush it.
        try FileManager.default.setAttributes([.posixPermissions: 0o300], ofItemAtPath: month.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: month.path) }
        // The second time the file has its name already.
        for attempt in 1...2 {
            do {
                try await drive.upload(r, resume: nil, saveResume: { _ in }, progress: { _ in })
                XCTFail("attempt \(attempt): the name may be lost with the power")
            } catch {
                XCTAssertEqual((error as? POSIXError)?.code, .EACCES, "\(error)")
            }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: month.path)
        try await drive.upload(r, resume: nil, saveResume: { _ in }, progress: { _ in })
    }

    /// A list that leaves something out would say that a copy is missing.
    func testAFolderThatCannotBeReadIsNoEmptyList() async throws {
        let drive = drive()
        try await drive.makeFolder()
        let r = try request()
        try await drive.upload(r, resume: nil, saveResume: { _ in }, progress: { _ in })
        let none = try await drive.list(prefix: "2025/11/")
        XCTAssertEqual(none, [], "a month without photos")
        let month = photos.url.appendingPathComponent("Album Backup/2026/12", isDirectory: true)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: month.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: month.path) }
        for prefix in ["", "2026/", "2026/12/", "2026/12/abc"] {
            do {
                let listed = try await drive.list(prefix: prefix)
                XCTFail("“\(prefix)” gave \(listed)")
            } catch {
                XCTAssertEqual((error as? POSIXError)?.code, .EACCES, "\(error)")
            }
        }
    }

    /// The files that macOS puts next to others on exFAT.
    func testFilesOfMacOSAreNoObjects() async throws {
        let drive = drive()
        try await drive.makeFolder()
        let r = try request()
        try await drive.upload(r, resume: nil, saveResume: { _ in }, progress: { _ in })
        let month = photos.url.appendingPathComponent("Album Backup/2026/12", isDirectory: true)
        try Data([0]).write(to: month.appendingPathComponent("._abc.age"))
        try FileManager.default.createDirectory(
            at: photos.url.appendingPathComponent("Album Backup/._2026"), withIntermediateDirectories: false)
        for prefix in ["", "2026/12/"] {
            let listed = try await drive.list(prefix: prefix)
            XCTAssertEqual(listed.map(\.key), [r.key])
        }
    }

    // MARK: - A drive that is not there

    func testAMissingDriveWaitsAndNothingIsMadeInItsPlace() async throws {
        let drive = drive()
        try await drive.makeFolder()
        let r = try request()
        volumes.unmount("UUID-1")
        try FileManager.default.removeItem(at: photos.url)

        await assertEveryCallWaits(drive, r)
        XCTAssertEqual(everyFile(in: mounts), [], "no folder appears where the drive was")
        XCTAssertFalse(drive.isConnected)
    }

    func testAFolderAtTheMountPointIsNotTheDrive() async throws {
        // What a wrong program leaves behind in /Volumes after a drive was pulled out.
        let drive = drive()
        try await drive.makeFolder()
        let r = try request()
        volumes.unmount("UUID-1")

        await assertEveryCallWaits(drive, r)
        XCTAssertEqual(everyFile(in: mounts), ["Photos", "Photos/Album Backup"], "nothing is written there")
    }

    func testAnotherDriveWithTheSameNameIsNotTheDrive() async throws {
        let drive = drive()
        try await drive.makeFolder()
        let r = try request()
        volumes.unmount("UUID-1")
        volumes.mount(DriveVolume(id: "UUID-2", name: "Photos", url: photos.url))

        await assertEveryCallWaits(drive, r)
        XCTAssertEqual(everyFile(in: mounts), ["Photos", "Photos/Album Backup"])
    }

    func testADriveThatGoesAwayDuringAnUploadWaitsAndTheUploadGoesOn() async throws {
        let drive = drive()
        try await drive.makeFolder()
        let r = try request(5 << 20)
        let saved = ResumeRecorder()
        let volumes = self.volumes!, photos = self.photos!
        let away = directory.appendingPathComponent("away", isDirectory: true)
        await assertNotConnected("upload") {
            try await drive.upload(r, resume: nil, saveResume: { data in
                saved.record(data)
                guard saved.saved.count == 2 else { return }
                volumes.unmount("UUID-1")
                try FileManager.default.moveItem(at: photos.url, to: away)
                throw POSIXError(.EIO)
            }, progress: { _ in })
        }
        XCTAssertEqual(everyFile(in: mounts), [])

        try FileManager.default.moveItem(at: away, to: photos.url)
        volumes.mount(photos)
        let progress = ProgressRecorder()
        try await drive.upload(r, resume: saved.last, saveResume: { _ in }, progress: { progress.record($0) })
        XCTAssertGreaterThan(progress.values.first?.bytesDone ?? 0, 0, "the part on the drive is used")
        let verified = try await drive.verify(r)
        XCTAssertTrue(verified)
    }

    func testNoAnswerCountsFromADriveThatWentAwayMeanwhile() async throws {
        let drive = drive()
        try await drive.makeFolder()
        let r = try request()
        // Found when the call starts, gone when it ends: "the file is missing" would make the engine send it again.
        volumes.unmountAfter(lookups: 1)
        await assertNotConnected("verify") { _ = try await drive.verify(r) }
        volumes.mount(photos)
        volumes.unmountAfter(lookups: 1)
        await assertNotConnected("list") { _ = try await drive.list(prefix: "") }
    }

    // MARK: - The folder

    func testAFolderThatIsGoneIsAnErrorAndIsNotMadeAgain() async throws {
        let drive = drive()
        try await drive.makeFolder()
        let r = try request()
        try await drive.upload(r, resume: nil, saveResume: { _ in }, progress: { _ in })
        try FileManager.default.removeItem(at: photos.url.appendingPathComponent("Album Backup"))
        for call in ["verify", "upload", "list"] {
            do {
                switch call {
                case "verify": _ = try await drive.verify(r)
                case "upload": try await drive.upload(r, resume: nil, saveResume: { _ in }, progress: { _ in })
                default: _ = try await drive.list(prefix: "")
                }
                XCTFail("\(call) must not take a missing folder for an empty one")
            } catch {
                XCTAssertEqual(
                    error as? DestinationError, .unreachable("The folder “Album Backup” is not on Photos any more."), call)
            }
        }
        XCTAssertEqual(everyFile(in: mounts), ["Photos"])
    }

    func testALinkThatLeavesTheDriveIsRefused() async throws {
        let outside = directory.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: photos.url.appendingPathComponent("Album Backup"), withDestinationURL: outside)
        let drive = drive()
        let r = try request()
        for makesFolder in [true, false] {
            do {
                if makesFolder { try await drive.makeFolder() } else {
                    try await drive.upload(r, resume: nil, saveResume: { _ in }, progress: { _ in })
                }
                XCTFail("nothing may be written outside the drive")
            } catch {
                XCTAssertEqual(
                    error as? DestinationError, .unreachable("The folder “Album Backup” is not on Photos any more."))
            }
        }
        XCTAssertEqual(everyFile(in: outside), [])
    }

    func testTheFolderStaysBelowTheVolume() async throws {
        for folder in ["", "/", "../Other", "a//b", "a/./b", "/etc", "a/.."] {
            XCTAssertThrowsError(try DriveDestination.validate(folder: folder), folder)
        }
        for folder in ["Album Backup", "Fotos/Álbum (copy)"] {
            XCTAssertNoThrow(try DriveDestination.validate(folder: folder), folder)
        }
        do {
            try await drive(folder: "../Other").makeFolder()
            XCTFail("a path that leaves the drive must be refused")
        } catch {}
        XCTAssertEqual(everyFile(in: mounts), ["Photos"])
    }

    // MARK: - A plain folder

    func testALocalFolderIsNeverMadeAgainEither() async throws {
        let root = directory.appendingPathComponent("gone", isDirectory: true)
        let local = LocalFolderDestination(id: "hot", root: root)
        XCTAssertThrowsError(try local.makeFolders(to: root.appendingPathComponent("2026/12")))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    // MARK: - Disks of this Mac

    func testMountedVolumesKnowTheStartupDisk() throws {
        let volumes = MountedVolumes()
        let home = try XCTUnwrap(volumes.volume(containing: URL(fileURLWithPath: "/private/tmp/not/there")))
        XCTAssertTrue(home.isStartupDisk)
        XCTAssertEqual(volumes.volume(id: home.id)?.id, home.id)
        XCTAssertNil(volumes.volume(id: "00000000-0000-0000-0000-000000000000"))
        XCTAssertEqual(MountedVolumes.disk("/dev/disk3s1s1"), "disk3")
        XCTAssertEqual(MountedVolumes.disk("/dev/disk12"), "disk12")
        XCTAssertNil(MountedVolumes.disk("//nas/photos"))
    }

    func testVolumesOnOneDiskAreFound() throws {
        let volumes = MountedVolumes()
        let system = try XCTUnwrap(volumes.volume(containing: URL(fileURLWithPath: "/")))
        let data = try XCTUnwrap(volumes.volume(containing: URL(fileURLWithPath: "/private/tmp")))
        XCTAssertNotEqual(system.url, data.url)
        XCTAssertTrue(volumes.areOnOneDisk(system, data))
        XCTAssertFalse(volumes.isDiskImage(system))
        // Not mounted: nothing is known.
        let gone = DriveVolume(id: "x", name: "Gone", url: URL(fileURLWithPath: "/dev/fd"))
        XCTAssertFalse(volumes.areOnOneDisk(gone, gone))
        XCTAssertFalse(volumes.isDiskImage(gone))
    }
}
