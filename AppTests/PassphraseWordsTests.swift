import XCTest
@testable import Roll

/// The six random words: where they come from, and the plain form of six words that somebody typed.
final class PassphraseWordsTests: XCTestCase {
    func testTheListIsTheOneOfTheEFFWithoutTheHyphens() {
        let list = PassphraseWords.list
        XCTAssertEqual(list.count, 7_776 - 4, "drop-down, felt-tip, t-shirt and yo-yo are out")
        XCTAssertEqual(Set(list).count, list.count)
        XCTAssertTrue(list.allSatisfy { (3...9).contains($0.count) && $0.allSatisfy { ("a"..."z").contains($0) } })
        XCTAssertEqual([list.first, list.last], ["abacus", "zoom"])
    }

    func testSixDifferentWordsOfTheList() {
        let all = Set(PassphraseWords.list)
        var seen: Set<String> = []
        for _ in 0..<500 {
            let words = PassphraseWords.six()
            XCTAssertEqual(words.count, 6)
            XCTAssertEqual(Set(words).count, 6, "all different")
            XCTAssertTrue(all.isSuperset(of: words))
            seen.formUnion(words)
        }
        // 3,000 draws of 7,772 words: about 2,490 different ones. A generator that repeats itself gives far fewer.
        XCTAssertGreaterThan(seen.count, 2_200)
    }

    func testTheOtherWordIsNoneOfTheSix() {
        let seven = ["otter", "lamp", "river", "coat", "seven", "window", "maple"]
        for index in 0..<6 {
            let words = PassphraseWords.replacing(index, in: Array(seven.prefix(6)), from: seven)
            var expected = Array(seven.prefix(6))
            expected[index] = "maple"
            XCTAssertEqual(words, expected, "the seventh word is the only one that is free")
        }
    }

    /// A list that is too short gives nothing, and never a short or an empty passphrase.
    func testWithoutAListThereAreNoWords() {
        XCTAssertEqual(PassphraseWords.six(from: []), [])
        XCTAssertEqual(PassphraseWords.six(from: ["otter", "lamp"]), [])
        XCTAssertEqual(PassphraseWords.replacing(0, in: ["otter"], from: ["otter"]), ["otter"])
    }

    func testThePlainFormOfSixTypedWords() {
        let six = "abacus zoom abdomen acid acorn acre"
        for typed in [
            "Abacus Zoom Abdomen Acid Acorn Acre", "ABACUS ZOOM ABDOMEN ACID ACORN ACRE", "  abacus  zoom abdomen\tacid acorn acre \n",
            "abacus zoom\nabdomen acid\nacorn acre", "abacus\u{00A0}zoom abdomen acid acorn acre",
        ] {
            XCTAssertEqual(PassphraseWords.plainForm(typed), six, typed)
        }
        XCTAssertNil(PassphraseWords.plainForm(six), "it is plain already: there is nothing else to try")
    }

    /// Only six words of the list have a plain form. A passphrase of somebody's own is used as it is typed.
    func testAnotherTextHasNoPlainForm() {
        for typed in [
            "", "Correct Horse Battery", "Abacus Zoom Abdomen Acid Acorn", "Abacus Zoom Abdomen Acid Acorn Acre Zoom",
            "Abacus Zoom Abdomen Acid Acorn T-shirt", "Abacus Zoom Abdomen Acid Acorn Qwxyz", "AbacusZoomAbdomenAcidAcornAcre",
        ] {
            XCTAssertNil(PassphraseWords.plainForm(typed), typed)
        }
    }
}
