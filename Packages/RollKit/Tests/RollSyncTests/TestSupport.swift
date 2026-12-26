import CryptoKit
import Foundation
import Synchronization
import XCTest
@testable import RollSync

enum TestFiles {
    static func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("RollSyncTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func randomData(count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        var data = Data(count: count)
        data.withUnsafeMutableBytes { raw in
            let words = raw.bindMemory(to: UInt8.self)
            var index = 0
            while index < count {
                var value = generator.next()
                withUnsafeBytes(of: &value) { bytes in
                    for byte in bytes where index < count {
                        words[index] = byte
                        index += 1
                    }
                }
            }
        }
        return data
    }

    /// Writes `data` to a new file in `directory` and returns an `UploadRequest` for it.
    static func makeRequest(data: Data, in directory: URL, key: String) throws -> UploadRequest {
        let file = directory.appendingPathComponent("source-\(UUID().uuidString).bin")
        try data.write(to: file)
        return UploadRequest(
            localFile: file,
            key: key,
            byteCount: Int64(data.count),
            sha256Hex: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
            crc64: CRC64NVME.checksum(data)
        )
    }

    /// Writes `byteCount` random bytes to a file in 1 MiB blocks without holding them all in memory.
    static func makeLargeRequest(byteCount: Int, in directory: URL, key: String) throws -> UploadRequest {
        let file = directory.appendingPathComponent("source-\(UUID().uuidString).bin")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        var hasher = SHA256()
        var crc: UInt64 = 0
        var remaining = byteCount
        while remaining > 0 {
            let block = randomData(count: min(remaining, 1 << 20))
            try handle.write(contentsOf: block)
            hasher.update(data: block)
            crc = block.withUnsafeBytes { CRC64NVME.update(crc, $0) }
            remaining -= block.count
        }
        try handle.close()
        return UploadRequest(
            localFile: file,
            key: key,
            byteCount: Int64(byteCount),
            sha256Hex: hasher.finalize().map { String(format: "%02x", $0) }.joined(),
            crc64: crc
        )
    }
}

/// Collects resume states that an upload saves.
final class ResumeRecorder: Sendable {
    private let state = Mutex<[Data]>([])

    var saved: [Data] { state.withLock { $0 } }
    var last: Data? { state.withLock { $0.last } }

    func record(_ data: Data) {
        state.withLock { $0.append(data) }
    }
}

/// Collects progress reports.
final class ProgressRecorder: Sendable {
    private let state = Mutex<[TransferProgress]>([])
    var values: [TransferProgress] { state.withLock { $0 } }
    func record(_ value: TransferProgress) { state.withLock { $0.append(value) } }
}
