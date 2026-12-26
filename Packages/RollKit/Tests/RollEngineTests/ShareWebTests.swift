import Foundation
import ImageIO
import RollCore
@testable import RollEngine
@testable import RollIngest
import RollShare
import XCTest

/// The engine with its real client against a bucket on this Mac: "Test sharing", new links, an update, a deleted photo and
/// a stop. Then browsers open the links (`RollShareTests/web-tests/engine`), which starts this test and the bucket:
///
///     npm run test:engine
final class ShareWebTests: XCTestCase {
    /// What the browser tests know of a link. The hashes are of the files that Swift reads as a visitor.
    struct Link: Encodable {
        var id: String
        var url: String
        var path: String
        var fragment: String
        var password: String?
        var title: String
        var items: [ShareManifest.Item] = []
        var plain: [String: String] = [:]
        /// SHA-256 of the RAW file in the library.
        var rawFile: String?
        /// The files that were in the link before.
        var left: [String] = []
        /// Everything that a stopped link had.
        var names: [String] = []

        init(_ share: ShareSummary, password: String? = nil) throws {
            id = share.id
            url = share.url.absoluteString
            path = "s/\(share.id)/index.html"
            fragment = try XCTUnwrap(share.url.fragment)
            self.password = password
            title = share.title
        }
    }

    func testMakeTheLinksForTheBrowserTests() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let endpoint = environment["ROLL_SHARE_S3"], let output = environment["ROLL_SHARE_LINKS"] else {
            throw XCTSkip("Only for the browser tests")
        }
        XCTAssertTrue(endpoint.hasPrefix("http://127.0.0.1:"), "only a bucket on this Mac")
        let h = try ShareHarness(self)
        // The real client and the real visitor of "Test sharing".
        h.hooks.store = nil
        h.hooks.read = nil
        // A real video for the browsers, made on the processor: a test never uses the video hardware.
        h.hooks.makeVideo = { original, copy in
            try await VideoCopy.write(
                from: original, contentHash: nil, to: copy, codec: .h264, options: .init(usesHardwareEncoder: false),
                willEncode: {}, progress: { _ in })
        }
        h.hooks.allowsHTTP = true
        h.base.config.shareStorage = nil
        try h.start()
        let result = try await h.engine.testShareStorage(
            ShareStorageSettings(endpoint: endpoint, region: "r1", bucket: "album-shares", accessKeyID: "SHAREKEY"),
            secret: "share-secret-key")
        XCTAssertEqual(result, DestinationTestResult(ok: true, message: "Sharing works."))

        // An album, then one photo is deleted and one is new.
        let title = "A summer in Rome"
        let raw = try Data(contentsOf: Fixtures.require(Fixtures.rw2))
        try h.add("Fountain.jpeg", ShareHarness.jpeg(shade: 0.1, width: 1200, height: 800), to: title)
        let deleted = try h.add("Mistake.jpeg", ShareHarness.jpeg(shade: 0.3), to: title)
        try h.add("P1055415.RW2", raw, to: title, size: .init(width: 6000, height: 4000))
        let clip = try Fixtures.require(Fixtures.directory.appendingPathComponent("clip_hevc.mov"))
        try h.add("Scooter.mov", Data(contentsOf: clip), kind: .video, to: title)
        let rome = try await h.share(title)
        var link = try Link(rome)
        let before = try await Self.read(link)
        XCTAssertEqual(before.list.items.count, 4)
        try await h.engine.deleteAssets(ids: [deleted])
        try await h.base.wait(timeout: 30, "the photo to leave") { try h.engine.catalog.deletedAssetsInShares().isEmpty }
        try h.add("Evening.jpeg", ShareHarness.jpeg(shade: 0.7, width: 800, height: 1200), to: title, size: .init(width: 800, height: 1200))
        try await h.engine.updateShare(id: rome.id)
        try await h.waitUntilReady(rome.id)
        let after = try await Self.read(link)
        (link.items, link.plain, link.rawFile) = (after.list.items, after.plain, sha256Hex(raw))
        link.left = Set(before.plain.keys).subtracting(after.plain.keys).sorted()

        // A password, without RAW files.
        let password = SharePasswordRules.suggestion()
        try h.add("P1055416.RW2", raw + Data([0]), to: "Only for the family", size: .init(width: 6000, height: 4000))
        let family = try await h.share("Only for the family", password: password, allowsRAW: false)
        var second = try Link(family, password: password)
        let opened = try await Self.read(second)
        (second.items, second.plain) = (opened.list.items, opened.plain)
        XCTAssertNil(opened.list.items.first?.raw)

        // A link that worked and is stopped.
        try h.add("Secret garden.jpeg", ShareHarness.jpeg(shade: 0.9), to: "The surprise")
        let surprise = try await h.share("The surprise")
        var third = try Link(surprise)
        third.names = try await SharePage.files.map(\.name) + [ShareFiles.openFile, ShareFiles.list]
            + Self.read(third).plain.keys.map(ShareFiles.path)
        try await h.engine.stopShare(id: surprise.id)
        try await h.waitUntilGone(surprise.id)
        await h.engine.stop()

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(["rome": link, "family": second, "stopped": third]).write(to: URL(fileURLWithPath: output))
    }

    /// Reads a link as a visitor: over the network, without a key of the storage. No picture may have a place in it.
    static func read(_ link: Link) async throws -> (list: ShareManifest, plain: [String: String]) {
        let folder = try XCTUnwrap(URL(string: link.url)).deletingLastPathComponent()
        func get(_ name: String) async throws -> Data {
            let request = URLRequest(url: folder.appending(path: name), cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
            let (data, response) = try await URLSession.shared.data(for: request)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, name)
            return data
        }
        let open = try JSONDecoder().decode(ShareOpenFile.self, from: await get(ShareFiles.openFile))
        var key = link.fragment.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        key += String(repeating: "=", count: (4 - key.count % 4) % 4)
        let secret = try ShareSecret(linkKey: XCTUnwrap(Data(base64Encoded: key)), salt: open.salt, password: link.password)
        let list = try ShareManifest(stored: await get(ShareFiles.list), secret: secret)
        var plain: [String: String] = [:]
        for item in list.items {
            for id in [item.preview, item.jpg, item.raw, item.video].compactMap(\.self) {
                let data = try ShareCipher.decrypt(data: await get(ShareFiles.path(id)), fileID: id, secret: secret)
                plain[id] = sha256Hex(data)
                if id == item.preview || id == item.jpg {
                    XCTAssertNil(try ShareHarness.properties(data)[kCGImagePropertyGPSDictionary], item.name)
                }
            }
        }
        return (list, plain)
    }
}
