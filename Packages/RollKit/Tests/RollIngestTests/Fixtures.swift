import Foundation
import XCTest
@testable import RollIngest

/// Locates the git-ignored fixtures made by `scripts/fetch-fixtures.sh`.
enum Fixtures {
    static let directory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures", isDirectory: true)

    static var rw2: URL { directory.appendingPathComponent("P1055415.RW2") }
    static var hevcClip: URL { directory.appendingPathComponent("clip_hevc.mov") }
    static var h264Clip: URL { directory.appendingPathComponent("clip_h264.mp4") }

    /// Returns the fixture URL, or skips the test when the fixture is absent.
    static func require(_ url: URL) throws -> URL {
        try XCTSkipUnless(
            FileManager.default.fileExists(atPath: url.path),
            "Fixture \(url.lastPathComponent) is absent; run scripts/fetch-fixtures.sh"
        )
        return url
    }
}

/// A temporary directory that is removed by `tearDown`.
func makeTemporaryDirectory(_ testCase: XCTestCase) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("RollIngestTests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    testCase.addTeardownBlock { try? FileManager.default.removeItem(at: url) }
    return url
}

/// The hash that the catalog has for this file.
func contentHash(of url: URL) throws -> String { try VerifiedCopier.sha256(of: url).0 }
