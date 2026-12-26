import AppKit
import RollCore
import RollEngine
import SwiftUI
import XCTest
@testable import Roll

/// Where the pill, the panel and its photos are.
final class SearchGeometryTests: XCTestCase {
    func testThePanelStartsAtThePillAndFitsTheWindow() {
        XCTAssertEqual(SearchGeometry.panel(in: CGSize(width: 1200, height: 780)), CGRect(x: 140, y: 14, width: 920, height: 600))
        XCTAssertEqual(SearchGeometry.panel(in: CGSize(width: 720, height: 480)), CGRect(x: 25, y: 14, width: 670, height: 413))
        XCTAssertEqual(SearchGeometry.panel(in: CGSize(width: 2400, height: 1400)).midX, 1200)
        XCTAssertEqual(SearchGeometry.listWidth(panel: 920), 300)
        XCTAssertLessThanOrEqual(SearchGeometry.listWidth(panel: 670), 302)
    }

    func testThePanelTakesTheTrafficLightsAwayOnlyWhenItIsOverThem() {
        XCTAssertFalse(SearchGeometry.coversTrafficLights(window: CGSize(width: 1200, height: 780)))
        XCTAssertTrue(SearchGeometry.coversTrafficLights(window: CGSize(width: 1000, height: 780)))
        XCTAssertTrue(SearchGeometry.coversTrafficLights(window: CGSize(width: 720, height: 480)))
    }

    func testThePillMakesRoomForTheActions() {
        let alone = SearchGeometry.pill(bar: 1000, actions: 0)
        XCTAssertEqual(alone.width, 320)
        XCTAssertEqual(alone.x, 340)
        // Room enough: the actions change nothing.
        XCTAssertEqual(SearchGeometry.pill(bar: 1000, actions: 150).x, 340)
        // Less room: still in the middle, but narrower.
        let narrow = SearchGeometry.pill(bar: 604, actions: 150)
        XCTAssertEqual(narrow.width, 280)
        XCTAssertEqual(narrow.x + narrow.width / 2, 302)
        // Very little: before the actions, and never over them.
        let tight = SearchGeometry.pill(bar: 462, actions: 200)
        XCTAssertEqual(tight.width, 250)
        XCTAssertLessThanOrEqual(tight.x + tight.width, 462 - 200)
    }

    func testTheMotionGoesFromThePillToThePanel() {
        let pill = CGRect(x: 484, y: 14, width: 320, height: 36), panel = CGRect(x: 140, y: 14, width: 920, height: 600)
        XCTAssertEqual(SearchMotion(width: 0, height: 0).box(pill, panel), pill)
        XCTAssertEqual(SearchMotion.panel.box(pill, panel), panel)
        XCTAssertEqual(SearchMotion(width: 1, height: 0).box(pill, panel), CGRect(x: 140, y: 14, width: 920, height: 36), "wide, and not tall yet")
        XCTAssertEqual(SearchMotion(width: 0.5, height: 0.5).box(pill, panel).minY, 14, "the top edge does not move")
    }

    func testTheWordsOfThePillAndTheFieldAreNeverBothThere() {
        XCTAssertEqual(SearchMotion(width: 0, height: 0).leaving, 1)
        XCTAssertEqual(SearchMotion(width: 0, height: 0).appearing, 0)
        XCTAssertEqual(SearchMotion.panel.leaving, 0)
        XCTAssertEqual(SearchMotion.panel.appearing, 1)
        // A spring goes over its end.
        for step in -1...11 {
            let motion = SearchMotion(width: CGFloat(step) / 10, height: 0)
            XCTAssertEqual(min(motion.leaving, motion.appearing), 0)
            for opacity in [motion.leaving, motion.appearing, motion.ink, motion.content, motion.veil] {
                XCTAssertTrue((0...1).contains(opacity), "\(motion) \(opacity)")
            }
        }
    }

    /// Below the field there is no strip of a photo on the grey pill.
    func testTheRowsAreGoneBeforeTheShapeIsThePill() {
        XCTAssertEqual(SearchMotion.panel.content, 1)
        XCTAssertEqual(SearchMotion(width: 1, height: 0.5).content, 1, "uncovered, not faded")
        XCTAssertEqual(SearchMotion(width: 0, height: 0.5).content, 0)
        let pill = CGRect(x: 484, y: 14, width: 320, height: 36), panel = CGRect(x: 140, y: 14, width: 920, height: 600)
        let last = SearchMotion(width: 0.5, height: 0.06)
        XCTAssertEqual(last.content, 0)
        XCTAssertLessThan(last.box(pill, panel).height, SearchGeometry.fieldHeight + 13, "nearly the height of the field")
    }

    func testTheMosaicFillsItsPlaceToTheEdges() {
        XCTAssertEqual([0, 1, 2, 3, 4, 5, 6, 7, 40].map(Mosaic.shown), [0, 1, 2, 3, 4, 4, 4, 7, 7])
        let size = CGSize(width: 620, height: 542)
        XCTAssertEqual(Mosaic.frames(count: 0, in: size), [])
        for count in [1, 2, 3, 4, 7] {
            let frames = Mosaic.frames(count: count, in: size)
            XCTAssertEqual(frames.count, count)
            XCTAssertEqual(frames[0].origin, .zero)
            XCTAssertEqual(frames.reduce(frames[0]) { $0.union($1) }, CGRect(origin: .zero, size: size), "\(count) photos")
            for (index, a) in frames.enumerated() {
                for b in frames[(index + 1)...] {
                    XCTAssertFalse(a.insetBy(dx: -3.5, dy: -3.5).intersects(b), "a gap of 4 points between \(a) and \(b)")
                }
            }
        }
        // The first one is large.
        let seven = Mosaic.frames(count: 7, in: size)
        XCTAssertEqual(seven[0].width, 620)
        XCTAssertGreaterThan(seven[0].height, 1.9 * seven[1].height)
    }

    func testATallPhotoShowsItsUpperPart() {
        let tall = Mosaic.fill(CGSize(width: 400, height: 800), in: CGSize(width: 200, height: 100))
        XCTAssertEqual(tall, CGRect(x: 0, y: -75, width: 200, height: 400))
        let wide = Mosaic.fill(CGSize(width: 800, height: 400), in: CGSize(width: 100, height: 100))
        XCTAssertEqual(wide, CGRect(x: -50, y: 0, width: 200, height: 100))
    }
}

/// The groups and rows for a search.
final class SearchListTests: XCTestCase {
    private func facet(_ kind: FacetKind, _ token: SearchToken, _ label: String) -> Facet {
        Facet(kind: kind, token: token, label: label, count: 3)
    }

    func testGroupsAreInTheOrderOfThePanel() {
        let groups = SearchList.groups(
            SearchQuery(text: "d"),
            facets: [
                facet(.person, .person(1), "Dan"), facet(.person, .person(2), "Dora"),
                facet(.collection, .collection("Dogs"), "Dogs"), facet(.subject, .subject("dog"), "dog"),
                facet(.place, .place("Dej"), "Dej"), facet(.month, .month(year: 2026, month: 12), "December 2026"),
                facet(.camera, .camera("DC-S5M2X"), "DC-S5M2X"),
            ], all: 12)
        XCTAssertEqual(groups.map(\.title), ["People", "In the photo", "Albums", "Places", "Dates", "Cameras", "Photos"])
        XCTAssertEqual(groups[1].rows, [SearchRow(target: .token(.subject("dog")), title: "Dog", count: 3, picture: .glyph(.dog))])
        XCTAssertEqual(groups[0].rows.map(\.title), ["Dan", "Dora"])
        XCTAssertEqual(groups.last?.rows, [SearchRow(target: .all(text: "d"), title: "All with “d”", count: 12, picture: .glyph(.library))])
    }

    func testWithoutATextTheWordsInTheFieldComeFirst() {
        let query = SearchQuery(tokens: [.person(1), .place("Sinaia")])
        let groups = SearchList.groups(query, facets: [facet(.month, .month(year: 2026, month: 12), "December 2026")], all: 2, names: [1: "Nora"])
        XCTAssertEqual(groups.map(\.title), ["Photos", "Dates"])
        XCTAssertEqual(groups[0].rows[0].title, "All with Nora and Sinaia")
        XCTAssertEqual(groups[0].rows[0].target, .all(text: ""))
    }

    func testNoRowForAllWhenNothingMatches() {
        XCTAssertEqual(SearchList.groups(SearchQuery(text: "zz"), facets: [], all: 0), [])
        XCTAssertFalse(SearchQuery(text: " - ").isSearch)
        XCTAssertTrue(SearchQuery(text: "2").isSearch)
        XCTAssertTrue(SearchQuery(tokens: [.place("x")]).isSearch)
    }

    func testTheTitlesSayAlbums() {
        XCTAssertEqual(SearchList.title(.collection), "Albums")
        for kind in FacetKind.allCases {
            XCTAssertFalse(SearchList.title(kind).lowercased().contains("collection"))
            XCTAssertTrue(SearchList.order.contains(kind), "\(kind) has a place in the panel")
        }
    }
}

/// Typing, keys and the pointer in the search panel, on a small library.
@MainActor
final class SearchModelTests: XCTestCase {
    private var folder: URL!
    private var environment: AppEnvironment!
    private var model: SearchModel!
    private var nora: Int64 = 0

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "roll-search-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: "catalog.sqlite")
        let catalog = try Catalog(path: url)
        // Nora is in the first five photos: three in Sinaia and two in Bucharest. The other three are in Bucharest.
        for index in 0..<8 {
            let asset = try catalog.insertAsset(
                Asset(
                    contentHash: "h\(index)", originalName: "P\(index).RW2", kind: .photo,
                    captureDate: Date(timeIntervalSince1970: 1_797_000_000 - Double(index) * 86_400), timeZoneOffsetSeconds: 0,
                    byteSize: 1, pixelWidth: index == 0 ? 2000 : 3000, pixelHeight: index == 0 ? 3000 : 2000,
                    place: index < 3 ? "Sinaia" : "Bucharest", remoteID: "r\(index)"),
                subjects: index == 1 ? [(label: "dog", confidence: 0.9)] : [], collections: index < 2 ? ["Sea trip"] : [])
            guard index < 5 else { continue }
            let faces = try catalog.saveFaces(
                assetID: asset.id!,
                faces: [NewFace(rect: CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2), quality: 0.9, embedding: [1, 0], personID: nora == 0 ? nil : nora)],
                scannedAt: Date())
            nora = try XCTUnwrap(faces.first?.personID)
        }
        try catalog.renamePerson(id: nora, name: "Nora")
        environment = AppEnvironment(
            engine: PreviewEngine(), paths: LibraryPaths(catalog: url, thumbnails: folder.appending(path: "thumbs")))
        model = SearchModel(environment: environment)
    }

    override func tearDown() async throws {
        model = nil
        environment = nil
        try? FileManager.default.removeItem(at: folder)
    }

    private var titles: [String] { model.rows.map(\.title) }

    private func open(typing text: String = "") async {
        model.open(reduceMotion: false)
        if !text.isEmpty { model.textDidChange(text) }
        await model.settle()
    }

    // MARK: Rows and photos

    func testOpensWithAFewOfEach() async {
        await open()
        XCTAssertTrue(model.isOpen)
        XCTAssertEqual(model.groups.map(\.title), ["People", "In the photo", "Albums", "Places", "Dates"])
        XCTAssertEqual(titles, ["Nora", "Dog", "Sea trip", "Bucharest", "Sinaia", "December 2026"])
        XCTAssertEqual(model.rows.map(\.count), [5, 1, 2, 5, 3, 8])
        XCTAssertEqual(model.highlightedRow?.title, "Nora")
        XCTAssertEqual(model.photos.count, 4, "five photos of Nora: one large and three small")
        XCTAssertEqual(model.photos.first?.asset.contentHash, "h1", "the newest wide photo has the large place")
        XCTAssertNil(model.emptyMessage)
    }

    func testTypingShowsEveryHitAndAllPhotosWithTheText() async {
        await open(typing: "s")
        XCTAssertEqual(titles, ["Sea trip", "Sinaia", "All with “s”"])
        XCTAssertEqual(model.rows.map(\.count), [2, 3, 3])
        XCTAssertEqual(model.photos.map(\.asset.contentHash).sorted(), ["h0", "h1"])
        model.textDidChange("dog")
        await model.settle()
        XCTAssertEqual(model.groups.map(\.title), ["In the photo", "Photos"])
        model.textDidChange("zzz")
        await model.settle()
        XCTAssertEqual(titles, [])
        XCTAssertEqual(model.emptyMessage, "Nothing matches “zzz”.")
        XCTAssertTrue(model.photos.isEmpty)
    }

    func testTheLastTextWinsAndTheOldRowsStayUntilThen() async {
        await open()
        let before = titles
        for text in ["b", "bu", "s", "si"] { model.textDidChange(text) }
        XCTAssertEqual(titles, before, "no empty moment while typing")
        await model.settle()
        XCTAssertEqual(titles, ["Sinaia", "All with “si”"])
        XCTAssertEqual(model.photos.count, 3)
    }

    func testTheHighlightMovesAndThePhotosFollow() async {
        await open()
        model.moveHighlight(by: 2)
        await model.settle()
        XCTAssertEqual(model.highlightedRow?.title, "Sea trip")
        XCTAssertEqual(model.photos.map(\.asset.contentHash).sorted(), ["h0", "h1"])
        model.moveHighlight(by: -5)
        XCTAssertEqual(model.highlighted, 0)
        model.moveHighlight(by: 50)
        XCTAssertEqual(model.highlightedRow?.title, "December 2026")
    }

    func testARestingPointerDoesNotTakeTheHighlight() async {
        await open()
        model.moveHighlight(by: 1)
        let resting = NSEvent.mouseLocation
        model.point(at: model.rows[3], pointer: resting)
        // Someone may move the mouse during the test: then the pointer does not rest.
        if NSEvent.mouseLocation == resting { XCTAssertEqual(model.highlighted, 1) }
        model.point(at: model.rows[3], pointer: CGPoint(x: resting.x + 1, y: resting.y))
        XCTAssertEqual(model.highlighted, 3)
        model.point(at: model.rows[2], pointer: resting)
        XCTAssertEqual(model.highlighted, 2, "after a move the pointer works everywhere")
    }

    // MARK: Return

    /// Also a person and an album: they stand in the bar, and the × there shows everything again.
    func testReturnShowsTheRowInTheLibrary() async {
        await open()
        model.openHighlighted()
        XCTAssertEqual(environment.route, .library(SearchQuery(tokens: [.person(nora)])))
        XCTAssertFalse(model.isOpen)
        XCTAssertTrue(model.isPresented, "the panel is there until its closing motion ends")
        model.didClose()
        XCTAssertFalse(model.isPresented)

        model.clear()
        await open(typing: "sea")
        model.openHighlighted()
        XCTAssertEqual(environment.route, .library(SearchQuery(tokens: [.collection("Sea trip")])))

        model.clear()
        await open(typing: "sin")
        model.openHighlighted()
        XCTAssertEqual(environment.route, .library(SearchQuery(tokens: [.place("Sinaia")])))

        // The active search stays in the field, and the next text goes with it.
        await open(typing: "nora")
        XCTAssertEqual(titles, ["Nora", "All with “nora”"])
        model.moveHighlight(by: 1)
        model.openHighlighted()
        XCTAssertEqual(environment.route, .library(SearchQuery(tokens: [.place("Sinaia")], text: "nora")))
    }

    func testFavouritesAreFoundByTyping() async throws {
        await open(typing: "fav")
        XCTAssertEqual(titles, [], "no row without a favourite")
        let catalog = try Catalog(path: folder.appending(path: "catalog.sqlite"))
        let ids = try catalog.search(SearchQuery(), limit: 2).compactMap(\.id)
        _ = try catalog.setFavourite(ids: ids, isFavourite: true)

        model.close()
        model.didClose()
        await open()
        XCTAssertEqual(titles.first, "Favourites", "the first row, before anything is typed")
        XCTAssertEqual(model.groups.first?.title, "", "one row needs no headline")
        model.textDidChange("fav")
        await model.settle()
        XCTAssertEqual(titles, ["Favourites"])
        XCTAssertEqual(model.rows.first?.count, 2)
        XCTAssertEqual(model.rows.first?.picture, .glyph(.heart))
        model.openHighlighted()
        XCTAssertEqual(environment.route, .library(SearchQuery(tokens: [.favourites])))
        XCTAssertEqual(LibraryWords.search(SearchQuery(tokens: [.favourites]), names: [:]), "Favourites")
    }

    func testFavouritesComeFirst() {
        let groups = SearchList.groups(
            SearchQuery(text: "f"),
            facets: [
                Facet(kind: .collection, token: .collection("Family"), label: "Family", count: 1),
                Facet(kind: .favourites, token: .favourites, label: "Favourites", count: 2),
            ], all: 0)
        XCTAssertEqual(groups.map(\.title), ["", "Albums"])
        XCTAssertEqual(groups.map { $0.rows.map(\.title) }, [["Favourites"], ["Family"]])
    }

    /// Fast typing: Return belongs to the rows of the typed text, not to the rows of the letter before.
    func testReturnWaitsForTheRowsOfTheText() async {
        await open()
        model.textDidChange("sin")
        model.openHighlighted()
        XCTAssertTrue(model.isOpen)
        await model.settle()
        XCTAssertEqual(environment.route, .library(SearchQuery(tokens: [.place("Sinaia")])))
        XCTAssertFalse(model.isOpen)
    }

    func testAnArrowWaitsForTheRowsOfTheText() async {
        await open()
        model.textDidChange("s")
        model.moveHighlight(by: 1)
        model.openHighlighted()
        await model.settle()
        XCTAssertEqual(environment.route, .library(SearchQuery(tokens: [.place("Sinaia")])))
    }

    /// A letter after the key: the key was for the rows before it, so it must not open or add a row of the new text.
    func testALetterCancelsAKeyThatStillWaits() async {
        await open()
        model.textDidChange("no")
        model.addHighlighted()
        model.textDidChange("s")
        await model.settle()
        XCTAssertEqual(model.tokens, [])
        XCTAssertEqual(model.text, "s")
        XCTAssertEqual(titles, ["Sea trip", "Sinaia", "All with “s”"])
        model.textDidChange("si")
        model.moveHighlight(by: 1)
        model.openHighlighted()
        model.textDidChange("s")
        await model.settle()
        XCTAssertTrue(model.isOpen)
        XCTAssertEqual(model.highlighted, 0)
    }

    /// At every moment between the key and the letter: a word that is in the field stays there.
    func testAWordStaysWhenTheNextLetterComesQuickly() async {
        for delay in 0..<25 {
            await open(typing: "no")
            model.addHighlighted()
            XCTAssertEqual(model.tokens, [.person(nora)])
            try? await Task.sleep(for: .microseconds(delay * 400))
            model.textDidChange("s")
            await model.settle()
            XCTAssertEqual(model.tokens, [.person(nora)])
            XCTAssertEqual(titles, ["Sea trip", "Sinaia", "All with “s”"])
            XCTAssertEqual(model.photos.count, 2)
            model.close()
            model.didClose()
        }
    }

    func testReturnWithoutARowStays() async {
        await open(typing: "zzz")
        model.openHighlighted()
        XCTAssertTrue(model.isOpen)
        XCTAssertEqual(environment.route, .library(SearchQuery()))
    }

    // MARK: Words

    func testTabCombinesWords() async {
        await open(typing: "no")
        model.addHighlighted()
        XCTAssertEqual(model.tokens, [.person(nora)])
        XCTAssertEqual(model.text, "")
        await model.settle()
        XCTAssertEqual(titles, ["All with Nora", "Dog", "Sea trip", "Sinaia", "Bucharest", "December 2026"])
        XCTAssertEqual(model.rows.map(\.count), [5, 1, 2, 3, 2, 5], "the counts are of the photos with Nora")

        model.textDidChange("buch")
        await model.settle()
        XCTAssertEqual(model.photos.count, 2, "Nora in Bucharest")
        model.addHighlighted()
        await model.settle()
        XCTAssertEqual(titles.first, "All with Nora and Bucharest")
        model.openHighlighted()
        XCTAssertEqual(environment.route, .library(SearchQuery(tokens: [.person(nora), .place("Bucharest")])))
        XCTAssertEqual(model.sentence?.text, "Photos of Nora in Bucharest")
    }

    func testBackspaceTakesTheLastWordOut() async {
        await open(typing: "no")
        XCTAssertFalse(model.removeLastToken(), "first the text")
        model.addHighlighted()
        await model.settle()
        XCTAssertTrue(model.removeLastToken())
        XCTAssertEqual(model.tokens, [])
        XCTAssertFalse(model.removeLastToken())
        await model.settle()
        XCTAssertEqual(titles.first, "Nora")
    }

    func testTheActiveSearchIsInTheFieldAndEscapeKeepsIt() async {
        let query = SearchQuery(tokens: [.person(nora)], text: "sinaia")
        environment.route = .library(query)
        await model.settle()
        XCTAssertEqual(model.sentence?.text, "Photos of Nora with “sinaia”")
        await open()
        XCTAssertEqual(model.tokens, [.person(nora)])
        XCTAssertEqual(model.text, "sinaia")
        model.textDidChange("")
        _ = model.removeLastToken()
        model.close()
        XCTAssertEqual(environment.route, .library(query), "closing changes nothing")
        model.clear()
        XCTAssertEqual(environment.route, .library(SearchQuery()))
        XCTAssertNil(model.sentence)
    }

    func testOtherPagesHaveNoActiveSearch() {
        for route: Route in [.people, .person(nora), .collections, .collection("Sea trip"), .settings, .backup] {
            environment.route = route
            XCTAssertNil(model.active)
            XCTAssertNil(model.sentence)
        }
    }

    // MARK: The name that flies

    private let pill = CGRect(x: 300, y: 14, width: 320, height: 36)
    private let title = CGRect(x: 206, y: 110, width: 26, height: 16)

    func testAPickedNameFliesFromItsRow() async {
        model.pillFrame = pill
        await open()
        model.titleFrames[.token(.person(nora))] = title
        model.openHighlighted()
        XCTAssertEqual(model.flight, SearchModel.Flight(target: .token(.person(nora)), from: title))
        XCTAssertEqual(model.sentence?.name(of: .token(.person(nora))), "Nora")
        // Open again on the way: the name is in the field now.
        model.open(reduceMotion: false)
        XCTAssertNil(model.flight)
        XCTAssertEqual(model.tokens, [.person(nora)])
        model.close()
        XCTAssertNil(model.flight, "nothing was picked")
    }

    func testANameWithoutAPlaceDoesNotFly() async {
        let target = SearchRow.Target.token(.person(nora))
        model.pillFrame = pill
        await open()
        model.openHighlighted()
        XCTAssertNil(model.flight, "the row is not on the screen")
        model.didClose()
        model.clear()

        // No room for the name in the bar.
        model.pillFrame = CGRect(x: 0, y: 14, width: 90, height: 36)
        await open()
        model.titleFrames[target] = title
        model.openHighlighted()
        XCTAssertNil(model.flight)
        model.didClose()
        model.clear()

        model.pillFrame = pill
        model.open(reduceMotion: true)
        await model.settle()
        model.titleFrames[target] = title
        model.openHighlighted()
        XCTAssertNil(model.flight, "less motion: it fades")
        XCTAssertEqual(environment.route, .library(SearchQuery(tokens: [.person(nora)])))
    }

    // MARK: Open and close

    /// Open, close, open and close quickly: the ends of the first three motions come during the last one.
    func testOnlyTheLastMotionTakesThePanelAway() async {
        model.pillFrame = pill
        await open()
        let opening = model.turn
        model.close()
        let closing = model.turn
        model.open(reduceMotion: false)
        model.close()
        for turn in [opening, closing, closing + 1] {
            model.motionDidEnd(turn: turn)
            XCTAssertTrue(model.isPresented, "an old motion ended")
        }
        // Another part of the app may close it once more: that starts no motion, so it must not wait for one.
        model.close()
        model.motionDidEnd(turn: closing + 2)
        XCTAssertFalse(model.isPresented)
    }

    func testGrowsFromThePillOnlyWhenItCan() {
        model.open(reduceMotion: false)
        XCTAssertFalse(model.growsFromPill, "no pill in the top bar")
        model.close()
        model.didClose()
        model.pillFrame = pill
        model.open(reduceMotion: true)
        XCTAssertFalse(model.growsFromPill)
        model.close()
        model.didClose()
        model.open(reduceMotion: false)
        XCTAssertTrue(model.growsFromPill)
    }

    func testAPageThatOpensElsewhereClosesThePanel() async throws {
        await open()
        model.routeDidChange(to: environment.route, hidesTopBar: false)
        XCTAssertTrue(model.isOpen, "the same page")
        model.routeDidChange(to: .people, hidesTopBar: false)
        XCTAssertFalse(model.isOpen)
        XCTAssertTrue(model.isPresented)
        model.open(reduceMotion: false)
        XCTAssertTrue(model.isOpen, "open again during the closing motion")
        model.didClose()
        XCTAssertTrue(model.isPresented, "the end of the old motion does not take the open panel away")

        await model.settle()
        try model.open(XCTUnwrap(model.photos.first))
        XCTAssertEqual(environment.route, .photo(2, context: SearchQuery(tokens: [.person(nora)])))
        model.routeDidChange(to: environment.route, hidesTopBar: true)
        XCTAssertFalse(model.isPresented, "the photo view has no pill to go back to")
    }

    // MARK: The field

    private func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        return view.subviews.lazy.compactMap { self.find(type, in: $0) }.first
    }

    private func showPanel() async throws -> (NSWindow, PanelTextField) {
        await open()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 780), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 1200, height: 780))
        window.contentView = root
        let host = NSHostingView(rootView: SearchPanel(environment: environment, model: model))
        host.frame = root.bounds
        root.addSubview(host)
        root.layoutSubtreeIfNeeded()
        return (window, try XCTUnwrap(find(PanelTextField.self, in: host)))
    }

    func testTheFieldHasTheKeyboardAtOnceAndItsKeysReachTheModel() async throws {
        let (window, field) = try await showPanel()
        defer { window.close() }
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView, "the field has the keyboard")
        XCTAssertTrue(window.firstResponder === editor)

        editor.insertText("s", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(model.text, "s")
        await model.settle()
        editor.doCommand(by: #selector(NSResponder.moveDown(_:)))
        XCTAssertEqual(model.highlightedRow?.title, "Sinaia")
        editor.doCommand(by: #selector(NSResponder.insertTab(_:)))
        XCTAssertEqual(model.tokens, [.place("Sinaia")])
        await model.settle()
        editor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertFalse(model.isOpen)
    }

    /// ⌘K in the importer opens the library below the panel, and its grid takes the keyboard when it appears.
    func testTheFieldTakesTheKeyboardBackWhileThePanelIsOpen() async throws {
        let (window, field) = try await showPanel()
        defer { window.close() }
        window.makeFirstResponder(nil)
        XCTAssertNil(field.currentEditor())
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNotNil(field.currentEditor())
        model.close()
        window.makeFirstResponder(nil)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(field.currentEditor(), "not after it closed")
    }
}
