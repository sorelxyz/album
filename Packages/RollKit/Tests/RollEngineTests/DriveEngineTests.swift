import Foundation
import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import Synchronization
import XCTest

/// Folders that play external drives, in a folder that plays `/Volumes`.
final class FakeDrives: VolumeFinding, Sendable {
    let folder: URL
    private let mounted = Mutex<[String: DriveVolume]>([:])
    /// The physical disk of each volume.
    private let disks = Mutex<[String: String]>([:])
    /// The volumes that are disk images.
    let images = Mutex<Set<String>>([])
    /// Runs with each lookup by UUID (a test takes the drive out in the middle of something).
    let onLookup = Mutex<(@Sendable () -> Void)?>(nil)

    init(_ harness: EngineHarness) throws {
        folder = harness.root.appendingPathComponent("Volumes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    private func home(_ id: String) -> URL { folder.deletingLastPathComponent().appendingPathComponent("disk-\(id)") }

    /// Connects the disk `id` under its name, with the files it had. `disk`: another volume that is on the same physical disk.
    @discardableResult
    func connect(
        _ id: String, name: String = "Photos", isStartupDisk: Bool = false, on disk: String? = nil
    ) throws -> MountedVolume {
        disks.withLock { $0[id] = disk ?? id }
        let url = folder.appendingPathComponent(name, isDirectory: true)
        if FileManager.default.fileExists(atPath: home(id).path) {
            try FileManager.default.moveItem(at: home(id), to: url)
        } else {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        mounted.withLock { $0[id] = DriveVolume(id: id, name: name, url: url, isStartupDisk: isStartupDisk) }
        changes.withLock { $0 += 1 }
        return MountedVolume(url: url, name: name, volumeUUID: id, isRemovable: true)
    }

    /// Takes the disk out: its files are not there any more, and its mount point is gone.
    func pull(_ id: String) {
        guard let volume = mounted.withLock({ $0.removeValue(forKey: id) }) else { return }
        try? FileManager.default.moveItem(at: volume.url, to: home(id))
        changes.withLock { $0 += 1 }
    }

    /// The files that are under the mount points, or were left there.
    var files: [String] { regularFiles(under: folder) }

    func areOnOneDisk(_ a: DriveVolume, _ b: DriveVolume) -> Bool { disks.withLock { $0[a.id] == $0[b.id] } }

    func isDiskImage(_ volume: DriveVolume) -> Bool { images.withLock { $0.contains(volume.id) } }

    private let changes = Mutex<UInt64>(0)
    func mountChanges() -> UInt64 { changes.withLock { $0 } }
    /// How often somebody asked for the disk of the Mac. Only a look at what is wrong with a disk does, once for each drive.
    let macLookups = Mutex(0)

    func volume(id: String) -> DriveVolume? {
        onLookup.withLock { $0 }?()
        return mounted.withLock { $0[id] }
    }

    func volume(containing folder: URL) -> DriveVolume? {
        func real(_ path: String) -> String? {
            guard let real = realpath(path, nil) else { return nil }
            defer { free(real) }
            return String(cString: real)
        }
        var path = folder.path
        if path == "/" { macLookups.withLock { $0 += 1 } }
        if path == "/" { return mounted.withLock { $0.values.first(where: \.isStartupDisk) } }
        while real(path) == nil, path != "/" { path = (path as NSString).deletingLastPathComponent }
        guard let resolved = real(path) else { return nil }
        return mounted.withLock { $0.values.first { volume in
            guard let root = real(volume.url.path) else { return false }
            return resolved == root || resolved.hasPrefix(root + "/")
        } }
    }
}

/// A backup place on an external drive: it waits while the drive is away, and nothing is written anywhere else.
final class DriveEngineTests: XCTestCase {
    private var engines: [Engine] = []

    override func tearDown() async throws {
        for engine in engines { await engine.stop() }
        engines = []
    }

    func makeEngine(
        _ h: EngineHarness, _ drives: FakeDrives, clock: @escaping @Sendable () -> Date = Date.init,
        blockedRetry: Duration = .seconds(60), saveRetry: Duration = .milliseconds(200),
        factory: (@Sendable (DestinationSettings, String?) -> any Destination)? = nil,
        trash: (@Sendable (URL) throws -> Void)? = nil, flushState: @escaping @Sendable (Int32) -> Bool = EngineState.flush
    ) throws -> Engine {
        var hooks = EngineTestHooks(policyFactory: neverPause, idlePoll: .milliseconds(100))
        hooks.flushState = flushState
        hooks.saveRetry = saveRetry
        hooks.blockedRetry = blockedRetry
        hooks.volumes = drives
        hooks.trashItem = trash
        let engine = try Engine(
            config: h.config, keyVault: KeyVault(service: "app.roll.keys.enginetests", useDataProtectionKeychain: false),
            destinationFactory: factory, clock: clock, watchCards: false, testHooks: hooks)
        engines.append(engine)
        Task { await engine.start() }
        return engine
    }

    /// `hot` on the drive "Photos" with the UUID `A`, `cold` in a folder that stands for a server.
    func harness() throws -> (EngineHarness, FakeDrives) {
        let h = try EngineHarness(self)
        let drives = try FakeDrives(h)
        h.config.destinations[0] = DestinationSettings(
            id: "hot", kind: .local, path: "Album Backup", volumeID: "A", volumeName: "Photos")
        try drives.connect("A")
        try FileManager.default.createDirectory(
            at: drives.folder.appendingPathComponent("Photos/Album Backup"), withIntermediateDirectories: false)
        return (h, drives)
    }

    private func pending(_ engine: Engine, _ id: String) throws -> Int {
        try engine.catalog.jobTotals(destinationIDs: ["hot", "cold"]).pendingByDestination[id] ?? 0
    }

    func assertCalm(_ engine: Engine, file: StaticString = #filePath, line: UInt = #line) async {
        let health = await engine.status().health
        if case .attention(let message) = health { XCTFail("no error: \(message)", file: file, line: line) }
    }

    // MARK: - Connect Photos

    func testAMissingDriveWaitsCalmlyAndTheCopiesGoOnWhenItIsBack() async throws {
        let (h, drives) = try harness()
        drives.pull("A")
        let engine = try makeEngine(h, drives)
        try await h.importCard(h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.wait("the other place to finish") { try self.pending(engine, "cold") == 0 }

        let waiting = PauseReason.placeNotConnected(id: "hot", name: "Photos")
        try await h.wait("the drive to be asked for") { await engine.backupProgress().pause == waiting }
        await assertCalm(engine)
        let status = await engine.status()
        XCTAssertEqual(status.destinations.map(\.missingDrive), ["Photos", nil])
        XCTAssertGreaterThan(try pending(engine, "hot"), 0)
        for job in try engine.catalog.allJobs() where job.destinationID == "hot" {
            XCTAssertNil(job.lastError)
            XCTAssertEqual(job.status, .pending)
        }
        XCTAssertEqual(drives.files, [], "nothing is written where the drive was")
        XCTAssertFalse(FileManager.default.fileExists(atPath: drives.folder.appendingPathComponent("Photos").path))
        let id = try XCTUnwrap(engine.catalog.search(SearchQuery()).first?.id)
        XCTAssertFalse(try engine.catalog.isFullyBackedUp(assetID: id, destinationIDs: ["hot", "cold"]))

        await engine.handleMounted(try drives.connect("A"))
        try await h.drain(engine, timeout: 30)
        XCTAssertTrue(try engine.catalog.isFullyBackedUp(assetID: id, destinationIDs: ["hot", "cold"]))
        let safe = await engine.status()
        XCTAssertEqual(safe.health, .safe)
        XCTAssertEqual(safe.destinations.map(\.missingDrive), [nil, nil])
        let onDrive = try engine.catalog.allJobs().filter { $0.destinationID == "hot" }.map { "Photos/Album Backup/\($0.remoteKey)" }
        XCTAssertEqual(drives.files.sorted(), onDrive.sorted())

        // Nothing waits now: a drive in the drawer is no news.
        drives.pull("A")
        try await Task.sleep(for: .milliseconds(400))
        let drawer = await engine.backupProgress()
        XCTAssertNil(drawer.pause)
        let health = await engine.status().health
        XCTAssertEqual(health, .safe)
    }

    func testWeeksWithoutTheDriveAreNoStall() async throws {
        let (h, drives) = try harness()
        drives.pull("A")
        let clock = TestClock()
        let engine = try makeEngine(h, drives, clock: clock.now)
        try await h.importCard(h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.wait("the other place to finish") { try self.pending(engine, "cold") == 0 }
        await assertCalm(engine)
        clock.advance(by: 21 * 86_400)
        await assertCalm(engine)
        // Back again after more weeks in which nobody looked: the time without the drive does not count either.
        clock.advance(by: 21 * 86_400)
        // A slow drive: nothing is finished yet when the status is read.
        drives.onLookup.withLock { $0 = { Thread.sleep(forTimeInterval: 0.05) } }
        await engine.handleMounted(try drives.connect("A"))
        await assertCalm(engine)
    }

    func testAnotherDriveWithTheSameNameGetsNothing() async throws {
        let (h, drives) = try harness()
        drives.pull("A")
        let other = try drives.connect("B", name: "Photos")
        try FileManager.default.createDirectory(
            at: other.url.appendingPathComponent("Album Backup"), withIntermediateDirectories: false)
        let engine = try makeEngine(h, drives)
        try await h.importCard(h.makeCard(names: ["P1000001.RW2"]), into: engine)
        await engine.handleMounted(other)
        try await h.wait("the drive to be asked for") {
            await engine.backupProgress().pause == .placeNotConnected(id: "hot", name: "Photos")
        }
        XCTAssertEqual(drives.files, [])
    }

    func testADriveTakenOutDuringAnUploadIsNoError() async throws {
        let (h, drives) = try harness()
        let engine = try makeEngine(h, drives)
        // Gone at the first lookup after a file of the photo appeared on the drive: in the middle of its upload.
        let pulled = Flag(false)
        drives.onLookup.withLock { hook in
            hook = {
                guard !pulled.isSet, drives.files.contains(where: { $0.contains("/20") }) else { return }
                pulled.set(true)
                drives.pull("A")
            }
        }
        try await h.importCard(h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.wait("the drive to go away in an upload") { pulled.isSet }
        try await h.wait("the drive to be asked for") {
            await engine.backupProgress().pause == .placeNotConnected(id: "hot", name: "Photos")
        }
        await assertCalm(engine)
        for job in try engine.catalog.allJobs() where job.destinationID == "hot" { XCTAssertNil(job.lastError) }
        XCTAssertEqual(drives.files, [])

        await engine.handleMounted(try drives.connect("A"))
        try await h.drain(engine, timeout: 30)
        let health = await engine.status().health
        XCTAssertEqual(health, .safe)
    }

    // MARK: - Choosing a drive

    func choose(_ url: URL, _ drives: FakeDrives, id: String = "hot") throws -> DestinationSettings {
        try DrivePlaces.settings(id: id, folder: url, volumes: drives)
    }

    private func refusal(_ engine: Engine, _ settings: DestinationSettings) async -> String? {
        do {
            try await engine.saveDestination(settings, secret: nil)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func testAChosenDriveGetsItsFolder() async throws {
        let h = try EngineHarness(self)
        let drives = try FakeDrives(h)
        let photos = try drives.connect("A")
        let engine = try makeEngine(h, drives)
        // The drive itself: a folder of its own is made in it.
        let drive = try choose(photos.url, drives)
        XCTAssertEqual(drive, DestinationSettings(
            id: "hot", kind: .local, path: "Album Backup", volumeID: "A", volumeName: "Photos"))
        try await engine.saveDestination(drive, secret: nil)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: photos.url.path), ["Album Backup"])
        let test = try await engine.testDestination(id: "hot")
        XCTAssertTrue(test.ok, test.message)

        // A folder on it.
        let folder = photos.url.appendingPathComponent("My photos/2026")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertEqual(try choose(folder, drives).path, "My photos/2026")

        drives.pull("A")
        let away = try await engine.testDestination(id: "hot")
        XCTAssertFalse(away.ok)
        XCTAssertEqual(away.message, "Connect Photos, then test again.")
    }

    private static let macDisk = "This is the disk of your Mac. If it breaks, the backup breaks too. Choose another disk."
    private static let libraryDisk = "This is the disk with your library. If it breaks, the backup breaks too. Choose another disk."

    func testDrivesThatCannotHoldABackupAreRefused() async throws {
        let h = try EngineHarness(self)
        let drives = try FakeDrives(h)
        let engine = try makeEngine(h, drives)
        XCTAssertThrowsError(try choose(h.root, drives), "on no drive")

        let system = try drives.connect("S", name: "Macintosh HD", isStartupDisk: true)
        var message = await refusal(engine, try choose(system.url, drives))
        XCTAssertEqual(message, Self.macDisk)
        // Another partition of it.
        let extra = try drives.connect("T", name: "Extra", on: "S")
        message = await refusal(engine, try choose(extra.url, drives))
        XCTAssertEqual(message, Self.macDisk)
        // A disk that is a file on another disk.
        let image = try drives.connect("I", name: "Image")
        drives.images.withLock { $0 = ["I"] }
        message = await refusal(engine, try choose(image.url, drives))
        XCTAssertEqual(message, "This is a disk image. If the disk that holds it breaks, the backup breaks too. Choose another disk.")

        let gone = DestinationSettings(id: "hot", kind: .local, path: "Album Backup", volumeID: "G", volumeName: "Old")
        message = await refusal(engine, gone)
        XCTAssertEqual(message, "Connect Old, then save again.")

        var outside = try choose(system.url, drives)
        outside.path = "../../Library"
        message = await refusal(engine, outside)
        XCTAssertEqual(message, "Choose a folder on Macintosh HD.")

        // One drive is one place.
        let photos = try drives.connect("A")
        try await engine.saveDestination(try choose(photos.url, drives), secret: nil)
        message = await refusal(engine, try choose(photos.url.appendingPathComponent("Other"), drives, id: "cold"))
        XCTAssertEqual(message, "Photos is your other backup place already. Choose another drive, so that one can fail.")
        XCTAssertEqual(drives.files, [])
        for volume in [system, extra, image] {
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: volume.url.path), [], "nothing is made there")
        }
        let saved = await engine.setupState().destinations
        XCTAssertEqual(saved.map(\.volumeID), ["A", nil], "a refused place is not saved")
    }

    /// Two partitions of one disk break together.
    func testASecondPartitionOfTheSameDiskIsRefused() async throws {
        let h = try EngineHarness(self)
        let drives = try FakeDrives(h)
        let engine = try makeEngine(h, drives)
        try await engine.saveDestination(try choose(try drives.connect("A").url, drives), secret: nil)
        let more = try drives.connect("B", name: "More", on: "A")
        var message = await refusal(engine, try choose(more.url, drives, id: "cold"))
        XCTAssertEqual(message, "Choose another drive: More is on the same disk as your other backup, "
            + "and one broken disk would take both copies.")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: more.url.path), [], "nothing is made there")
        let saved = await engine.setupState().destinations
        XCTAssertEqual(saved.map(\.volumeID), ["A", nil], "a refused place is not saved")

        message = await refusal(engine, try choose(try drives.connect("C", name: "Other").url, drives, id: "cold"))
        XCTAssertNil(message)
        let status = await engine.status()
        XCTAssertEqual(status.destinations.map(\.sharesDisk), [false, false])
    }

    /// Such a place from before stays: only a warning says it.
    func testASecondPartitionThatIsSetUpAlreadyStaysWithAWarning() async throws {
        let (h, drives) = try harness()
        let more = try drives.connect("B", name: "More", on: "A")
        try FileManager.default.createDirectory(
            at: more.url.appendingPathComponent("Album Backup"), withIntermediateDirectories: false)
        let place = DestinationSettings(id: "cold", kind: .local, path: "Album Backup", volumeID: "B", volumeName: "More")
        h.config.destinations[1] = place
        let engine = try makeEngine(h, drives)
        try await h.importCard(h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.drain(engine)
        var status = await engine.status()
        XCTAssertEqual(status.destinations.map(\.sharesDisk), [true, true])
        XCTAssertEqual(status.health, .safe, "it works as before")

        // "Save" in the settings, with nothing changed.
        let message = await refusal(engine, place)
        XCTAssertNil(message)
        // Only what can be seen now.
        drives.pull("B")
        status = await engine.status()
        XCTAssertEqual(status.destinations.map(\.sharesDisk), [false, false])
    }

    func testTheDriveOfTheLibraryIsRefused() async throws {
        let h = try EngineHarness(self)
        let drives = try FakeDrives(h)
        let photos = try drives.connect("A")
        h.config.libraryRoot = photos.url.appendingPathComponent("Library", isDirectory: true)
        try FileManager.default.createDirectory(at: h.config.libraryRoot, withIntermediateDirectories: true)
        let engine = try makeEngine(h, drives)
        let message = await refusal(engine, try choose(photos.url, drives))
        XCTAssertEqual(message, Self.libraryDisk)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: photos.url.path), ["Library"])
        // Another partition of the same disk.
        let more = try drives.connect("B", name: "More", on: "A")
        let other = await refusal(engine, try choose(more.url, drives))
        XCTAssertEqual(other, Self.libraryDisk)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: more.url.path), [])
        let saved = await engine.setupState().destinations
        XCTAssertEqual(saved.map(\.volumeID), [nil, nil], "a refused place is not saved")
    }

    /// Places like that from before stay and work on. Only a warning says it.
    func testPlacesOnTheDiskOfTheLibraryAndOfTheMacStayWithAWarning() async throws {
        let (h, drives) = try harness()
        let library = try drives.connect("L", name: "Library", on: "A")
        h.config.libraryRoot = library.url.appendingPathComponent("Roll Library", isDirectory: true)
        try drives.connect("S", name: "Macintosh HD", isStartupDisk: true)
        let extra = try drives.connect("T", name: "Extra", on: "S")
        try FileManager.default.createDirectory(
            at: extra.url.appendingPathComponent("Album Backup"), withIntermediateDirectories: false)
        h.config.destinations[1] = DestinationSettings(
            id: "cold", kind: .local, path: "Album Backup", volumeID: "T", volumeName: "Extra")
        let engine = try makeEngine(h, drives)
        try await h.importCard(h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.drain(engine)
        var status = await engine.status()
        XCTAssertEqual(status.destinations.map(\.riskyDisk), [.library, .mac])
        XCTAssertEqual(status.health, .safe, "they work as before")

        // "Save" with nothing changed is fine. Another folder there is a new place.
        for place in h.config.destinations {
            var message = await refusal(engine, place)
            XCTAssertNil(message)
            var other = place
            other.path = "Other"
            message = await refusal(engine, other)
            XCTAssertEqual(message, place.id == "hot" ? Self.libraryDisk : Self.macDisk)
        }
        drives.images.withLock { $0 = ["T"] }
        drives.pull("A")
        status = await engine.status()
        XCTAssertEqual(status.destinations.map(\.riskyDisk), [nil, .mac], "only what can be seen now")
        drives.pull("S")
        status = await engine.status()
        XCTAssertEqual(status.destinations.map(\.riskyDisk), [nil, .diskImage])
    }

    /// The app asks for the status twice a second, and a look at the disks takes time.
    func testTheStatusLooksAtTheDisksOnlyAfterAChange() async throws {
        let (h, drives) = try harness()
        let engine = try makeEngine(h, drives)
        try await h.importCard(h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.drain(engine)
        var status = await engine.status()
        XCTAssertEqual(status.destinations.map(\.riskyDisk), [nil, nil])
        var looks = drives.macLookups.withLock { $0 }
        for _ in 0..<10 { _ = await engine.status() }
        XCTAssertEqual(drives.macLookups.withLock { $0 }, looks)

        // A disk comes. What is known now is new.
        drives.images.withLock { $0 = ["A"] }
        try drives.connect("B", name: "More")
        status = await engine.status()
        XCTAssertEqual(status.destinations.map(\.riskyDisk), [.diskImage, nil])

        // Another place.
        try await engine.saveDestination(try choose(drives.folder.appendingPathComponent("More"), drives, id: "cold"), secret: nil)
        drives.images.withLock { $0 = ["B"] }
        status = await engine.status()
        XCTAssertEqual(status.destinations.map(\.riskyDisk), [nil, .diskImage])
        looks = drives.macLookups.withLock { $0 }
        for _ in 0..<10 { _ = await engine.status() }
        XCTAssertLessThanOrEqual(drives.macLookups.withLock { $0 } - looks, 2, "once more when the worker has seen the drive")
    }

    /// The tests use plain folders as places. The app has no hook for that: only folders of dev data, which are in its
    /// config already, work there.
    func testTheAppTakesNoPlainFolderAsANewPlace() async throws {
        let h = try EngineHarness(self)
        let places = h.config.destinations
        h.config.destinations = [places[0]]
        let engine = try Engine(
            config: h.config, keyVault: KeyVault(service: "app.roll.keys.enginetests", useDataProtectionKeychain: false),
            watchCards: false)
        addTeardownBlock { await engine.stop() }
        var message = await refusal(engine, places[1])
        XCTAssertEqual(message, "A folder on this Mac is no backup place. Choose an external drive.")
        message = await refusal(engine, places[0])
        XCTAssertNil(message)
        let saved = await engine.setupState().destinations
        XCTAssertEqual(saved, [places[0]])
    }

    /// Two settings for one bucket or folder would count one copy twice.
    func testTheSameServerPlaceTwiceIsRefused() async throws {
        let h = try EngineHarness(self)
        h.config.destinations = [DestinationSettings(
            id: "cold", kind: .s3, endpoint: "https://s3.example.test", region: "x", bucket: "photos", accessKeyID: "k")]
        let engine = try makeEngine(h, try FakeDrives(h))
        var again = h.config.destinations[0]
        again.id = "hot"
        again.endpoint = "https://S3.example.test/"
        let message = await refusal(engine, again)
        XCTAssertEqual(
            message, "This is the same place as your other backup. Choose another folder or bucket, so that one can fail.")
        let saved = await engine.setupState().destinations.map(\.id)
        XCTAssertEqual(saved, ["cold"])
    }

    /// The user threw the folder away and chose the drive again: nothing there counts as backed up.
    func testANewFolderOnTheSameDriveIsFilledAgain() async throws {
        let (h, drives) = try harness()
        let engine = try makeEngine(h, drives)
        try await h.importCard(h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.drain(engine)
        func photoFiles() -> [String] { drives.files.filter { $0.contains("/20") } }
        XCTAssertEqual(photoFiles().count, 2)
        let photos = drives.folder.appendingPathComponent("Photos")
        try FileManager.default.removeItem(at: photos.appendingPathComponent("Album Backup"))
        try await engine.saveDestination(try choose(photos, drives), secret: nil)
        try await h.wait("the files to be there again") {
            guard photoFiles().count == 2 else { return false }
            return await engine.status().pendingUploads == 0
        }
        let id = try XCTUnwrap(engine.catalog.search(SearchQuery()).first?.id)
        let hot = try engine.catalog.jobs(assetID: id).filter { $0.destinationID == "hot" && $0.status == .verified }
        XCTAssertEqual(hot.count, 2)
        for job in hot { XCTAssertTrue(drives.files.contains("Photos/Album Backup/\(job.remoteKey)"), job.remoteKey) }
    }

    // MARK: - A backup drive is no card

    func testABackupDriveWithADCIMFolderIsNeverACard() async throws {
        let (h, drives) = try harness()
        let photos = drives.folder.appendingPathComponent("Photos")
        let dcim = photos.appendingPathComponent("DCIM/100_PANA")
        try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Fixtures.require(Fixtures.rw2), to: dcim.appendingPathComponent("P1000001.RW2"))
        let engine = try makeEngine(h, drives)
        let volume = MountedVolume(url: photos, name: "Photos", volumeUUID: "A", isRemovable: true)
        await engine.handleMounted(volume)
        var cards = await engine.cards()
        XCTAssertEqual(cards, [])

        // A card that becomes a backup place is no card any more.
        let other = try drives.connect("B", name: "Card")
        try FileManager.default.copyItem(at: photos.appendingPathComponent("DCIM"), to: other.url.appendingPathComponent("DCIM"))
        await engine.handleMounted(other)
        cards = await engine.cards()
        XCTAssertEqual(cards.map(\.volumeName), ["Card"])
        try await engine.saveDestination(try choose(other.url, drives), secret: nil)
        cards = await engine.cards()
        XCTAssertEqual(cards, [])
    }

    // MARK: - Delete

    func testAPurgeWaitsForTheDrive() async throws {
        let (h, drives) = try harness()
        let trash = TrashRecorder(folder: h.root.appendingPathComponent("Trash", isDirectory: true))
        let engine = try makeEngine(h, drives, trash: trash.trash)
        try await h.importCard(h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.drain(engine)
        let id = try XCTUnwrap(engine.catalog.search(SearchQuery()).first?.id)
        let keys = try engine.catalog.jobs(assetID: id).filter { $0.destinationID == "hot" }.map(\.remoteKey)
        drives.pull("A")
        try await engine.deleteAssets(ids: [id])
        let result = try await engine.purgeDeleted(ids: [id])
        XCTAssertEqual(result, PurgeResult(purged: 1, skipped: 0, failed: 0, message: nil), "no error")
        func rows() throws -> [RemoteDeletion] { try engine.catalog.remoteDeletions().filter { $0.destinationID == "hot" } }
        XCTAssertEqual(try rows().map(\.status), [.pending, .pending])
        XCTAssertEqual(try rows().map(\.lastError), [nil, nil])

        // The drive could know that another Mac is the active one, and a catalog copy has to know the deletion first.
        await engine.handleMounted(try drives.connect("A"))
        try await h.wait(timeout: 60, "the removal from the drive") { try rows().allSatisfy { $0.status == .done } }
        for key in keys { XCTAssertFalse(drives.files.contains("Photos/Album Backup/\(key)"), key) }
        XCTAssertTrue(drives.files.contains { $0.hasPrefix("Photos/Album Backup/catalog/") }, "only the deleted photo goes")
    }
}
