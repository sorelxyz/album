import Foundation
import RollCore
@testable import RollEngine
import RollIngest
@testable import RollSync
import Synchronization
import XCTest

/// A drive that is away, full or read-only waits for the user: it does not keep the Mac awake, and it is not tried again
/// and again.
extension DriveEngineTests {
    /// The drive "Photos", which can refuse every file.
    final class RefusingDrive: Destination, PlaceThatComesAndGoes {
        let id = "hot"
        let drive: DriveDestination
        let refusal = Mutex<DestinationError?>(nil)
        let attempts = Mutex(0)
        /// Runs at the start of each list.
        let onList = Mutex<(@Sendable () -> Void)?>(nil)
        init(_ drive: DriveDestination) { self.drive = drive }

        var isConnected: Bool { drive.isConnected }
        var volumeName: String { drive.volumeName }
        var needsCheck: Bool { drive.needsCheck }
        var visit: Int { drive.visit }
        func startVisit() { drive.startVisit() }
        func checked(visit: Int) { drive.checked(visit: visit) }
        func leaveUnchecked() { drive.leaveUnchecked() }

        func upload(
            _ request: UploadRequest, resume: Data?, saveResume: @escaping @Sendable (Data) async throws -> Void,
            progress: @escaping @Sendable (TransferProgress) -> Void
        ) async throws {
            attempts.withLock { $0 += 1 }
            if let refusal = refusal.withLock({ $0 }) { throw refusal }
            try await drive.upload(request, resume: resume, saveResume: saveResume, progress: progress)
        }
        func verify(_ request: UploadRequest) async throws -> Bool { try await drive.verify(request) }
        func list(prefix: String) async throws -> [RemoteObject] {
            onList.withLock { $0 }?()
            return try await drive.list(prefix: prefix)
        }
        func download(key: String, to local: URL, progress: @escaping @Sendable (TransferProgress) -> Void) async throws {
            try await drive.download(key: key, to: local, progress: progress)
        }
        func checkConnection() async throws { try await drive.checkConnection() }
        func delete(key: String) async throws { try await drive.delete(key: key) }
    }

    func refusingDrive(_ drives: FakeDrives) -> RefusingDrive {
        RefusingDrive(DriveDestination(
            id: "hot", volumeID: "A", volumeName: "Photos", folder: "Album Backup", volumes: drives))
    }

    // MARK: - Sleep

    func testAMissingDriveLetsTheMacSleep() async throws {
        let (h, drives) = try harness()
        drives.pull("A")
        let engine = try makeEngine(h, drives)
        try await h.importCard(h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.wait("the drive to be asked for") {
            guard await engine.backupProgress().pause == .placeNotConnected(id: "hot", name: "Photos") else { return false }
            return try engine.catalog.jobTotals(destinationIDs: ["cold"]).pending == 0
        }
        let waiting = await engine.status().pendingUploads
        XCTAssertGreaterThan(waiting, 0, "the files still wait for the drive")
        try await h.wait(timeout: 5, "the Mac to be allowed to sleep") { await !engine.keepsMacAwake }
        // It stays so: the chores run twice a second.
        for _ in 0..<15 {
            let awake = await engine.keepsMacAwake
            XCTAssertFalse(awake)
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// The other place still has work: that keeps the Mac awake, with and without the drive.
    func testWorkForTheOtherPlaceKeepsTheMacAwake() async throws {
        let (h, drives) = try harness()
        drives.pull("A")
        let engine = try makeEngine(h, drives, factory: { settings, secret in
            settings.id == "cold" ? StalledDestination(id: "cold")
                : Engine.defaultDestination(settings, secret, volumes: drives)
        })
        try await h.importCard(h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.wait(timeout: 10, "the Mac to be kept awake") { await engine.keepsMacAwake }
        for _ in 0..<15 {
            let awake = await engine.keepsMacAwake
            XCTAssertTrue(awake)
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    // MARK: - Full, read-only

    func testAFullDriveSaysSoOnceAndWaits() async throws {
        let (h, drives) = try harness()
        let drive = refusingDrive(drives)
        let message = "Photos is full. Make space on it, or choose another drive."
        drive.refusal.withLock { $0 = .takesNoFiles(message) }
        let engine = try makeEngine(h, drives, factory: { settings, secret in
            settings.id == "hot" ? drive : Engine.defaultDestination(settings, secret, volumes: drives)
        })
        try await h.importCard(h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.wait(timeout: 20, "the app to say that the drive is full") {
            await engine.status().health == .attention(message)
        }
        try await h.wait(timeout: 5, "the page to say it too") {
            await engine.backupProgress().pause == .destinationError(id: "hot", message: message)
        }
        // One try for all files, and none of them failed: they wait.
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(drive.attempts.withLock { $0 }, 1)
        let rows = try engine.catalog.allJobs().filter { $0.destinationID == "hot" }
        XCTAssertGreaterThan(rows.count, 1)
        XCTAssertEqual(Set(rows.map(\.status)), [.pending])
        try await h.wait(timeout: 5, "the Mac to be allowed to sleep") { await !engine.keepsMacAwake }

        // The user made space and tests the drive.
        drive.refusal.withLock { $0 = nil }
        let test = try await engine.testDestination(id: "hot")
        XCTAssertTrue(test.ok, test.message)
        try await h.drain(engine, timeout: 30)
        let health = await engine.status().health
        XCTAssertEqual(health, .safe)
    }

    /// The user took the full drive out: then it is only away. A drive that comes back is tried at once.
    func testAFullDriveThatIsTakenOutIsQuiet() async throws {
        let (h, drives) = try harness()
        let drive = refusingDrive(drives)
        drive.refusal.withLock { $0 = .takesNoFiles("Photos is full.") }
        let engine = try makeEngine(h, drives, factory: { settings, secret in
            settings.id == "hot" ? drive : Engine.defaultDestination(settings, secret, volumes: drives)
        })
        try await h.importCard(h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.wait(timeout: 20, "the app to say that the drive is full") {
            await engine.status().health == .attention("Photos is full.")
        }
        drives.pull("A")
        try await h.wait(timeout: 20, "the drive to be asked for") {
            await engine.backupProgress().pause == .placeNotConnected(id: "hot", name: "Photos")
        }
        await assertCalm(engine)
        drive.refusal.withLock { $0 = nil }
        await engine.handleMounted(try drives.connect("A"))
        try await h.drain(engine, timeout: 30)
        let health = await engine.status().health
        XCTAssertEqual(health, .safe)
    }

    /// A file that the format of the drive cannot hold waits for the user; the other files go on.
    func testAFileThatIsTooLargeForTheDriveWaitsForTheUser() async throws {
        let (h, drives) = try harness()
        let drive = refusingDrive(drives)
        let message = "Photos cannot store a file larger than 4 GB. Format the drive as exFAT or APFS, or choose another one."
        drive.refusal.withLock { $0 = .misconfigured(message) }
        let engine = try makeEngine(h, drives, factory: { settings, secret in
            settings.id == "hot" ? drive : Engine.defaultDestination(settings, secret, volumes: drives)
        })
        try await h.importCard(h.makeCard(names: ["P1000001.RW2"]), into: engine)
        try await h.wait(timeout: 20, "the app to say what is wrong") {
            guard case .attention(let text) = await engine.status().health else { return false }
            return text.hasSuffix(message)
        }
        // The first refusal is said at once; the other files still get their one try.
        func rows() throws -> [UploadJob] { try engine.catalog.allJobs().filter { $0.destinationID == "hot" } }
        try await h.wait(timeout: 20, "each file to be tried") { try rows().allSatisfy { $0.status == .failed } }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(drive.attempts.withLock { $0 }, try rows().count, "once each")
    }
}
