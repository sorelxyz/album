import Foundation
import XCTest

@testable import RollShare

final class ShareManifestTests: ShareTestCase {
    private func item(_ number: Int, raw: Bool = true) -> ShareManifest.Item {
        ShareManifest.Item(
            kind: .photo, name: "Holiday-\(number).jpg", width: 6000, height: 4000,
            date: ShareDate(Date(timeIntervalSince1970: 1_797_681_802), offsetSeconds: 7200),
            preview: ShareFiles.newFileID(), jpg: ShareFiles.newFileID(), raw: raw ? ShareFiles.newFileID() : nil,
            rawName: raw ? "Holiday-\(number).RW2" : nil, posterSize: .init(width: 2048, height: 1365),
            bytes: .init(preview: 700_000, jpg: 9_000_000, raw: raw ? 38_865_408 : nil))
    }

    private func manifest(_ items: [ShareManifest.Item], title: String = "Grandma's birthday", allowsRAW: Bool = true)
        -> ShareManifest
    {
        ShareManifest(
            title: title, createdAt: Date(timeIntervalSince1970: 1_797_700_000),
            updatedAt: Date(timeIntervalSince1970: 1_797_700_100), allowsRAW: allowsRAW, items: items)
    }

    func testTheListMatchesTheVectorInBothDirections() throws {
        let vectors = try ShareVectors.load()
        let secret = try vectors.secret(vectors.list.secret)
        let stored = Data(hexBytes(vectors.list.stored))

        let opened = try ShareManifest(stored: stored, secret: secret)
        XCTAssertEqual(opened.title, "Zăpadă în București")
        XCTAssertEqual(opened.items.first?.rawName, "P1055415.RW2")
        XCTAssertEqual(opened.items.first?.date?.offsetSeconds, 7200)
        XCTAssertEqual(opened.items.first?.bytes.raw, 38_865_408)

        let sealed = try ShareManifest.seal(
            Data(vectors.list.json.utf8), edition: hexBytes(vectors.list.edition), secret: secret)
        XCTAssertEqual(sealed, stored)
    }

    func testRoundTrip() throws {
        let secret = try ShareSecret.make(password: nil)
        let video = ShareManifest.Item(
            kind: .video, name: "Clip.mp4", width: 1920, height: 1080, date: nil, preview: ShareFiles.newFileID(),
            video: ShareFiles.newFileID(), posterSize: .init(width: 1920, height: 1080),
            bytes: .init(preview: 1, video: 2))
        let list = manifest([item(1), item(2, raw: false), video])
        XCTAssertEqual(try ShareManifest(stored: list.stored(secret: secret), secret: secret), list)
    }

    func testDatesKeepTheClockOfTheCamera() throws {
        for (offset, text) in [
            (7200, "2026-12-19T14:03:22+02:00"), (0, "2026-12-19T12:03:22Z"), (-12_600, "2026-12-19T08:33:22-03:30"),
            (20_700, "2026-12-19T17:48:22+05:45"),
        ] {
            let date = ShareDate(Date(timeIntervalSince1970: 1_797_681_802), offsetSeconds: offset)
            XCTAssertEqual(date.text, text)
            XCTAssertEqual(ShareDate(text: text), date)
        }
        XCTAssertNil(ShareDate(text: "yesterday"))
    }

    /// The same key and nonce for two versions of the list would give both away. Every write has its own key.
    func testANewVersionOfTheListHasANewKey() throws {
        let secret = try ShareSecret.make(password: nil)
        let list = manifest([item(1)])
        let first = try list.stored(secret: secret)
        let second = try list.stored(secret: secret)
        XCTAssertNotEqual(first.prefix(16), second.prefix(16))
        // With one key stream the stored bytes of the same list would be equal.
        let equal = zip(first.dropFirst(16), second.dropFirst(16)).filter { $0 == $1 }.count
        XCTAssertLessThan(Double(equal), Double(first.count) * 0.05)
        // The first bytes belong to the file: another edition does not open it.
        XCTAssertThrowsShareError(
            .damaged, try ShareManifest(stored: second.prefix(16) + first.dropFirst(16), secret: secret))
        XCTAssertThrowsShareError(.damaged, try ShareManifest(stored: first.prefix(10), secret: secret))
    }

    func testNothingOfTheListIsInAStoredByte() throws {
        let secret = try ShareSecret.make(password: "kanu-tobi-lise")
        let items = (1...40).map { item($0) }
        let picture = Data("JPEG of the birthday cake".utf8)
        let photo = try write(picture, "cake.jpg")
        let sealed = directory.appendingPathComponent("sealed")
        try ShareCipher.encrypt(file: photo, to: sealed, fileID: items[0].preview, secret: secret)

        var stored = SharePage.files.map(\.data)
        stored.append(try ShareOpenFile(secret: secret).data())
        stored.append(try manifest(items).stored(secret: secret))
        stored.append(try Data(contentsOf: sealed))
        let names = SharePage.files.map(\.name) + [ShareFiles.openFile, ShareFiles.list] + items.map { ShareFiles.path($0.preview) }

        var secrets = ["Grandma", "birthday", "Holiday", ".RW2", "2026-12-19", "2026-12-20", "kanu-tobi", secret.fragment]
        secrets.append(secret.linkKey.base64EncodedString())
        for text in secrets {
            for bytes in stored { XCTAssertNil(bytes.range(of: Data(text.utf8)), text) }
            for name in names { XCTAssertFalse(name.contains(text), text) }
        }
        for key in [secret.linkKey, secret.shareKey.withUnsafeBytes { Data($0) }] {
            for bytes in stored { XCTAssertNil(bytes.range(of: key)) }
        }
    }

    func testWithoutRAWTheListHasNoTraceOfIt() throws {
        let list = manifest([item(1), item(2)], allowsRAW: false)
        XCTAssertTrue(list.items.allSatisfy { $0.raw == nil && $0.rawName == nil && $0.bytes.raw == nil && $0.jpg != nil })
        let json = String(decoding: try list.json(), as: UTF8.self)
        XCTAssertFalse(json.contains("RW2"))
        XCTAssertFalse(json.contains("\"raw"))
    }

    func testAWrongFileIDNeverGetsIntoAList() throws {
        let secret = try ShareSecret.make(password: nil)
        let bad = ShareManifest.Item(
            kind: .photo, name: "a.jpg", width: 1, height: 1, date: nil, preview: "../../other",
            posterSize: .init(width: 1, height: 1), bytes: .init(preview: 1))
        XCTAssertThrowsShareError(.invalidFileID, try manifest([bad]).stored(secret: secret))
    }

    func testAListOfANewerVersionIsNotRead() throws {
        let secret = try ShareSecret.make(password: nil)
        let sealed = try ShareManifest.seal(Data(#"{"version":2,"title":7}"#.utf8), edition: randomData(16).map { $0 }, secret: secret)
        XCTAssertThrowsShareError(.unsupportedVersion, try ShareManifest(stored: sealed, secret: secret))
    }
}
