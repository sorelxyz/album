import Foundation
import XCTest
@testable import RollIngest
import RollCore

final class SubjectTests: XCTestCase {
    func testVocabularyMapsDog() {
        XCTAssertEqual(SubjectVocabulary.normalize("dog"), "dog")
        XCTAssertEqual(SubjectVocabulary.symbolName(for: "dog"), "dog")
    }

    func testVocabularyAliasesAndSymbols() {
        XCTAssertEqual(SubjectVocabulary.normalize("beagle"), "dog")
        XCTAssertEqual(SubjectVocabulary.normalize("cityscape"), "city")
        XCTAssertEqual(SubjectVocabulary.normalize("sunset_sunrise"), "sunset")
        XCTAssertEqual(SubjectVocabulary.normalize("blizzard"), "snow")
        XCTAssertEqual(SubjectVocabulary.normalize("blue_sky"), "blue sky")
        XCTAssertNil(SubjectVocabulary.normalize("outdoor"))
        XCTAssertNil(SubjectVocabulary.normalize("structure"))
        XCTAssertEqual(SubjectVocabulary.symbolName(for: "food"), "fork.knife")
        XCTAssertEqual(SubjectVocabulary.symbolName(for: "snow"), "snowflake")
        XCTAssertEqual(SubjectVocabulary.symbolName(for: "mountain"), "mountain.2")
        XCTAssertEqual(SubjectVocabulary.symbolName(for: "water"), "water.waves")
        XCTAssertEqual(SubjectVocabulary.symbolName(for: "city"), "building.2")
        XCTAssertEqual(SubjectVocabulary.symbolName(for: "sunset"), "sunset")
        XCTAssertEqual(SubjectVocabulary.symbolName(for: "forest"), "tree")
        XCTAssertEqual(SubjectVocabulary.symbolName(for: "abacus"), "sparkle")
    }

    func testClassifierReturnsBoundedResults() async throws {
        let url = try Fixtures.require(Fixtures.rw2)
        let thumbs = try await Thumbnailer.thumbnails(for: url, kind: .photo, tiers: [.medium])
        let jpeg = try XCTUnwrap(thumbs[.medium])
        let subjects = try SubjectClassifier.subjects(jpegData: jpeg)
        XCTAssertLessThanOrEqual(subjects.count, 8)
        XCTAssertFalse(subjects.isEmpty)
        for subject in subjects {
            XCTAssertGreaterThanOrEqual(subject.confidence, 0.3)
            XCTAssertFalse(subject.label.isEmpty)
        }
        XCTAssertEqual(Set(subjects.map(\.label)).count, subjects.count)
        XCTAssertEqual(subjects.map(\.confidence), subjects.map(\.confidence).sorted(by: >))
    }

    func testClassifierRejectsGarbage() {
        XCTAssertThrowsError(try SubjectClassifier.subjects(jpegData: Data("nope".utf8)))
    }
}
