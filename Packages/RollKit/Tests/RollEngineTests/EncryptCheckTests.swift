import Foundation
import RollCore
@testable import RollCrypto
@testable import RollEngine
import RollIngest
@testable import RollSync
import Synchronization
import XCTest

/// The original is hashed in the same read that encrypts it, and the job checksums come from that
/// encryption (final review I2).
final class EncryptCheckTests: XCTestCase {
    func testAChangedReadDuringEncryptionIsRefused() async throws {
        let h = try EngineHarness(self)
        let changedOnce = Mutex(false)
        // The local copy changes after the import verified it and before the encryption reads it.
        let engine = try h.makeEngine(beforeEncrypt: { url in
            guard changedOnce.withLock({ done in defer { done = true }; return !done }) else { return }
            guard let handle = try? FileHandle(forUpdating: url) else { return }
            try? handle.seek(toOffset: 1_000_000)
            let old = (try? handle.read(upToCount: 1))?.first ?? 0
            try? handle.seek(toOffset: 1_000_000)
            try? handle.write(contentsOf: Data([old ^ 0x01]))
            try? handle.close()
        })
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        let asset = try XCTUnwrap(engine.catalog.search(SearchQuery()).first)

        try await h.wait(timeout: 30, "the attention message") {
            if case .attention(let message) = await engine.status().health {
                return message == "P1000001.RW2: the local copy changed since import"
            }
            return false
        }
        XCTAssertEqual(try engine.catalog.jobs(assetID: asset.id!), [])
        XCTAssertEqual(
            regularFiles(under: h.staging).filter { $0.hasPrefix(asset.remoteID) }, [], "the staged file is discarded")
    }

    func testJobChecksumsMatchTheStagedFile() async throws {
        let h = try EngineHarness(self)
        let engine = try h.makeEngine(start: false)
        let card = try h.makeCard(names: ["P1000001.RW2"])
        try await h.importCard(card, into: engine)
        let asset = try XCTUnwrap(engine.catalog.search(SearchQuery()).first)
        let jobs = try engine.catalog.jobs(assetID: asset.id!)
        XCTAssertEqual(jobs.count, 4)
        for job in jobs {
            let file = URL(fileURLWithPath: job.localFile)
            XCTAssertEqual(job.sha256Hex, try sha256Hex(of: file), job.remoteKey)
            XCTAssertEqual(job.crc64Unsigned, try CRC64NVME.checksum(file: file), job.remoteKey)
            XCTAssertEqual(job.byteCount, try XCTUnwrap(
                FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber).int64Value)
        }
        let original = try XCTUnwrap(jobs.first { $0.role == .original })
        let plain = try Age.decrypt(Data(contentsOf: URL(fileURLWithPath: original.localFile)), identities: [h.daily])
        XCTAssertEqual(plain.count, Int(asset.byteSize))
    }
}
