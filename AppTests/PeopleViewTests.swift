import RollCore
import RollEngine
import XCTest
@testable import Roll

final class PeopleViewTests: XCTestCase {
    private func progress(_ done: Int, _ total: Int, ready: Bool = true, message: String? = nil) -> FaceScanProgress {
        FaceScanProgress(done: done, total: total, modelReady: ready, message: message)
    }

    func testScanLineWhileScanning() {
        XCTAssertEqual(PeopleScan.line(progress(120, 442)), "Looking for faces: 120 of 442")
        XCTAssertEqual(PeopleScan.line(progress(1200, 4420)), "Looking for faces: 1,200 of 4,420")
        XCTAssertTrue(PeopleScan.isScanning(progress(120, 442)))
    }

    func testScanLineWhileTheModelIsNotReady() {
        let loading = progress(0, 442, ready: false, message: "Downloading the face model")
        XCTAssertEqual(PeopleScan.line(loading), "Getting ready to look for faces")
        XCTAssertNil(PeopleScan.note(loading), "the line says it already")
        XCTAssertEqual(PeopleScan.line(progress(0, 442, ready: false)), "Getting ready to look for faces")
        XCTAssertTrue(PeopleScan.isScanning(progress(0, 442, ready: false)))
        XCTAssertEqual(
            PeopleScan.note(progress(0, 442, ready: false, message: "The internet is away.")), "The internet is away.",
            "a failed download says why")
    }

    func testNoScanLineWhenDoneOrEmpty() {
        XCTAssertNil(PeopleScan.line(progress(442, 442)))
        XCTAssertNil(PeopleScan.line(progress(0, 0, ready: false)))
        XCTAssertFalse(PeopleScan.isScanning(progress(442, 442)))
        XCTAssertEqual(PeopleScan.note(progress(400, 442, message: "Finding faces waits while the battery is low.")),
                       "Finding faces waits while the battery is low.")
    }

    func testDetailNextToTheHeadline() {
        XCTAssertEqual(PeopleScan.detail(named: 6, unnamed: 3, progress: nil), "6 people")
        XCTAssertEqual(PeopleScan.detail(named: 1, unnamed: 0, progress: progress(442, 442)), "1 person")
        XCTAssertEqual(
            PeopleScan.detail(named: 6, unnamed: 3, progress: progress(120, 6204)),
            "6 people. Looking for faces: 120 of 6,204")
        XCTAssertEqual(
            PeopleScan.detail(named: 6, unnamed: 3, progress: progress(120, 6204, message: "It waits.")),
            "6 people. It waits.")
        XCTAssertEqual(PeopleScan.detail(named: 0, unnamed: 3, progress: nil), "3 faces without a name")
        XCTAssertEqual(PeopleScan.detail(named: 0, unnamed: 0, progress: progress(1, 9)), "Looking for faces: 1 of 9")
        XCTAssertEqual(PeopleScan.detail(named: 0, unnamed: 0, progress: nil), "")
    }

    func testMergeTargetsAreTheOthersNamedFirst() {
        let people = [
            PersonSummary(id: 1, name: nil, count: 9, coverAssetID: nil),
            PersonSummary(id: 2, name: "Nora", count: 30, coverAssetID: nil),
            PersonSummary(id: 3, name: "maya", count: 4, coverAssetID: nil),
            PersonSummary(id: 4, name: nil, count: 12, coverAssetID: nil),
        ]
        XCTAssertEqual(PeopleScan.mergeTargets(for: people[0], in: people).map(\.id), [3, 2, 4])
        XCTAssertEqual(PeopleScan.menuLabel(people[3]), "No name")
        XCTAssertEqual(PeopleScan.menuLabel(people[2]), "maya")
    }
}

/// The names that show while a person gets a name, and what Return does.
final class PersonChoiceTests: XCTestCase {
    private func person(_ id: Int64, _ name: String?, _ count: Int = 5) -> Person {
        Person(summary: PersonSummary(id: id, name: name, count: count, coverAssetID: nil))
    }

    private lazy var people = [
        person(1, "Milo", 40), person(2, "Eleonora", 30), person(3, "Nora", 20), person(4, "Ștefan"), person(5, nil),
    ]

    func testTheTypedNameComesFirst() {
        // "No" is in Nora and Eleonora, but Return must not join anybody.
        XCTAssertEqual(
            PersonChoice.naming(people[4], text: " No ", in: people),
            [.save("No"), .join(people[2]), .join(people[1])])
    }

    func testANameThatExistsOffersOnlyTheJoin() {
        XCTAssertEqual(PersonChoice.naming(people[4], text: "nora", in: people), [.join(people[2]), .join(people[1])])
        XCTAssertEqual(PersonChoice.owner(of: "MILO ", in: people, except: 5)?.id, 1)
        XCTAssertNil(PersonChoice.owner(of: "Milo", in: people, except: 1), "their own name")
    }

    func testNothingToSave() {
        XCTAssertEqual(PersonChoice.naming(people[0], text: "Milo", in: people), [], "the name did not change")
        XCTAssertEqual(PersonChoice.naming(people[4], text: "  ", in: people), [])
    }

    func testMatchesIgnoreAccentsAndKeepTheLimit() {
        XCTAssertEqual(PersonChoice.matches("stef", in: people, except: 5).map(\.id), [4])
        XCTAssertEqual(PersonChoice.matches("n", in: people, except: 5, limit: 2).map(\.id), [3, 2])
    }

    func testJoinListsEveryoneElse() {
        XCTAssertEqual(
            PersonChoice.joining(people[2], text: "", in: people),
            [people[1], people[0], people[3], people[4]].map(PersonChoice.join))
        XCTAssertEqual(PersonChoice.joining(people[0], text: "ste", in: people), [.join(people[3])])
    }
}

/// The wall: tiles follow the number of photos, fill the wall, and stay large enough to look at.
final class FaceWallTests: XCTestCase {
    private func check(_ counts: [Int], width: CGFloat, file: StaticString = #filePath, line: UInt = #line) {
        let wall = FaceWall(counts: counts, width: width)
        let about = "\(counts.count) people, \(width) pt"
        XCTAssertEqual(wall.tiles.count, counts.count, file: file, line: line)
        XCTAssertEqual(wall.size.width, width, file: file, line: line)
        let bounds = CGRect(origin: .zero, size: wall.size).insetBy(dx: -0.5, dy: -0.5)
        for (index, tile) in wall.tiles.enumerated() {
            XCTAssertTrue(bounds.contains(tile), "\(about): \(tile) is outside", file: file, line: line)
            XCTAssertGreaterThanOrEqual(
                min(tile.width, tile.height), FaceWall.shortestSide, "\(about): \(tile) is too small", file: file, line: line)
            for other in wall.tiles[(index + 1)...] {
                let near = tile.insetBy(dx: -Theme.gap + 0.5, dy: -Theme.gap + 0.5)
                XCTAssertFalse(near.intersects(other), "\(about): \(tile) and \(other) touch", file: file, line: line)
            }
        }
    }

    func testTheWallOfThePrototype() {
        let wall = FaceWall(counts: [7, 5, 3, 2, 1], width: 886)
        XCTAssertEqual(wall.size.height, (886 / 1.92).rounded())
        let areas = wall.tiles.map { $0.width * $0.height }
        XCTAssertEqual(areas[0] / areas[1], 7 / 5, accuracy: 0.05)
        XCTAssertEqual(areas[0] / areas[2], 7 / 3, accuracy: 0.1)
        XCTAssertEqual(wall.tiles[0].minX, 0)
        XCTAssertEqual(wall.tiles[0].width, 342, accuracy: 2)
        XCTAssertEqual(wall.tiles[0].height, wall.size.height, "the first person has the whole left side")
        check([7, 5, 3, 2, 1], width: 886)
    }

    func testOnePersonFillsTheWall() {
        let wall = FaceWall(counts: [12], width: 886)
        XCTAssertEqual(wall.tiles, [CGRect(origin: .zero, size: wall.size)])
    }

    func testManyPeopleAndSmallWindows() {
        for width: CGFloat in [452, 604, 886, 1400] {
            check([9], width: width)
            check([3_000, 4], width: width)
            check([3_000, 900, 20, 5, 4, 3], width: width)
            check((1...24).map { 400 / $0 }, width: width)
            check((1...90).map { 3 + 2_000 / ($0 * $0) }, width: width)
            check(Array(repeating: 3, count: 61), width: width)
        }
    }

    func testTheWallGrowsWithManyPeople() {
        let few = FaceWall(counts: Array(repeating: 5, count: 8), width: 604)
        let many = FaceWall(counts: Array(repeating: 5, count: 80), width: 604)
        XCTAssertEqual(few.size.height, (604 / 1.92).rounded())
        XCTAssertGreaterThan(many.size.height, few.size.height * 2)
    }

    func testMorePhotosNeverGetASmallerTile() {
        let wall = FaceWall(counts: [3_000, 900, 200, 60, 20, 5, 4, 3], width: 886)
        let areas = wall.tiles.map { $0.width * $0.height }
        for (larger, smaller) in zip(areas, areas.dropFirst()) {
            XCTAssertGreaterThanOrEqual(larger, smaller * 0.95)
        }
    }

    @MainActor
    func testFacesWithoutANameInOneRow() {
        XCTAssertEqual(UnnamedFaces.columns(width: 604), 4)
        XCTAssertEqual(UnnamedFaces.columns(width: 656), 5, "five faces and four gaps fit exactly")
        XCTAssertEqual(UnnamedFaces.columns(width: 50), 1)
    }

    func testNobody() {
        XCTAssertEqual(FaceWall(counts: [], width: 886).size, .zero)
    }

    private func label(_ name: String, count: Int = 5, share: Double = 1, width: CGFloat) -> WallLabel {
        WallLabel(name: name, count: count, share: share, width: width)
    }

    func testNamesFitTheirTile() {
        let first = label("Milo", width: 342)
        XCTAssertEqual(first.fontSize, 44)
        XCTAssertEqual(first.leading, 22)
        XCTAssertEqual(first.bottom, 16)
        XCTAssertTrue(first.showsCount)
        // As wide as the tile lets it, next to a count of one digit or of five.
        XCTAssertEqual(label("Elena", width: 126).fontSize, 84 / 2.8, accuracy: 0.001)
        XCTAssertEqual(label("Elena", count: 1_204, width: 158).fontSize, 84 / 2.8, accuracy: 0.001)
        let small = label("Radu", share: 0.1, width: 80)
        XCTAssertFalse(small.showsCount)
        XCTAssertEqual(small.fontSize, 20)
    }

    func testALongNameTakesTwoLines() {
        XCTAssertEqual(label("Maria Popescu", width: 342).text, "Maria Popescu", "one line is large enough")
        let long = label("Alexandru Ionescu", count: 3, share: 0.2, width: 126)
        XCTAssertEqual(long.text, "Alexandru\nIonescu")
        XCTAssertEqual(long.fontSize, 84 / (9 * 0.56), accuracy: 0.001)
        XCTAssertEqual(label("Nora Maria Popescu", share: 0.2, width: 100).text, "Nora Maria\nPopescu")
        XCTAssertEqual(label("Nora", share: 0.01, width: 100).text, "Nora", "small because of the count, not of the name")
        XCTAssertEqual(label("Bartholomewsson", share: 0.1, width: 72).fontSize, 11, "cut, not tiny")
    }
}

final class FaceFrameTests: XCTestCase {
    private func check(_ frame: FaceFrame, covers tile: CGSize, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertLessThanOrEqual(frame.origin.x, 0, file: file, line: line)
        XCTAssertLessThanOrEqual(frame.origin.y, 0, file: file, line: line)
        XCTAssertGreaterThanOrEqual(frame.origin.x + frame.size.width, tile.width - 0.001, file: file, line: line)
        XCTAssertGreaterThanOrEqual(frame.origin.y + frame.size.height, tile.height - 0.001, file: file, line: line)
    }

    func testTheFaceIsInTheUpperMiddle() {
        let tile = CGSize(width: 342, height: 340)
        // Origin bottom left: this face is in the upper half of the photo.
        let face = CGRect(x: 0.5, y: 0.5, width: 0.1, height: 0.15)
        let frame = FaceFrame(face: face, aspect: 1.5, tile: tile)
        check(frame, covers: tile)
        XCTAssertEqual(frame.size.width / frame.size.height, 1.5, accuracy: 0.001)
        XCTAssertEqual(frame.origin.x + face.midX * frame.size.width, tile.width / 2, accuracy: 0.001)
        XCTAssertEqual(frame.origin.y + (1 - face.midY) * frame.size.height, tile.height * 0.38, accuracy: 0.001)
        XCTAssertEqual(face.width * frame.size.width, tile.width * 0.38, accuracy: 0.001, "room around the face")
    }

    func testThePhotoCoversTheTileWhenTheFaceIsAtTheEdge() {
        for tile in [CGSize(width: 342, height: 460), CGSize(width: 80, height: 240), CGSize(width: 600, height: 120)] {
            for x in [0.0, 0.45, 0.85] {
                for y in [0.0, 0.45, 0.85] {
                    for side in [0.02, 0.15, 0.6] {
                        let face = CGRect(x: x, y: y, width: side, height: side)
                        check(FaceFrame(face: face, aspect: 1.5, tile: tile), covers: tile)
                        check(FaceFrame(face: face, aspect: 0.66, tile: tile), covers: tile)
                    }
                }
            }
        }
    }

    func testASmallFaceIsNotBlownUp() {
        let frame = FaceFrame(face: CGRect(x: 0.5, y: 0.5, width: 0.01, height: 0.015), aspect: 1.5,
                              tile: CGSize(width: 342, height: 460))
        XCTAssertEqual(max(frame.size.width, frame.size.height), FaceFrame.longestSide, accuracy: 0.001)
    }

    func testNoFaceShowsTheMiddle() {
        let frame = FaceFrame(face: nil, aspect: 1.5, tile: CGSize(width: 100, height: 100))
        XCTAssertEqual(frame.size, CGSize(width: 150, height: 100))
        XCTAssertEqual(frame.origin, CGPoint(x: -25, y: 0))
    }
}

/// Names, joins and hides through the engine, and what the page shows before the catalog has the change.
@MainActor
final class PeopleModelTests: XCTestCase {
    private var catalog: Catalog!
    private var asset: Int64 = 0
    private let engine = StubEngine()
    private let toasts = ToastCenter()

    override func setUp() async throws {
        catalog = try Catalog.inMemory()
    }

    /// A person with `count` photos; their best face is in the first one.
    @discardableResult
    private func addPerson(_ name: String?, photos count: Int) throws -> (id: Int64, assets: [Int64]) {
        var person: Int64?
        var assets: [Int64] = []
        for index in 0..<count {
            asset += 1
            let saved = try catalog.insertAsset(
                Asset(contentHash: "h\(asset)", originalName: "P\(asset).RW2", kind: .photo,
                      captureDate: Date(timeIntervalSince1970: 1_800_000_000), byteSize: 1, pixelWidth: 6000,
                      pixelHeight: 4000, remoteID: "r\(asset)"),
                subjects: [], collections: [])
            assets.append(try XCTUnwrap(saved.id))
            person = try catalog.saveFaces(
                assetID: saved.id!,
                faces: [NewFace(rect: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2), quality: 0.9 - Float(index) * 0.1,
                                embedding: [1, 0], personID: person)],
                scannedAt: Date()).first?.personID
        }
        let id = try XCTUnwrap(person)
        if let name { try catalog.renamePerson(id: id, name: name) }
        return (id, assets)
    }

    private func loaded() async -> PeopleModel {
        let model = PeopleModel()
        await model.load(catalog)
        return model
    }

    func testThePictureIsTheBestFace() async throws {
        let nora = try addPerson("Nora", photos: 4)
        try addPerson(nil, photos: 3)
        let model = await loaded()
        XCTAssertEqual(model.named.map(\.name), ["Nora"])
        XCTAssertEqual(model.unnamed.count, 1)
        let person = try XCTUnwrap(model.person(nora.id))
        XCTAssertEqual(person.photoHash, "h1")
        XCTAssertEqual(person.faceRect, CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2))
        XCTAssertEqual(person.photoAspect, 1.5)
    }

    /// The thumbnails of a cropped photo show the crop, so the face box does not fit them.
    func testACroppedPhotoGivesWayToTheNextFace() async throws {
        let nora = try addPerson("Nora", photos: 3)
        var recipe = EditRecipe()
        recipe.crop.rect = CropRect(x: 0.5, y: 0.5, width: 0.4, height: 0.4)
        try catalog.saveEdit(assetID: nora.assets[0], recipe: recipe, now: Date())
        var model = await loaded()
        XCTAssertEqual(model.person(nora.id)?.photoHash, "h2")

        for id in nora.assets { try catalog.saveEdit(assetID: id, recipe: recipe, now: Date()) }
        model = await loaded()
        let person = try XCTUnwrap(model.person(nora.id))
        XCTAssertNil(person.photoHash, "only the ready face picture is left")
        XCTAssertNotNil(person.faceID)
        XCTAssertEqual(person.coverHash, "h1")
    }

    func testANameShowsAtOnce() async throws {
        let id = try addPerson(nil, photos: 3).id
        let model = await loaded()
        let owner = await model.rename(try XCTUnwrap(model.person(id)), to: " Ines ", engine: engine, toasts: toasts)
        XCTAssertEqual(owner, id)
        XCTAssertEqual(engine.state.withLock { $0.renamed.map { "\($0.0)=\($0.1)" } }, ["\(id)=Ines"])
        XCTAssertEqual(model.named.map(\.name), ["Ines"], "the catalog has no name yet")
        XCTAssertTrue(model.unnamed.isEmpty)
    }

    func testANameThatExistsJoins() async throws {
        let nora = try addPerson("Nora", photos: 4).id
        let face = try addPerson(nil, photos: 3).id
        let model = await loaded()
        let owner = await model.rename(try XCTUnwrap(model.person(face)), to: "NORA", engine: engine, toasts: toasts)
        XCTAssertEqual(owner, nora)
        XCTAssertEqual(engine.state.withLock { $0.merged.map { "\($0.0)>\($0.1)" } }, ["[\(face)]>\(nora)"])
        XCTAssertTrue(engine.state.withLock { $0.renamed.isEmpty })
        XCTAssertEqual(model.shown.map(\.id), [nora])
        XCTAssertEqual(toasts.current?.text, "Joined with Nora")
    }

    /// The engine joins two people with one name for good, also when one is hidden: the page must say so and follow.
    func testTheNameOfAHiddenPersonJoinsAndShowsThem() async throws {
        let nora = try addPerson("Nora", photos: 4).id
        let face = try addPerson(nil, photos: 3).id
        try catalog.setPersonHidden(id: nora, hidden: true)
        let model = await loaded()
        XCTAssertEqual(model.shown.map(\.id), [face])
        XCTAssertEqual(model.hidden.map(\.id), [nora])
        let person = try XCTUnwrap(model.person(face))
        XCTAssertEqual(
            PersonChoice.naming(person, text: "nora", in: model.shown, hidden: model.hidden), [.join(model.hidden[0])],
            "a join, not a new name")
        let owner = await model.rename(person, to: "nora", engine: engine, toasts: toasts)
        XCTAssertEqual(owner, nora)
        // This engine call joins and shows Nora again.
        XCTAssertEqual(engine.state.withLock { $0.renamed.map { "\($0.0)=\($0.1)" } }, ["\(face)=Nora"])
        XCTAssertTrue(engine.state.withLock { $0.merged.isEmpty })
        XCTAssertEqual(toasts.current?.text, "Joined with Nora")
        XCTAssertEqual(try catalog.renameOrMergePerson(id: face, name: "Nora"), nora)
        await model.load(catalog)
        XCTAssertEqual(model.shown.map(\.id), [nora])
    }

    func testAFailureBringsThePersonBack() async throws {
        let nora = try addPerson("Nora", photos: 4).id
        let face = try addPerson(nil, photos: 3).id
        engine.state.withLock { $0.peopleFailure = StubEngine.Unused() }
        let model = await loaded()
        let person = try XCTUnwrap(model.person(face))
        let target = try XCTUnwrap(model.person(nora))
        let joined = await model.join(person, into: target, engine: engine, toasts: toasts)
        XCTAssertNil(joined)
        XCTAssertEqual(model.shown.map(\.id), [nora, face])
        XCTAssertNotNil(toasts.current)
        let renamed = await model.rename(person, to: "Radu", engine: engine, toasts: toasts)
        XCTAssertNil(renamed)
        XCTAssertNil(model.person(face)?.name)
    }

    func testIgnoreAndUndo() async throws {
        let id = try addPerson("Nora", photos: 3).id
        let model = await loaded()
        let hidden = await model.ignore(try XCTUnwrap(model.person(id)), engine: engine, toasts: toasts)
        XCTAssertTrue(hidden)
        XCTAssertTrue(model.shown.isEmpty)
        XCTAssertEqual(toasts.current?.text, "Nora is ignored")
        XCTAssertTrue(toasts.undo())
        for _ in 0..<200 where model.shown.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(model.shown.map(\.id), [id])
        XCTAssertEqual(engine.state.withLock { $0.hiddenCalls.map(\.1) }, [true, false])
    }

    func testAFaceWithoutANameCanBeIgnoredAndBroughtBack() async throws {
        let id = try addPerson(nil, photos: 3).id
        let model = await loaded(), ignored = HiddenPeopleModel()
        XCTAssertEqual(model.unnamed.map(\.id), [id])
        await model.ignore(try XCTUnwrap(model.person(id)), engine: engine, toasts: toasts)
        XCTAssertTrue(model.unnamed.isEmpty, "gone at once")
        XCTAssertEqual(toasts.current?.text, "Ignored")

        // The engine wrote it, and the page reads the catalog again.
        try catalog.setPersonHidden(id: id, hidden: true)
        await model.load(catalog)
        await ignored.load(catalog)
        XCTAssertTrue(model.unnamed.isEmpty)
        XCTAssertEqual(ignored.shown.map(\.id), [id])

        await ignored.unhide(id, engine: engine)
        XCTAssertTrue(ignored.shown.isEmpty)
        try catalog.setPersonHidden(id: id, hidden: false)
        await model.load(catalog)
        XCTAssertEqual(model.unnamed.map(\.id), [id], "asked for a name again")
    }
}
