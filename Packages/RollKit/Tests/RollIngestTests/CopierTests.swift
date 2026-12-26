import CryptoKit
import Foundation
import XCTest
@testable import RollIngest

final class CopierTests: XCTestCase {
    private func makeSource(in dir: URL, name: String = "source.bin", byteCount: Int = 20 * 1024 * 1024) throws -> URL {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        for i in stride(from: 0, to: byteCount, by: 4096) { bytes[i] = UInt8.random(in: 0...255) }
        bytes[byteCount - 1] = UInt8.random(in: 0...255)
        let url = dir.appendingPathComponent(name)
        try Data(bytes).write(to: url)
        return url
    }

    private func sha256Hex(_ url: URL) throws -> String {
        SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
    }

    private func contents(_ dir: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
    }

    func testCopyVerifiesAndIsAtomic() throws {
        let tmp = try makeTemporaryDirectory(self)
        let source = try makeSource(in: tmp)
        let destDir = tmp.appendingPathComponent("dest/2023/09", isDirectory: true)
        var reports: [Int64] = []

        let result = try VerifiedCopier.copy(from: source, toDirectory: destDir, fileName: "P1000001.RW2",
                                             progress: { reports.append($0) })

        XCTAssertEqual(result.sha256Hex, try sha256Hex(source))
        XCTAssertEqual(result.byteCount, 20 * 1024 * 1024)
        XCTAssertEqual(result.destination.lastPathComponent, "P1000001.RW2")
        XCTAssertEqual(try sha256Hex(result.destination), result.sha256Hex)
        XCTAssertEqual(try contents(destDir), ["P1000001.RW2"])
        XCTAssertEqual(reports.last, 20 * 1024 * 1024)
        XCTAssertEqual(reports, reports.sorted())
    }

    func testCopyIsIdempotent() throws {
        let tmp = try makeTemporaryDirectory(self)
        let source = try makeSource(in: tmp, byteCount: 1_000_000)
        let destDir = tmp.appendingPathComponent("dest", isDirectory: true)

        var first = try VerifiedCopier.copy(from: source, toDirectory: destDir, fileName: "a.RW2", progress: { _ in })
        let second = try VerifiedCopier.copy(from: source, toDirectory: destDir, fileName: "a.RW2", progress: { _ in })

        XCTAssertTrue(first.moved)
        XCTAssertFalse(second.moved, "the file was there already")
        first.moved = false
        XCTAssertEqual(first, second)
        XCTAssertEqual(try contents(destDir), ["a.RW2"])
    }

    func testCopyFailsCleanlyWhenSourceDisappears() throws {
        let tmp = try makeTemporaryDirectory(self)
        let source = try makeSource(in: tmp)
        let destDir = tmp.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        var calls = 0

        XCTAssertThrowsError(try VerifiedCopier.copy(from: source, toDirectory: destDir, fileName: "a.RW2", progress: { _ in
            calls += 1
            if calls == 1 { try? FileManager.default.removeItem(at: source) }
        }))
        XCTAssertEqual(try contents(destDir), [])
    }

    func testCopySurfacesWriteFailure() throws {
        struct FullDiskSink: FileSink {
            func write(_ data: UnsafeRawBufferPointer) throws { throw POSIXError(.ENOSPC) }
        }
        let tmp = try makeTemporaryDirectory(self)
        let source = try makeSource(in: tmp, byteCount: 1_000_000)
        let destDir = tmp.appendingPathComponent("dest", isDirectory: true)

        XCTAssertThrowsError(try VerifiedCopier.copy(from: source, toDirectory: destDir, fileName: "a.RW2",
                                                     progress: { _ in }, sinkFactory: { _ in FullDiskSink() })) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .ENOSPC)
        }
        XCTAssertEqual(try contents(destDir), [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testNameCollisionWithDifferentContent() throws {
        let tmp = try makeTemporaryDirectory(self)
        let source = try makeSource(in: tmp, byteCount: 1_000_000)
        let destDir = tmp.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
        try Data("other content".utf8).write(to: destDir.appendingPathComponent("P1000001.RW2"))

        let result = try VerifiedCopier.copy(from: source, toDirectory: destDir, fileName: "P1000001.RW2", progress: { _ in })
        XCTAssertEqual(result.destination.lastPathComponent, "P1000001 (2).RW2")
        XCTAssertEqual(try sha256Hex(result.destination), try sha256Hex(source))

        let again = try VerifiedCopier.copy(from: source, toDirectory: destDir, fileName: "P1000001.RW2", progress: { _ in })
        XCTAssertEqual(again.destination, result.destination)
        XCTAssertEqual(try contents(destDir), ["P1000001 (2).RW2", "P1000001.RW2"])
    }

    func testEmptyFileCopies() throws {
        let tmp = try makeTemporaryDirectory(self)
        let source = tmp.appendingPathComponent("empty.bin")
        try Data().write(to: source)
        let destDir = tmp.appendingPathComponent("dest", isDirectory: true)
        let result = try VerifiedCopier.copy(from: source, toDirectory: destDir, fileName: "empty.bin", progress: { _ in })
        XCTAssertEqual(result.byteCount, 0)
        XCTAssertEqual(result.sha256Hex, "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    }
}

// MARK: - Fix round 1

extension CopierTests {
    /// Pages of `url` that are resident in the unified buffer cache (mincore on a fresh mapping).
    private func residentPages(_ url: URL) throws -> (resident: Int, total: Int) {
        let fd = open(url.path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        var info = stat()
        XCTAssertEqual(fstat(fd, &info), 0)
        let length = Int(info.st_size)
        guard length > 0 else { return (0, 0) }
        let map = mmap(nil, length, PROT_READ, MAP_SHARED, fd, 0)
        XCTAssertNotEqual(map, MAP_FAILED)
        defer { munmap(map, length) }
        let pageSize = Int(getpagesize())
        let pages = (length + pageSize - 1) / pageSize
        var vector = [CChar](repeating: 0, count: pages)
        XCTAssertEqual(mincore(map, length, &vector), 0)
        return (vector.filter { Int32($0) & MINCORE_INCORE != 0 }.count, pages)
    }

    func testVerifyReadFindsNoCachedPages() throws {
        let tmp = try makeTemporaryDirectory(self)
        // 20 MiB + 1234 bytes: two full 8 MiB blocks, one partial block and an unaligned tail.
        let source = try makeSource(in: tmp, byteCount: 20 * 1024 * 1024 + 1234)
        let destDir = tmp.appendingPathComponent("dest", isDirectory: true)
        var observed: (resident: Int, total: Int)?

        let result = try VerifiedCopier.copy(
            from: source, toDirectory: destDir, fileName: "a.RW2", progress: { _ in },
            sinkFactory: nil, beforeVerify: { observed = try? self.residentPages($0) })

        let pages = try XCTUnwrap(observed)
        XCTAssertGreaterThan(pages.total, 1000)
        XCTAssertEqual(pages.resident, 0, "\(pages.resident) of \(pages.total) pages were in the cache before the verify read")
        XCTAssertEqual(try sha256Hex(result.destination), try sha256Hex(source))
    }

    func testFullSyncFallsBackOnlyWhenUnsupported() throws {
        for code in [ENOTSUP, ENOTTY, EINVAL] {
            var fellBack = false
            XCTAssertNoThrow(try VerifiedCopier.fullSync(
                3, fullFsync: { _ in errno = code; return -1 }, plainFsync: { _ in fellBack = true; return 0 }))
            XCTAssertTrue(fellBack, "errno \(code)")
        }
        var fellBack = false
        XCTAssertThrowsError(try VerifiedCopier.fullSync(
            3, fullFsync: { _ in errno = EIO; return -1 }, plainFsync: { _ in fellBack = true; return 0 })) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .EIO)
        }
        XCTAssertFalse(fellBack)
    }
}
