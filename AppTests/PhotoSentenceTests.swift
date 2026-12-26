import Foundation
import RollCore
import XCTest
@testable import Roll

final class PhotoSentenceTests: XCTestCase {
    private let zone = TimeZone(secondsFromGMT: 2 * 3600)!

    private func date(_ text: String) -> Date {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.date(from: text)!
    }

    private var now: Date { date("2026-12-23 12:00") }
    private var sunday: Date { date("2026-12-13 08:32") }

    private func sentence(
        _ names: [String?] = [], subjects: [String] = [], kind: MediaKind = .photo, place: String? = nil, date: Date? = nil
    ) -> PhotoSentence {
        PhotoSentence(
            people: names.enumerated().map { (Int64($0.offset + 1), $0.element) }, subjects: subjects, kind: kind,
            place: place, date: date, timeZone: zone, now: now)
    }

    func testAPersonAPlaceAndADay() {
        let result = sentence(["Nora"], subjects: ["dog"], place: "Bucharest", date: sunday)
        XCTAssertEqual(result.text, "Nora in Bucharest, on a Sunday morning in December.")
        XCTAssertEqual(result.parts.filter(\.isFilled).map(\.text), ["Nora", "Bucharest", "Sunday", "December"])
        XCTAssertEqual(
            result.parts.compactMap(\.link), [.person(1), .place("Bucharest"), .month(year: 2026, month: 12)],
            "the day is filled and goes nowhere")
    }

    func testMorePeople() {
        XCTAssertEqual(sentence(["Nora", "Milo"]).text, "Nora and Milo.")
        XCTAssertEqual(sentence(["Nora", "Milo", "Radu"]).text, "Nora, Milo and Radu.")
        let four = sentence(["Nora", "Milo", "Radu", "Elena"], place: "Viscri")
        XCTAssertEqual(four.text, "Nora, Milo and 2 more in Viscri.")
        XCTAssertEqual(four.parts.compactMap(\.link), [.person(1), .person(2), .place("Viscri")])
    }

    func testPeopleWithoutANameAreNotSaid() {
        XCTAssertEqual(sentence([nil, "Milo", " "]).text, "Milo.")
        XCTAssertEqual(sentence([nil, "Milo"]).parts.first?.link, .person(2))
        XCTAssertEqual(sentence([nil, nil], place: "Sinaia").text, "A photo in Sinaia.")
        XCTAssertEqual(sentence([nil], subjects: ["dog"]).text, "A dog.")
    }

    func testWhatIsInItWhenNobodyIs() {
        XCTAssertEqual(sentence(subjects: ["dog"], place: "Viscri", date: sunday).text, "A dog in Viscri, on a Sunday morning in December.")
        XCTAssertEqual(sentence(subjects: ["dog"]).parts.first?.link, .subject("dog"))
        XCTAssertEqual(sentence(subjects: ["owl"]).text, "An owl.")
        XCTAssertEqual(sentence(subjects: ["hot air balloon"]).text, "A hot air balloon.")
        XCTAssertEqual(sentence(subjects: ["snow", "dog"], place: "Sinaia").text, "Snow in Sinaia.")
        XCTAssertEqual(sentence(subjects: ["fireworks"]).text, "Fireworks.")
        XCTAssertEqual(sentence(subjects: ["blue sky", "frozen", "castle"]).text, "A castle.", "the first one that is a thing")
        XCTAssertEqual(sentence(subjects: ["blue sky", "frozen"]).text, "A photo.")
    }

    func testAPhotoOrAVideo() {
        let photo = sentence(place: "Bucharest", date: sunday)
        XCTAssertEqual(photo.text, "A photo in Bucharest, on a Sunday morning in December.")
        XCTAssertFalse(photo.parts[0].isFilled)
        XCTAssertNil(photo.parts[0].link)
        let video = sentence(kind: .video, place: "Sinaia")
        XCTAssertEqual(video.text, "A video in Sinaia.")
        XCTAssertEqual(video.parts[0].link, .videos)
        XCTAssertEqual(sentence(["Nora"], kind: .video).text, "Nora.")
    }

    func testMissingParts() {
        XCTAssertEqual(sentence(["Nora"], date: sunday).text, "Nora on a Sunday morning in December.")
        XCTAssertEqual(sentence(["Nora"], place: "  ", date: sunday).text, "Nora on a Sunday morning in December.")
        XCTAssertEqual(sentence(date: sunday).text, "A photo on a Sunday morning in December.")
        XCTAssertEqual(sentence(["Nora"], place: "Bucharest").text, "Nora in Bucharest.")
        XCTAssertEqual(sentence().text, "A photo.")
    }

    func testAnotherYearIsSaid() {
        let result = sentence(["Nora"], date: date("2024-12-15 08:32"))
        XCTAssertEqual(result.text, "Nora on a Sunday morning in December 2024.")
        XCTAssertEqual(result.parts.compactMap(\.link).last, .month(year: 2024, month: 12))
        // The year in the time zone of the photo: 31 December in London, already 2026 where it was taken.
        let newYear = PhotoSentence(
            date: ISO8601DateFormatter().date(from: "2025-12-31T23:30:00Z"), timeZone: zone, now: now)
        XCTAssertEqual(newYear.text, "A photo on a Thursday night in January.")
        XCTAssertEqual(newYear.parts.compactMap(\.link), [.month(year: 2026, month: 1)])
    }

    func testThePartsOfTheDay() {
        let expected = [
            (0, "night"), (4, "night"), (5, "morning"), (11, "morning"), (12, "afternoon"), (16, "afternoon"),
            (17, "evening"), (21, "evening"), (22, "night"), (23, "night"),
        ]
        for (hour, word) in expected { XCTAssertEqual(PhotoSentence.partOfDay(hour), word, "\(hour)") }
        XCTAssertEqual(sentence(date: date("2026-07-04 23:10")).text, "A photo on a Saturday night in July.")
        XCTAssertEqual(sentence(date: date("2026-05-08 17:00")).text, "A photo on a Friday evening in May.")
    }

    // MARK: AI edits

    func testAnAIEditFillsWhatWasAsked() {
        let sentence = PhotoSentence(aiPrompt: " make the tent red,\nand the sky   darker ")
        XCTAssertEqual(sentence.text, "AI edit: make the tent red, and the sky darker")
        XCTAssertEqual(sentence.parts.map(\.isFilled), [false, true])
        XCTAssertEqual(PhotoSentence(aiPrompt: " ").text, "An AI edit.")
    }
}
