import Foundation
import XCTest

@testable import RollShare

/// Swift against the page's own JavaScript, run by Node with new keys every time. Runs whenever `node` is installed.
final class ShareInteropTests: ShareTestCase {
    private let webTests = testDirectory.appendingPathComponent("web-tests")

    func testThePageOpensWhatSwiftWrites() throws {
        for password in [nil, SharePasswordRules.suggestion(), "Cafe\u{301} \u{212B}ngström 한국"] {
            let secret = try ShareSecret.make(password: password)
            let folder = directory.appendingPathComponent(ShareLink.newShareID())
            try FileManager.default.createDirectory(
                at: folder.appendingPathComponent("files"), withIntermediateDirectories: true)

            var plain: [String: Data] = [:]
            var items: [ShareManifest.Item] = []
            for size in [0, 1, ShareCipher.chunkSize, 2 * ShareCipher.chunkSize + 12_345] {
                let id = ShareFiles.newFileID()
                plain[id] = randomData(size)
                try ShareCipher.encrypt(
                    file: write(plain[id]!, id), to: folder.appendingPathComponent(ShareFiles.path(id)), fileID: id,
                    secret: secret)
                items.append(
                    ShareManifest.Item(
                        kind: .photo, name: "Größe \(size) \u{1F4F7}.jpg", width: 3, height: 2, date: nil, preview: id,
                        posterSize: .init(width: 3, height: 2), bytes: .init(preview: Int64(size))))
            }
            let list = ShareManifest(
                title: "Zăpadă \"în\" </script>", createdAt: .now, updatedAt: .now, allowsRAW: false, items: items)
            try list.stored(secret: secret).write(to: folder.appendingPathComponent(ShareFiles.list))
            try ShareOpenFile(secret: secret).data().write(to: folder.appendingPathComponent(ShareFiles.openFile))

            let input = try JSONEncoder().encode(["fragment": secret.fragment, "password": password])
            let output = try node(["support/open-share.mjs", folder.path], input: input)
            struct Opened: Decodable {
                struct File: Decodable { var plain, sealed: String }
                var title: String
                var names: [String]
                var files: [String: File]
            }
            let opened = try JSONDecoder().decode(Opened.self, from: output)
            XCTAssertEqual(opened.title, list.title)
            XCTAssertEqual(opened.names, items.map(\.name))
            for (id, data) in plain {
                XCTAssertEqual(opened.files[id]?.plain, sha256Hex(data))
                let stored = try Data(contentsOf: folder.appendingPathComponent(ShareFiles.path(id)))
                XCTAssertEqual(opened.files[id]?.sealed, sha256Hex(stored), "JavaScript and Swift write the same bytes")
            }
        }
    }

    /// The vectors, the tampering and the loader, in JavaScript: `npm run test:unit` needs no packages.
    func testTheUnitTestsOfThePagePass() throws {
        _ = try node(["--test", "unit/format.test.mjs", "unit/files.test.mjs"])
    }

    private func node(_ arguments: [String], input: Data = Data()) throws -> Data {
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let candidates = (paths + ["/opt/homebrew/bin", "/usr/local/bin"]).map { "\($0)/node" }
        guard let node = candidates.first(where: FileManager.default.isExecutableFile(atPath:)) else {
            throw XCTSkip("Node is not installed")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: node)
        process.arguments = arguments
        process.currentDirectoryURL = webTests
        let stdin = Pipe()
        let stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        try process.run()
        try stdin.fileHandleForWriting.write(contentsOf: input)
        try stdin.fileHandleForWriting.close()
        let output = try stdout.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(decoding: output, as: UTF8.self))
        return output
    }
}
