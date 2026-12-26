import Foundation
import XCTest
@testable import RollSync

/// The drive destination on real file systems, in disk images that the test makes, mounts out of sight and detaches.
/// Runs with `ROLL_DRIVE_TESTS=1` (docs/TESTING.md).
final class DriveImageTests: XCTestCase {
    private var directory: URL!
    private var mounted: [String] = []

    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["ROLL_DRIVE_TESTS"] == "1" else {
            throw XCTSkip("ROLL_DRIVE_TESTS is not set")
        }
        directory = try TestFiles.makeTempDirectory()
    }

    override func tearDownWithError() throws {
        for device in mounted { _ = try? hdiutil(["detach", device, "-force", "-quiet"]) }
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    @discardableResult
    private func hdiutil(_ arguments: [String]) throws -> String {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
        return String(decoding: data, as: UTF8.self)
    }

    /// Mounts the image and returns the mount point and the device.
    private func mount(_ image: URL, at mountPoint: URL, options: [String] = []) throws -> String {
        try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
        let text = try hdiutil([
            "attach", image.path, "-nobrowse", "-owners", "off", "-mountpoint", mountPoint.path] + options)
        let device = try XCTUnwrap(text.split(whereSeparator: \.isWhitespace).first.map(String.init))
        mounted.append(device)
        return device
    }

    /// Two partitions of one disk, and a disk of its own.
    func testTwoPartitionsAreOnOneDisk() throws {
        func image(_ name: String) throws -> [DriveVolume] {
            let file = directory.appendingPathComponent("\(name).img")
            // A partition table with two parts of 20 MB each.
            var table = Data(count: 512)
            for (index, start) in [UInt32(2_048), 43_008].enumerated() {
                let numbers = [start, 40_960].flatMap { number in (0..<4).map { UInt8(truncatingIfNeeded: number >> ($0 * 8)) } }
                table.replaceSubrange((446 + 16 * index)..<(462 + 16 * index), with: [0, 254, 255, 255, 7, 254, 255, 255] + numbers)
            }
            table.replaceSubrange(510..<512, with: [0x55, 0xAA])
            try table.write(to: file)
            let handle = try FileHandle(forWritingTo: file)
            try handle.truncate(atOffset: 48 << 20)
            try handle.close()
            let raw = ["-imagekey", "diskimage-class=CRawDiskImage", file.path]
            func device(_ text: String) throws -> String {
                try XCTUnwrap(text.split(whereSeparator: \.isWhitespace).first.map(String.init))
            }
            let disk = try device(hdiutil(["attach", "-nomount"] + raw))
            mounted.append(disk)
            for part in 1...2 {
                let format = Process()
                format.executableURL = URL(fileURLWithPath: "/sbin/newfs_exfat")
                format.arguments = ["-v", "\(name)\(part)", disk.replacingOccurrences(of: "/dev/disk", with: "/dev/rdisk") + "s\(part)"]
                format.standardOutput = FileHandle.nullDevice
                try format.run()
                format.waitUntilExit()
                XCTAssertEqual(format.terminationStatus, 0)
            }
            try hdiutil(["detach", disk, "-force", "-quiet"])
            mounted.removeAll { $0 == disk }
            let root = directory.appendingPathComponent("mnt-\(name)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            mounted.append(try device(hdiutil(["attach", "-nobrowse", "-owners", "off", "-mountroot", root.path] + raw)))
            return try (1...2).map {
                try XCTUnwrap(MountedVolumes().volume(containing: root.appendingPathComponent("\(name)\($0)", isDirectory: true)))
            }
        }
        let volumes = MountedVolumes()
        var changes = volumes.mountChanges()
        XCTAssertEqual(volumes.mountChanges(), changes)
        let first = try image("A")
        XCTAssertNotEqual(volumes.mountChanges(), changes, "a disk came")
        let second = try image("B")
        XCTAssertNotEqual(first[0].url, first[1].url)
        XCTAssertTrue(volumes.areOnOneDisk(first[0], first[1]))
        XCTAssertTrue(volumes.areOnOneDisk(second[1], second[0]))
        XCTAssertFalse(volumes.areOnOneDisk(first[0], second[0]))
        for volume in first + second { XCTAssertTrue(volumes.isDiskImage(volume), volume.name) }
        XCTAssertFalse(volumes.areOnOneDisk(first[0], try XCTUnwrap(volumes.volume(containing: directory))))
        changes = volumes.mountChanges()
        try hdiutil(["detach", second[0].url.path, "-force", "-quiet"])
        // macOS posts the notice a moment later.
        for _ in 0..<200 where volumes.mountChanges() == changes { usleep(10_000) }
        XCTAssertNotEqual(volumes.mountChanges(), changes, "a disk went")
    }

    func testEveryCommonFormat() async throws {
        for (format, megabytes) in [("ExFAT", 24), ("MS-DOS FAT32", 40), ("HFS+", 24), ("APFS", 24)] {
            let name = format.filter { $0.isLetter || $0.isNumber }
            let image = directory.appendingPathComponent("\(name).dmg")
            let label = format.hasPrefix("MS-DOS") ? "PHOTOS" : "Photos"
            try hdiutil(["create", "-quiet", "-fs", format, "-volname", label, "-size", "\(megabytes)m", image.path])
            let mountPoint = directory.appendingPathComponent("mnt-\(name)", isDirectory: true)
            let device = try mount(image, at: mountPoint)
            let volumes = MountedVolumes()
            let volume = try XCTUnwrap(volumes.volume(containing: mountPoint), format)
            XCTAssertFalse(volume.isStartupDisk, format)
            let drive = DriveDestination(
                id: "hot", volumeID: volume.id, volumeName: volume.name, folder: "Album Backup", volumes: volumes)

            try await drive.makeFolder()
            let r = try TestFiles.makeLargeRequest(byteCount: 3 << 20, in: directory, key: "2026/12/\(name).age")
            try await drive.upload(r, resume: nil, saveResume: { _ in }, progress: { _ in })
            let verified = try await drive.verify(r)
            XCTAssertTrue(verified, format)
            let names = try await drive.list(prefix: "").map(\.key)
            XCTAssertEqual(names, [r.key], format)

            // A file that is there already is never replaced, also where the disk cannot rename "only if free".
            var other = r
            other.localFile = try TestFiles.makeLargeRequest(byteCount: 3 << 20, in: directory, key: "x").localFile
            let partial = URL(fileURLWithPath: mountPoint.path + "/Album Backup/\(r.key).partial")
            try FileManager.default.copyItem(at: other.localFile, to: partial)
            XCTAssertEqual(
                LocalFolderDestination.renameWithoutReplacing(
                    partial, URL(fileURLWithPath: mountPoint.path + "/Album Backup/\(r.key)")), EEXIST, format)
            let stillThere = try await drive.verify(r)
            XCTAssertTrue(stillThere, format)

            // Full: an error with the name of the drive, no half file under the final name.
            let big = try TestFiles.makeLargeRequest(
                byteCount: megabytes << 20, in: directory, key: "2026/12/big-\(name).age")
            do {
                try await drive.upload(big, resume: nil, saveResume: { _ in }, progress: { _ in })
                XCTFail("\(format): \(megabytes) MB cannot fit")
            } catch {
                XCTAssertEqual(
                    error as? DestinationError,
                    .takesNoFiles("\(volume.name) is full. Make space on it, or choose another drive."), format)
            }
            let listed = try await drive.list(prefix: "").map(\.key)
            XCTAssertEqual(listed, [r.key], format)
            try await drive.delete(key: big.key)

            // A file that FAT32 cannot hold is refused before anything is written. The file here takes no room (it is
            // all hole), and the other disks are only full.
            let huge = directory.appendingPathComponent("huge")
            FileManager.default.createFile(atPath: huge.path, contents: nil)
            let handle = try FileHandle(forWritingTo: huge)
            try handle.truncate(atOffset: 4 << 30)
            try handle.close()
            if format.hasPrefix("MS-DOS") {
                let request = UploadRequest(
                    localFile: huge, key: "2026/12/huge.age", byteCount: 4 << 30, sha256Hex: "00", crc64: 0)
                do {
                    try await drive.upload(request, resume: nil, saveResume: { _ in }, progress: { _ in })
                    XCTFail("\(format) cannot hold 4 GB")
                } catch {
                    XCTAssertEqual(error as? DestinationError, .misconfigured(
                        "\(volume.name) cannot store a file larger than 4 GB. "
                            + "Format the drive as exFAT or APFS, or choose another one."), format)
                }
                let partial = mountPoint.path + "/Album Backup/2026/12/huge.age.partial"
                XCTAssertFalse(FileManager.default.fileExists(atPath: partial))
            }

            // Pulled out: the mount point stays as an empty folder on the start-up disk.
            try hdiutil(["detach", device, "-force", "-quiet"])
            mounted.removeAll { $0 == device }
            try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
            for _ in 0..<2 {
                do {
                    try await drive.upload(r, resume: nil, saveResume: { _ in }, progress: { _ in })
                    XCTFail("\(format): the drive is not there")
                } catch {
                    XCTAssertEqual(error as? DestinationError, .notConnected(name: volume.name), format)
                }
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: mountPoint.path), [], format)

            // Back under another mount point: the same drive.
            let second = directory.appendingPathComponent("mnt2-\(name)", isDirectory: true)
            let again = try mount(image, at: second)
            let found = try await drive.verify(r)
            XCTAssertTrue(found, format)
            try hdiutil(["detach", again, "-force", "-quiet"])
            mounted.removeAll { $0 == again }

            // Mounted read-only, like an NTFS drive.
            let third = directory.appendingPathComponent("mnt3-\(name)", isDirectory: true)
            let locked = try mount(image, at: third, options: ["-readonly"])
            let kept = try await drive.verify(r)
            XCTAssertTrue(kept, format)
            var next = r
            next.key = "2026/12/next.age"
            do {
                try await drive.upload(next, resume: nil, saveResume: { _ in }, progress: { _ in })
                XCTFail("\(format): the drive is read-only")
            } catch {
                XCTAssertEqual(
                    error as? DestinationError,
                    .takesNoFiles("\(volume.name) is read-only, so Album cannot copy files to it."), format)
            }
            try hdiutil(["detach", locked, "-force", "-quiet"])
            mounted.removeAll { $0 == locked }
        }
    }
}
