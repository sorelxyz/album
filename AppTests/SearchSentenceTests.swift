import RollCore
import RollIngest
import Vision
import XCTest
@testable import Roll

/// The sentence that says the filter in the bar.
final class SearchSentenceTests: XCTestCase {
    private let names: [Int64: String] = [1: "Nora", 2: "Milo", 3: "Ines"]

    /// The sentence with its names between stars: "Photos of *Nora*".
    private func say(_ tokens: SearchToken..., text: String = "") -> String {
        SearchSentence(SearchQuery(tokens: tokens, text: text), names: names).parts
            .map { $0.isName ? "*\($0.text)*" : $0.text }.joined()
    }

    private let may = SearchToken.month(year: 2026, month: 5)

    func testEachKindOfFilterAlone() {
        XCTAssertEqual(say(.person(1)), "Photos of *Nora*")
        XCTAssertEqual(say(.favourites), "*Favourites*")
        XCTAssertEqual(say(.subject("dog")), "Photos with *a dog*")
        XCTAssertEqual(say(.place("Constanța")), "Photos in *Constanța*")
        XCTAssertEqual(say(.collection("Sea trip")), "Photos from *Sea trip*")
        XCTAssertEqual(say(may), "Photos from *May 2026*")
        XCTAssertEqual(say(.camera("DC-S5M2X")), "Photos taken with *DC-S5M2X*")
        XCTAssertEqual(say(.lens("LUMIX S 20-60mm")), "Photos taken with *LUMIX S 20-60mm*")
        XCTAssertEqual(say(.kind(.video)), "*Videos*")
        XCTAssertEqual(say(.kind(.photo)), "*Photos*")
        XCTAssertEqual(say(text: " lake "), "Photos with *“lake”*")
        XCTAssertEqual(say(.person(9)), "Photos of *someone*", "until the name is here")
    }

    func testTwoAndThreeTogether() {
        XCTAssertEqual(say(.favourites, .person(1), .place("Constanța")), "*Favourites* of *Nora* in *Constanța*")
        XCTAssertEqual(say(.kind(.video), .person(1)), "Videos of *Nora*")
        XCTAssertEqual(say(.favourites, .kind(.video)), "*Favourite* videos")
        XCTAssertEqual(say(.kind(.photo), .favourites, may), "*Favourite* photos from *May 2026*")
        XCTAssertEqual(say(.subject("dog"), text: "lake"), "Photos with *a dog* and *“lake”*")
        XCTAssertEqual(say(.kind(.video), text: "lake"), "Videos with *“lake”*")
        XCTAssertEqual(say(.collection("Sea trip"), may), "Photos from *Sea trip* in *May 2026*")
        XCTAssertEqual(say(.camera("DC-S5M2X"), .lens("20-60mm"), .person(1)), "Photos of *Nora* taken with *DC-S5M2X* and *20-60mm*")
        XCTAssertEqual(say(.place("Sinaia"), .subject("snow"), .person(2)), "Photos of *Milo* with *snow* in *Sinaia*", "the order of the words, not of the clicks")
    }

    func testSeveralOfOneKind() {
        XCTAssertEqual(say(.person(1), .person(2)), "Photos of *Nora* and *Milo*")
        XCTAssertEqual(say(.person(1), .person(2), .person(3)), "Photos of *Nora*, *Milo* and *Ines*")
        XCTAssertEqual(say(.subject("dog"), .subject("snow"), .subject("beach")), "Photos with *a dog*, *snow* and *a beach*")
    }

    func testThePlainTextIsForTheTooltipAndVoiceOver() {
        let sentence = SearchSentence(SearchQuery(tokens: [.favourites, .person(1), .place("Constanța")]), names: names)
        XCTAssertEqual(sentence.text, "Favourites of Nora in Constanța")
        XCTAssertEqual(say(.person(1), text: " - "), "Photos of *Nora*", "a text without a letter filters nothing")
    }

    func testArticles() {
        XCTAssertEqual(
            ["dog", "otter", "umbrella", "snow", "food", "people", "fireworks", "flower", "city", "blue sky", "kohlrabi"]
                .map(SubjectWords.inSentence),
            ["a dog", "an otter", "an umbrella", "snow", "food", "people", "fireworks", "flowers", "a city", "blue sky", "kohlrabi"])
    }

    // MARK: The place of a name

    private let bar = CGRect(x: 500, y: 14, width: 320, height: 36)

    func testTheSentenceIsInTheMiddleOfTheBar() throws {
        let sentence = SearchSentence(SearchQuery(tokens: [.person(1)]), names: names)
        let name = try XCTUnwrap(sentence.place(of: .token(.person(1)), in: bar))
        let before = SearchSentence.width("Photos of ", isName: false), whole = before + name.width
        XCTAssertEqual(name.midY, bar.midY)
        XCTAssertEqual(name.maxX, bar.midX + whole / 2, accuracy: 0.6, "the name ends the sentence")
        XCTAssertEqual(name.width, SearchSentence.width("Nora", isName: true))
        XCTAssertNil(sentence.place(of: .token(.person(2)), in: bar), "the sentence does not say it")
        XCTAssertNil(sentence.place(of: .all(text: ""), in: bar))
    }

    func testTheSentenceNeverLiesUnderTheCross() {
        for width: CGFloat in stride(from: 20, through: 500, by: 10) {
            let place = SearchSentence.place(width: width, in: 320)
            XCTAssertGreaterThanOrEqual(place.x, SearchSentence.leading)
            XCTAssertLessThanOrEqual(place.x + place.width, 320 - SearchSentence.trailing)
        }
        XCTAssertEqual(SearchSentence.place(width: 100, in: 320).x, 110)
    }

    func testANameThatIsCutOffHasNoPlace() {
        let sentence = SearchSentence(
            SearchQuery(tokens: [.person(1), .place("Constanța"), .collection("The long summer by the sea"), may]), names: names)
        XCTAssertNotNil(sentence.place(of: .token(.person(1)), in: bar))
        XCTAssertNil(sentence.place(of: .token(may), in: bar))
        XCTAssertNil(sentence.place(of: .token(.person(1)), in: CGRect(x: 0, y: 0, width: 80, height: 36)))
    }
}

final class SubjectGlyphTests: XCTestCase {
    func testCommonSubjectsHaveTheirOwnIcon() {
        XCTAssertEqual(
            ["dog", "cat", "people", "child", "flower", "tree", "mountain", "water", "beach", "sunset", "snow", "food", "car",
             "city", "bird", "boat", "night sky", "bicycle"].map(Glyph.subject),
            [.dog, .cat, .people, .child, .flower, .tree, .mountain, .water, .beach, .sunset, .snow, .food, .car,
             .city, .bird, .boat, .night, .bicycle])
        XCTAssertEqual(Glyph.subject("kohlrabi"), .eye)
    }

    /// A word that the classifier never says would be a dead row of the table.
    func testEveryWordOfTheTableCanBeASubject() throws {
        let request = VNClassifyImageRequest()
        let known = Set(try request.supportedIdentifiers().compactMap(SubjectVocabulary.normalize))
        XCTAssertGreaterThan(known.count, 1000)
        XCTAssertEqual(Glyph.ofSubject.keys.filter { !known.contains($0) }.sorted(), [])
    }
}
