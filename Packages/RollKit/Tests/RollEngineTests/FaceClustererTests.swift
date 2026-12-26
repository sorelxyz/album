import Foundation
@testable import RollEngine
import XCTest

final class FaceClustererTests: XCTestCase {
    private static let dimension = 512
    private static let day: TimeInterval = 86_400
    private static let start = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01

    /// A small deterministic generator (SplitMix64), so the tests do not depend on the system RNG.
    private struct Generator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        /// A standard normal value (Box–Muller).
        mutating func gaussian() -> Float {
            let u1 = max(Double(next() >> 11) / Double(1 << 53), 1e-12)
            let u2 = Double(next() >> 11) / Double(1 << 53)
            return Float((-2 * log(u1)).squareRoot() * cos(2 * .pi * u2))
        }
    }

    private static func normalized(_ v: [Float]) -> [Float] {
        let norm = v.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return v.map { $0 / norm }
    }

    private static func axis(_ index: Int) -> [Float] {
        var v = [Float](repeating: 0, count: dimension)
        v[index] = 1
        return v
    }

    /// Unit vector `cosine` away from `a`, towards `b` (`a` and `b` orthonormal).
    private static func blend(_ a: [Float], _ b: [Float], cosine: Float) -> [Float] {
        let sine = (1 - cosine * cosine).squareRoot()
        return zip(a, b).map { cosine * $0 + sine * $1 }
    }

    /// `direction` with random noise, so that the face is about `similarity` (cosine) from it.
    private static func noisy(_ direction: [Float], similarity: Float, _ generator: inout Generator) -> [Float] {
        var noise = (0..<dimension).map { _ in generator.gaussian() }
        let along = zip(noise, direction).reduce(0) { $0 + $1.0 * $1.1 }
        noise = normalized(zip(noise, direction).map { $0 - along * $1 })
        return normalized(blend(direction, noise, cosine: similarity))
    }

    /// Assigns faces in capture order, the way the scan does: no match makes a new person.
    private static func cluster(_ faces: [FaceRecord]) -> [PersonModel] {
        var people: [PersonModel] = []
        for face in faces.sorted(by: { $0.captureDate < $1.captureDate }) {
            if let id = FaceClusterer.assign(face: face, people: people),
               let index = people.firstIndex(where: { $0.id == id }) {
                people[index].faces.append(face)
            } else {
                people.append(PersonModel(id: Int64(people.count + 1), faces: [face]))
            }
        }
        return people
    }

    func testSamePersonAcrossMonthsStaysOne() {
        // A baby: the face drifts 0.02 (cosine) further from the first month every month, for 12 months.
        var generator = Generator(state: 7)
        let first = Self.axis(0), away = Self.axis(1)
        var faces: [FaceRecord] = []
        for month in 0..<12 {
            let direction = Self.blend(first, away, cosine: 1 - 0.02 * Float(month))
            for photo in 0..<4 {
                faces.append(FaceRecord(
                    id: Int64(faces.count + 1),
                    embedding: Self.noisy(direction, similarity: 0.75, &generator),
                    captureDate: Self.start.addingTimeInterval((Double(month) * 30 + Double(photo) * 6) * Self.day)))
            }
        }
        let people = Self.cluster(faces)
        XCTAssertEqual(people.count, 1, "faces per person: \(people.map(\.faces.count))")
    }

    func testDifferentPeopleSplit() {
        var generator = Generator(state: 11)
        var faces: [FaceRecord] = []
        for index in 0..<10 {
            let direction = Self.axis(index % 2 == 0 ? 0 : 1)
            faces.append(FaceRecord(
                id: Int64(index + 1), embedding: Self.noisy(direction, similarity: 0.8, &generator),
                captureDate: Self.start.addingTimeInterval(Double(index) * Self.day)))
        }
        let people = Self.cluster(faces)
        XCTAssertEqual(people.count, 2)
        XCTAssertEqual(people.map(\.faces.count), [5, 5])
    }

    func testOldFaceDoesNotPullNewFaceAcrossYears() {
        // The person's faces are all more than 180 days before the new face, at cosine 0.40.
        let old = Self.axis(0)
        let person = PersonModel(id: 1, faces: (0..<5).map { index in
            FaceRecord(id: Int64(index + 1), embedding: old, captureDate: Self.start.addingTimeInterval(Double(index) * Self.day))
        })
        let newFace = FaceRecord(
            id: 99, embedding: Self.blend(old, Self.axis(1), cosine: 0.40),
            captureDate: Self.start.addingTimeInterval(400 * Self.day))
        XCTAssertNil(FaceClusterer.assign(face: newFace, people: [person]))

        // The same face close in time to a matching face joins the person.
        var recent = person
        recent.faces.append(FaceRecord(
            id: 6, embedding: Self.blend(old, Self.axis(1), cosine: 0.5),
            captureDate: Self.start.addingTimeInterval(390 * Self.day)))
        XCTAssertEqual(FaceClusterer.assign(face: newFace, people: [recent]), 1)
    }

    func testWindowFallsBackToTwentyNearestFaces() {
        // 30 old faces: the 20 nearest in time match, the 10 oldest point elsewhere.
        let match = Self.axis(0), other = Self.axis(1)
        let faces = (0..<30).map { index in
            FaceRecord(
                id: Int64(index + 1), embedding: index < 10 ? other : match,
                captureDate: Self.start.addingTimeInterval(Double(index) * Self.day))
        }
        let person = PersonModel(id: 4, faces: faces)
        let face = FaceRecord(id: 100, embedding: match, captureDate: Self.start.addingTimeInterval(800 * Self.day))
        // Mean of all 30 would be cos ≈ 0.83; of the 20 nearest it is 1.0. Either matches; check the window rule
        // directly through the reference faces.
        let reference = FaceClusterer.referenceFaces(of: person, near: face.captureDate)
        XCTAssertEqual(reference.count, FaceClusterer.fallbackCount)
        XCTAssertEqual(Set(reference.compactMap(\.id)), Set((11...30).map(Int64.init)))
        XCTAssertEqual(FaceClusterer.assign(face: face, people: [person]), 4)
    }
}

// MARK: - Fix round 1: merging split people, the quality rule

final class FaceMergeTests: XCTestCase {
    private static let day: TimeInterval = 86_400
    private static let start = Date(timeIntervalSince1970: 1_767_225_600)

    private static func axis(_ index: Int) -> [Float] {
        var v = [Float](repeating: 0, count: 512)
        v[index] = 1
        return v
    }

    private static func blend(_ a: [Float], _ b: [Float], cosine: Float) -> [Float] {
        let sine = (1 - cosine * cosine).squareRoot()
        return zip(a, b).map { cosine * $0 + sine * $1 }
    }

    /// `count` faces with `embedding` on photos `firstAsset…`, one a day.
    private static func person(_ id: Int64, _ embedding: [Float], count: Int, firstAsset: Int64) -> PersonModel {
        PersonModel(id: id, faces: (0..<count).map { index in
            FaceRecord(
                id: firstAsset * 100 + Int64(index), embedding: embedding,
                captureDate: start.addingTimeInterval(Double(index) * day), assetID: firstAsset + Int64(index))
        })
    }

    func testTwoUnnamedClustersAtPointSixMerge() {
        let a = Self.person(1, Self.axis(0), count: 4, firstAsset: 10)
        let b = Self.person(2, Self.blend(Self.axis(0), Self.axis(1), cosine: 0.6), count: 3, firstAsset: 20)
        let merges = FaceClusterer.mergeSuggestions([a, b])
        XCTAssertEqual(merges.map(\.from), [2])
        XCTAssertEqual(merges.map(\.into), [1], "the smaller person goes into the larger one")
    }

    func testClustersUnderTheMergeThresholdStayApart() {
        let a = Self.person(1, Self.axis(0), count: 4, firstAsset: 10)
        let b = Self.person(2, Self.blend(Self.axis(0), Self.axis(1), cosine: 0.45), count: 3, firstAsset: 20)
        XCTAssertTrue(FaceClusterer.mergeSuggestions([a, b]).isEmpty)
    }

    func testClustersInTheSamePhotoStayApart() {
        let a = Self.person(1, Self.axis(0), count: 3, firstAsset: 10)
        let b = Self.person(2, Self.axis(0), count: 3, firstAsset: 12)  // shares photo 12
        XCTAssertTrue(FaceClusterer.mergeSuggestions([a, b]).isEmpty)
    }

    func testChainsMergeIntoOne() {
        let a = Self.person(1, Self.axis(0), count: 5, firstAsset: 10)
        let b = Self.person(2, Self.blend(Self.axis(0), Self.axis(1), cosine: 0.7), count: 3, firstAsset: 20)
        let c = Self.person(3, Self.blend(Self.axis(0), Self.axis(2), cosine: 0.9), count: 2, firstAsset: 30)
        let d = Self.person(4, Self.axis(5), count: 3, firstAsset: 40)
        let merges = FaceClusterer.mergeSuggestions([a, b, c, d])
        XCTAssertEqual(Set(merges.map(\.from)), [2, 3])
        XCTAssertEqual(Set(merges.map(\.into)), [1])
    }

    /// A cluster that the scan started for a person the user ignores goes to that person, however large it is.
    func testASplitOfAnIgnoredPersonJoinsThem() {
        let ignored = Self.person(1, Self.axis(0), count: 3, firstAsset: 10)
        let split = Self.person(2, Self.blend(Self.axis(0), Self.axis(1), cosine: 0.6), count: 9, firstAsset: 20)
        let stranger = Self.person(3, Self.axis(5), count: 4, firstAsset: 40)
        let merges = FaceClusterer.mergeSuggestions([split, stranger], ignored: [ignored])
        XCTAssertEqual(merges.map(\.from), [2])
        XCTAssertEqual(merges.map(\.into), [1], "never the other way round: the ignored person would come back")
    }

    func testIgnoredPeopleAreNeverMergedWithEachOther() {
        let a = Self.person(1, Self.axis(0), count: 3, firstAsset: 10)
        let b = Self.person(2, Self.axis(0), count: 3, firstAsset: 20)
        XCTAssertTrue(FaceClusterer.mergeSuggestions([], ignored: [a, b]).isEmpty)
    }

    func testTwoPeopleInOnePhotoStayApartAlsoWhenOneIsIgnored() {
        let ignored = Self.person(1, Self.axis(0), count: 3, firstAsset: 10)
        let twin = Self.person(2, Self.axis(0), count: 3, firstAsset: 12)  // shares photo 12
        XCTAssertTrue(FaceClusterer.mergeSuggestions([twin], ignored: [ignored]).isEmpty)
    }

    /// Faces that look more like somebody the user named are not taken away: they stay to be named.
    func testAnIgnoredPersonDoesNotTakeTheFacesOfANamedOne() {
        let ignored = Self.person(1, Self.axis(0), count: 3, firstAsset: 10)
        let faces = Self.person(2, Self.blend(Self.axis(0), Self.axis(1), cosine: 0.6), count: 3, firstAsset: 20)
        let named = Self.person(3, Self.axis(1), count: 3, firstAsset: 30)  // 0.8 to the faces
        XCTAssertTrue(FaceClusterer.mergeSuggestions([faces], ignored: [ignored], named: [named]).isEmpty)
        XCTAssertEqual(FaceClusterer.mergeSuggestions([faces], ignored: [ignored]).count, 1)
    }

    func testTheClosestPairGoesFirstAlsoWithAnIgnoredPerson() {
        let ignored = Self.person(1, Self.axis(0), count: 4, firstAsset: 10)
        // 0.95 to the ignored person, about 0.57 to the other one, who is 0.3 to the ignored person.
        let split = Self.person(2, Self.blend(Self.axis(0), Self.axis(1), cosine: 0.95), count: 3, firstAsset: 20)
        let other = Self.person(3, Self.blend(Self.axis(0), Self.axis(1), cosine: 0.3), count: 5, firstAsset: 30)
        let merges = FaceClusterer.mergeSuggestions([split, other], ignored: [ignored])
        XCTAssertEqual(merges.map(\.from), [2])
        XCTAssertEqual(merges.map(\.into), [1])
    }

    func testLowQualityLoneFaceStartsNobody() {
        let face = FaceRecord(id: nil, embedding: Self.axis(0), captureDate: Self.start)
        XCTAssertEqual(FaceClusterer.decide(face: face, quality: 0.2, people: []), .none)
        XCTAssertEqual(FaceClusterer.decide(face: face, quality: 0.3, people: []), .newPerson)
        // A poor face can still join a person it matches.
        let known = Self.person(7, Self.axis(0), count: 3, firstAsset: 1)
        XCTAssertEqual(FaceClusterer.decide(face: face, quality: 0.1, people: [known]), .person(7))
    }
}
