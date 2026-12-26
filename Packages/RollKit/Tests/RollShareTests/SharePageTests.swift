import Foundation
import XCTest

@testable import RollShare

/// What the page may do, read from its sources. What it does is tested in the browsers (`web-tests/browser`).
final class SharePageTests: XCTestCase {
    private func text(_ name: String) throws -> String {
        String(decoding: try XCTUnwrap(SharePage.files.first { $0.name == name }).data, as: UTF8.self)
    }

    func testThePageIsEveryFileOfTheFolder() throws {
        let folder = testDirectory.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/RollShare/Resources")
        XCTAssertEqual(
            Set(SharePage.files.map(\.name)), Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)))
        for file in SharePage.files {
            XCTAssertEqual(file.data, try Data(contentsOf: folder.appendingPathComponent(file.name)), file.name)
            let type = ["html": "text/html", "css": "text/css", "js": "text/javascript"][(file.name as NSString).pathExtension]
            XCTAssertEqual(file.contentType, "\(type ?? "?"); charset=utf-8", file.name)
        }
        XCTAssertEqual(SharePage.files.last?.name, "index.html")
    }

    func testThePolicyOfThePage() throws {
        let html = try text("index.html")
        let policy = try XCTUnwrap(html.firstMatch(of: /http-equiv="Content-Security-Policy" content="([^"]+)"/)).1
        XCTAssertEqual(
            policy,
            "default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; img-src blob:; media-src blob:; "
                + "base-uri 'none'; form-action 'none'")
        XCTAssertTrue(html.contains(#"<meta name="referrer" content="no-referrer">"#))
        XCTAssertTrue(html.contains(#"<meta name="robots" content="noindex, nofollow, noarchive">"#))
        // The policy blocks these, so they would only be dead code.
        XCTAssertNil(html.firstMatch(of: /<style|<script(?![^>]+src=)|\sstyle=|\son[a-z]+=/))
    }

    func testThePageHasNoAddressOfAnotherPlaceAndNoWayToAddMarkup() throws {
        for file in SharePage.files {
            let source = String(decoding: file.data, as: UTF8.self)
                .replacingOccurrences(of: "http://www.w3.org/2000/svg", with: "")
            XCTAssertNil(source.firstMatch(of: /https?:\/\//), file.name)
            XCTAssertNil(
                source.firstMatch(
                    of: /innerHTML|outerHTML|insertAdjacentHTML|document\.write|\beval\b|new Function|localStorage|sessionStorage|document\.cookie|serviceWorker|sendBeacon/),
                file.name)
            if file.name.hasSuffix(".css") { XCTAssertNil(source.firstMatch(of: /url\(|@import/)) }
            // Relative addresses only, so a share works in every folder.
            XCTAssertNil(source.firstMatch(of: /(?:src|href)="\/|fetch\(['"`]\/|from '\//), file.name)
        }
    }

    func testThePagesWordsAreInOneTable() throws {
        // index.html has no words of its own, except for a page whose script does not run.
        let html = try text("index.html")
            .replacing(/<!--.*?-->/.dotMatchesNewlines(), with: "").replacing(/<title>.*?<\/title>/, with: "")
            .replacing(/<noscript>.*?<\/noscript>/, with: "").replacing(/<p class="sentence late".*?<\/p>/, with: "")
        let words = html.replacing(/<[^>]+>/, with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(words, "")
        let table = try text("words.js")
        XCTAssertTrue(table.contains("downloadJPG: 'Download JPG'"))
        XCTAssertTrue(table.contains("downloadRAW: 'Download RAW'"))
        XCTAssertNil(table.firstMatch(of: /'[^'\n]*!'/))
    }
}
