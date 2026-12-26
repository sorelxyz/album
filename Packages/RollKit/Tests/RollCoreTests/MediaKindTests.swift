import Foundation
import RollCore
import XCTest

final class MediaKindTests: XCTestCase {
    func testRawValuesAreStable() {
        XCTAssertEqual(MediaKind.photo.rawValue, "photo")
        XCTAssertEqual(MediaKind.video.rawValue, "video")
    }

    func testSearchTokenRoundTripsJSON() throws {
        let tokens: [SearchToken] = [
            .person(7), .collection("Iceland"), .subject("dog"), .place("Reykjavík"),
            .month(year: 2026, month: 12), .kind(.video), .lens("LUMIX S 20-60"), .camera("DC-S5M2X"),
        ]
        let data = try JSONEncoder().encode(tokens)
        XCTAssertEqual(try JSONDecoder().decode([SearchToken].self, from: data), tokens)
    }
}
