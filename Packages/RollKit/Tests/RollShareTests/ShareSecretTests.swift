import CryptoKit
import Foundation
import XCTest

@testable import RollShare

final class ShareSecretTests: XCTestCase {
    func testEverySecretIsNew() throws {
        let secrets = try (0..<20).map { _ in try ShareSecret.make(password: nil) }
        XCTAssertEqual(Set(secrets.map(\.linkKey)).count, 20)
        XCTAssertEqual(Set(secrets.map(\.salt)).count, 20)
        XCTAssertTrue(secrets.allSatisfy { $0.linkKey.count == 32 && $0.salt.count == 32 && !$0.hasPassword })
    }

    func testTheFragmentIsTheKeyAndNeedsNoEscaping() throws {
        for _ in 0..<50 {
            let secret = try ShareSecret.make(password: nil)
            XCTAssertEqual(secret.fragment.count, 43)
            XCTAssertNotNil(secret.fragment.wholeMatch(of: /[A-Za-z0-9_-]{42}[A-Za-z0-9]/))
            XCTAssertEqual(ShareSecret.linkKey(fragment: secret.fragment), secret.linkKey)
        }
        XCTAssertNil(ShareSecret.linkKey(fragment: "too-short"))
    }

    func testTheSavedPartsMakeTheSameSecret() throws {
        // The catalog saves the derived key and never the password.
        let secret = try ShareSecret.make(password: "kanu-tobi-lise")
        let saved = try ShareSecret(
            linkKey: secret.linkKey, salt: secret.salt, shareKey: secret.shareKey, hasPassword: true)
        XCTAssertEqual(saved, secret)
    }

    func testWrongSizesAndShortPasswordsAreRefused() {
        let good = randomData(32)
        XCTAssertThrowsShareError(.invalidSecret, try ShareSecret(linkKey: randomData(31), salt: good, password: nil))
        XCTAssertThrowsShareError(.invalidSecret, try ShareSecret(linkKey: good, salt: Data(), password: nil))
        XCTAssertThrowsShareError(
            .invalidSecret,
            try ShareSecret(linkKey: good, salt: good, shareKey: SymmetricKey(size: .bits128), hasPassword: false))
        XCTAssertThrowsShareError(.passwordRefused(.tooShort), try ShareSecret.make(password: "seven77"))
        // An empty field is not "no password".
        XCTAssertThrowsShareError(.passwordRefused(.tooShort), try ShareSecret.make(password: ""))
    }

    func testPrintingASecretShowsNoKey() throws {
        let secret = try ShareSecret.make(password: nil)
        var dumped = ""
        dump(secret, to: &dumped)
        for text in ["\(secret)", String(reflecting: secret), dumped] {
            XCTAssertFalse(text.contains(secret.fragment))
            XCTAssertFalse(text.contains("bytes"), text)
        }
    }

    func testTheOpenFileHoldsFourFieldsOnly() throws {
        for password in [nil, "kanu-tobi-lise"] {
            let secret = try ShareSecret.make(password: password)
            let data = try ShareOpenFile(secret: secret).data()
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(Set(object.keys), ["version", "salt", "needsPassword", "iterations"])
            XCTAssertEqual(object["version"] as? Int, 1)
            XCTAssertEqual(object["needsPassword"] as? Bool, password != nil)
            XCTAssertEqual(object["iterations"] as? Int, 600_000)
            XCTAssertEqual(try JSONDecoder().decode(ShareOpenFile.self, from: data).salt, secret.salt)
        }
    }

    func testTheLink() throws {
        let secret = try ShareSecret.make(password: nil)
        let id = ShareLink.newShareID()
        XCTAssertNotNil(id.wholeMatch(of: /[0-9a-f]{32}/))
        for address in ["https://store.example/bucket", "https://store.example/bucket/"] {
            let link = ShareLink.url(publicAddress: try XCTUnwrap(URL(string: address)), shareID: id, secret: secret)
            XCTAssertEqual(link.absoluteString, "https://store.example/bucket/s/\(id)/index.html#\(secret.fragment)")
        }
    }
}

final class SharePasswordRulesTests: XCTestCase {
    func testShortPasswordsAreRefused() {
        XCTAssertEqual(SharePasswordRules.check(""), .tooShort)
        XCTAssertEqual(SharePasswordRules.check("1234567"), .tooShort)
        XCTAssertNil(SharePasswordRules.check("12345678"))
        // Accents typed as separate characters do not make a password longer.
        XCTAssertEqual(SharePasswordRules.check("e\u{301}e\u{301}e\u{301}e\u{301}"), .tooShort)
        XCTAssertNil(SharePasswordRules.check("été à Nice"))
    }

    func testPasswordsThatPeopleCannotTypeAreRefused() {
        XCTAssertEqual(SharePasswordRules.check(" 12345678"), .spaceAtTheEnds)
        XCTAssertEqual(SharePasswordRules.check("12345678\n"), .spaceAtTheEnds)
        XCTAssertEqual(SharePasswordRules.check("        "), .tooShort)
        XCTAssertEqual(SharePasswordRules.check("1234\n5678"), .cannotBeTyped)
        XCTAssertEqual(SharePasswordRules.check("1234\t5678"), .cannotBeTyped)
    }

    func testTheSuggestionIsStrongAndEasyToSay() {
        let bits = Double(SharePasswordRules.suggestedWordCount) * log2(Double(SharePasswordRules.words.count))
        XCTAssertGreaterThanOrEqual(bits, 80)
        XCTAssertEqual(Set(SharePasswordRules.words).count, SharePasswordRules.words.count)

        let suggestions = (0..<200).map { _ in SharePasswordRules.suggestion() }
        XCTAssertEqual(Set(suggestions).count, 200)
        for suggestion in suggestions {
            XCTAssertNil(SharePasswordRules.check(suggestion))
            XCTAssertNotNil(
                suggestion.wholeMatch(of: /[bdfgklmnprstvz][aeiou][bdfgklmnprstvz][aeiou](-[a-z]{4}){6}/), suggestion)
        }
    }
}
