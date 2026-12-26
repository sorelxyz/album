import CryptoKit
import Foundation
@testable import RollCrypto
@testable import RollEngine
import XCTest

final class LibraryInformationTests: XCTestCase {
    private let daily = AgeIdentity.generate()
    private let recovery = AgeIdentity.generate()

    private func information(_ number: Int, _ suffix: String, mac: String = "mac") -> LibraryInformation {
        LibraryInformation(
            number: number, suffix: suffix, libraryID: "library", dailyRecipient: daily.recipient.bech32,
            recoveryRecipient: recovery.recipient.bech32, activeMac: .init(id: mac, name: "Mac"),
            date: Date(timeIntervalSince1970: 1_800_000_000), appVersion: "3")
    }

    func testRoundTrip() throws {
        let made = information(12, "ab3z")
        XCTAssertEqual(made.remoteKey, "library/000012-ab3z.json.age")
        let data = try made.sealed(daily: daily)
        XCTAssertEqual(try LibraryInformation.open(data, remoteKey: made.remoteKey, daily: daily), made)
        // The paper key opens the file as well, for a person without the app.
        XCTAssertNoThrow(try Age.decrypt(data, identities: [recovery]))
        XCTAssertNil(data.range(of: Data("library".utf8)))
    }

    /// Anybody can encrypt to the public keys. Without the daily key, nothing that they make counts.
    func testWhatAStrangerMakesIsNotValid() throws {
        let made = information(1, "aaaa")
        let data = try made.sealed(daily: daily)
        func expectInvalid(_ data: Data, _ key: String, _ what: String) {
            XCTAssertThrowsError(try LibraryInformation.open(data, remoteKey: key, daily: daily), what) {
                XCTAssertEqual($0 as? LibraryInformation.ReadError, .notValid, what)
            }
        }
        expectInvalid(data, "library/000002-aaaa.json.age", "an old object with a higher number")
        expectInvalid(data, "library/000001-aaab.json.age", "another random part")
        expectInvalid(data, "library/1-aaaa.json.age", "a name that Album does not make")
        expectInvalid(try made.sealed(daily: AgeIdentity.generate()), made.remoteKey, "a code from another key")
        expectInvalid(Data("hello".utf8), made.remoteKey, "no encrypted file")

        // The right text with a changed recovery key, under the old code.
        let plain = try Age.decrypt(data, identities: [daily])
        let changed = String(decoding: plain, as: UTF8.self)
            .replacingOccurrences(of: recovery.recipient.bech32, with: AgeIdentity.generate().recipient.bech32)
        XCTAssertNotEqual(Data(changed.utf8), plain)
        expectInvalid(try Age.encrypt(Data(changed.utf8), recipients: [daily.recipient]), made.remoteKey, "another recovery key")
    }

    /// Whatever order they are read in, every Mac picks the same one.
    func testTheOneThatCounts() {
        let all = [information(1, "zzzz"), information(2, "bbbb"), information(2, "aaaa"), information(1, "0000")]
        for _ in 0..<10 { XCTAssertEqual(LibraryInformation.current(all.shuffled())?.name, "000002-aaaa") }
        XCTAssertNil(LibraryInformation.current([]))
    }
}
