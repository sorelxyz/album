import Foundation
@testable import RollCore
import XCTest

final class SearchTests: XCTestCase {
    func testTokensAreAnded() throws {
        let catalog = try Catalog.inMemory()
        let match = try catalog.insertAsset(
            makeAsset(hash: "a", date: utcDate(2026, 12, 15)),
            subjects: [(label: "dog", confidence: 0.9)], collections: [])
        _ = try catalog.insertAsset(
            makeAsset(hash: "b", date: utcDate(2026, 11, 15)),
            subjects: [(label: "dog", confidence: 0.9)], collections: [])
        _ = try catalog.insertAsset(
            makeAsset(hash: "c", date: utcDate(2026, 12, 16)),
            subjects: [(label: "cat", confidence: 0.9)], collections: [])

        let query = SearchQuery(tokens: [.subject("dog"), .month(year: 2026, month: 12)])
        XCTAssertEqual(try catalog.search(query).map(\.id), [match.id])
        XCTAssertEqual(try catalog.search(SearchQuery(tokens: [.subject("dog")])).count, 2)
        XCTAssertEqual(try catalog.search(SearchQuery(tokens: [.month(year: 2026, month: 12)])).count, 2)
    }

    func testOtherTokensAndSortOrder() throws {
        let catalog = try Catalog.inMemory()
        let old = try catalog.insertAsset(
            makeAsset(hash: "a", kind: .video, date: utcDate(2025, 1, 1), place: "Sinaia", camera: "DC-S5M2X", lens: "L1"),
            subjects: [], collections: [])
        let new = try catalog.insertAsset(
            makeAsset(hash: "b", date: utcDate(2026, 1, 1), place: "Sinaia", camera: "X100", lens: "L2"),
            subjects: [], collections: [])

        XCTAssertEqual(try catalog.search(SearchQuery()).map(\.id), [new.id, old.id])
        XCTAssertEqual(try catalog.search(SearchQuery(), limit: 1).map(\.id), [new.id])
        XCTAssertEqual(try catalog.search(SearchQuery(tokens: [.place("Sinaia")])).count, 2)
        XCTAssertEqual(try catalog.search(SearchQuery(tokens: [.kind(.video)])).map(\.id), [old.id])
        XCTAssertEqual(try catalog.search(SearchQuery(tokens: [.lens("L2")])).map(\.id), [new.id])
        XCTAssertEqual(try catalog.search(SearchQuery(tokens: [.camera("DC-S5M2X")])).map(\.id), [old.id])
        XCTAssertEqual(try catalog.search(SearchQuery(tokens: [.place("Sinaia")], text: "x10")).map(\.id), [new.id])
    }

    func testTextPrefixMatchesSubjectAndName() throws {
        let catalog = try Catalog.inMemory()
        let dog = try catalog.insertAsset(
            makeAsset(hash: "a", name: "P1055415.RW2"),
            subjects: [(label: "dog", confidence: 0.9)], collections: [])
        let other = try catalog.insertAsset(
            makeAsset(hash: "b", name: "P2000001.RW2", place: "Brașov"),
            subjects: [(label: "mountain", confidence: 0.9)], collections: ["Holiday"])

        XCTAssertEqual(try catalog.search(SearchQuery(text: "do")).map(\.id), [dog.id])
        XCTAssertEqual(try catalog.search(SearchQuery(text: "p105")).map(\.id), [dog.id])
        XCTAssertEqual(try catalog.search(SearchQuery(text: "braso")).map(\.id), [other.id])
        XCTAssertEqual(try catalog.search(SearchQuery(text: "hol mount")).map(\.id), [other.id])
        XCTAssertTrue(try catalog.search(SearchQuery(text: "do mount")).isEmpty)
        // Punctuation and quotes do not break the FTS query.
        XCTAssertEqual(try catalog.search(SearchQuery(text: "\"do*")).map(\.id), [dog.id])
        XCTAssertEqual(try catalog.search(SearchQuery(text: "  ")).count, 2)
    }

    func testSuggestionsForPrefix() throws {
        let catalog = try Catalog.inMemory()
        _ = try catalog.insertAsset(makeAsset(hash: "a", place: "Sinaia"), subjects: [(label: "dog", confidence: 0.9)], collections: [])
        _ = try catalog.insertAsset(makeAsset(hash: "b", place: "Sinaia"), subjects: [], collections: ["Singing"])
        _ = try catalog.insertAsset(makeAsset(hash: "c", place: "Sibiu"), subjects: [], collections: [])

        let facets = try catalog.suggestions(prefix: "sin", excluding: [], limitPerKind: 5)
        XCTAssertEqual(facets, [
            Facet(kind: .collection, token: .collection("Singing"), label: "Singing", count: 1),
            Facet(kind: .place, token: .place("Sinaia"), label: "Sinaia", count: 2),
        ])

        let excluded = try catalog.suggestions(prefix: "SIN", excluding: [.place("Sinaia")], limitPerKind: 5)
        XCTAssertEqual(excluded.map(\.token), [.collection("Singing")])

        let months = try catalog.suggestions(prefix: "dec", excluding: [], limitPerKind: 5)
        XCTAssertEqual(months, [Facet(kind: .month, token: .month(year: 2026, month: 12), label: "December 2026", count: 3)])

        let kinds = try catalog.suggestions(prefix: "pho", excluding: [], limitPerKind: 5)
        XCTAssertEqual(kinds, [Facet(kind: .kind, token: .kind(.photo), label: "Photos", count: 3)])
    }

    func testEmptyPrefixSuggestsTopPeopleCollectionsAndSubjects() throws {
        let catalog = try Catalog.inMemory()
        var ids: [Int64] = []
        for i in 0..<8 {
            let subjects = (0...i).map { (label: "s\($0)", confidence: 0.5) }
            let asset = try catalog.insertAsset(makeAsset(hash: "h\(i)", place: "P\(i)"), subjects: subjects, collections: [])
            ids.append(asset.id!)
        }
        for c in 0..<4 {
            try catalog.addAssets(Array(ids.prefix(c + 1)), toCollection: "C\(c)")
        }
        for p in 0..<4 {
            _ = try catalog.insertPerson(name: "Person \(p)", assetIDs: Array(ids.prefix(p + 1)))
        }

        let facets = try catalog.suggestions(prefix: "", excluding: [.subject("s0")], limitPerKind: 10)
        XCTAssertEqual(facets.filter { $0.kind == .person }.map(\.label), ["Person 3", "Person 2", "Person 1"])
        XCTAssertEqual(facets.filter { $0.kind == .collection }.map(\.label), ["C3", "C2", "C1"])
        XCTAssertEqual(facets.filter { $0.kind == .subject }.map(\.label), ["s1", "s2", "s3", "s4", "s5", "s6"])
        XCTAssertEqual(facets.filter { $0.kind == .subject }.first?.count, 7)
        XCTAssertEqual(facets.count, 12)
    }

    /// The search panel combines words: what can be added, and how many photos then match all of them.
    func testSuggestionsWithinTokensCountTheCombination() throws {
        let catalog = try Catalog.inMemory()
        let a = try catalog.insertAsset(
            makeAsset(hash: "a", date: utcDate(2026, 12, 1), place: "Sinaia"),
            subjects: [(label: "dog", confidence: 0.9)], collections: ["Trip"])
        let b = try catalog.insertAsset(makeAsset(hash: "b", date: utcDate(2026, 11, 1), place: "Sinaia"), subjects: [], collections: [])
        let c = try catalog.insertAsset(makeAsset(hash: "c", date: utcDate(2026, 12, 2), place: "Viscri"), subjects: [], collections: ["Trip"])
        let nora = try catalog.insertPerson(name: "Nora", assetIDs: [a.id!, b.id!])
        let ion = try catalog.insertPerson(name: "Ion", assetIDs: [a.id!, c.id!])

        let tokens: [SearchToken] = [.person(nora)]
        let every = Dictionary(uniqueKeysWithValues: FacetKind.allCases.map { ($0, 9) })
        let facets = try catalog.suggestions(prefix: "", excluding: tokens, limitPerKind: 9, within: tokens, whenEmpty: every)
        XCTAssertEqual(facets.filter { $0.kind == .person }.map(\.token), [.person(ion)])
        XCTAssertEqual(facets.first { $0.token == .person(ion) }?.count, 1)
        XCTAssertEqual(facets.first { $0.token == .collection("Trip") }?.count, 1)
        XCTAssertEqual(facets.first { $0.token == .subject("dog") }?.count, 1)
        XCTAssertEqual(facets.filter { $0.kind == .place }, [Facet(kind: .place, token: .place("Sinaia"), label: "Sinaia", count: 2)])
        XCTAssertEqual(facets.filter { $0.kind == .month }.map(\.count), [1, 1])
        for facet in facets {
            XCTAssertEqual(try catalog.count(SearchQuery(tokens: tokens + [facet.token])), facet.count, facet.label)
        }

        // Nothing of Viscri goes with Nora.
        XCTAssertTrue(try catalog.suggestions(prefix: "vis", excluding: tokens, limitPerKind: 9, within: tokens).isEmpty)
        XCTAssertEqual(try catalog.suggestions(prefix: "vis", excluding: [], limitPerKind: 9).map(\.count), [1])
    }

    func testWhenEmptyChoosesTheKinds() throws {
        let catalog = try Catalog.inMemory()
        for month in 1...4 {
            _ = try catalog.insertAsset(
                makeAsset(hash: "m\(month)", date: utcDate(2026, month, 10), place: "P\(month)"),
                subjects: [(label: "dog", confidence: 0.9)], collections: [])
        }
        let facets = try catalog.suggestions(prefix: " ", excluding: [], limitPerKind: 9, whenEmpty: [.place: 1, .month: 2])
        XCTAssertEqual(facets.map(\.label), ["P1", "April 2026", "March 2026"])
    }

    func testCountIsTheNumberOfResults() throws {
        let catalog = try Catalog.inMemory()
        _ = try catalog.insertAsset(makeAsset(hash: "a", place: "Sinaia"), subjects: [], collections: [])
        _ = try catalog.insertAsset(makeAsset(hash: "b", place: "Viscri"), subjects: [], collections: [])
        XCTAssertEqual(try catalog.count(SearchQuery()), 2)
        XCTAssertEqual(try catalog.count(SearchQuery(text: "sin")), 1)
        XCTAssertEqual(try catalog.count(SearchQuery(tokens: [.place("Viscri")], text: "sin")), 0)
    }

    func testObserveSearchEmitsUpdates() async throws {
        let catalog = try Catalog.inMemory()
        var iterator = catalog.observeSearch(SearchQuery(tokens: [.subject("dog")])).makeAsyncIterator()
        let initial = try await iterator.next()
        XCTAssertEqual(initial, [])

        let asset = try catalog.insertAsset(makeAsset(hash: "a"), subjects: [(label: "dog", confidence: 0.9)], collections: [])
        var latest = try await iterator.next()
        while latest?.isEmpty == true { latest = try await iterator.next() }
        XCTAssertEqual(latest?.map(\.id), [asset.id])
    }
}
