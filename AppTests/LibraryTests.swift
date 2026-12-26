import AppKit
import RollCore
import RollEngine
import XCTest
@testable import Roll

private func photo(
    _ id: Int64, _ date: String = "2026-12-20T10:00:00Z", offset: Int? = 7200, place: String? = nil, kind: MediaKind = .photo,
    size: (Int, Int)? = (3000, 2000), local: String? = "/x"
) -> Asset {
    Asset(
        id: id, contentHash: "hash\(id)", originalName: "P\(id).RW2", kind: kind,
        captureDate: ISO8601DateFormatter().date(from: date)!, timeZoneOffsetSeconds: offset, byteSize: 1,
        pixelWidth: size?.0, pixelHeight: size?.1, place: place, remoteID: "r\(id)", localPath: local)
}

// MARK: - Months

final class LibraryContentTests: XCTestCase {
    private let bucharest = TimeZone(identifier: "Europe/Bucharest")!

    func testMonthsAreInTheTimeZoneOfTheCamera() {
        let content = LibraryContent(assets: [
            photo(1, "2026-12-20T09:00:00Z"),
            photo(2, "2026-11-30T23:30:00Z"),  // 1 December, 01:30 local
            photo(3, "2026-11-30T10:00:00Z"),
            photo(4, "2026-10-31T23:30:00Z", offset: nil),  // 1 November, 01:30 on this Mac
            photo(5, "2025-10-02T10:00:00Z", offset: nil),
        ], timeZone: bucharest)
        XCTAssertEqual(content.months.map(\.month), [
            Month(year: 2026, month: 12), Month(year: 2026, month: 11), Month(year: 2025, month: 10),
        ])
        XCTAssertEqual(content.months.map(\.range), [0..<2, 2..<4, 4..<5])
        XCTAssertEqual((0..<6).map(content.monthRun), [0, 0, 1, 1, 2, nil])
    }

    /// The arithmetic agrees with `Calendar`, also in leap years and before 1970.
    func testMonthAgreesWithTheCalendar() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        for day in stride(from: -26_000, through: 40_000, by: 13) {
            let date = Date(timeIntervalSince1970: Double(day) * 86_400 + 5)
            let parts = calendar.dateComponents([.year, .month], from: date)
            XCTAssertEqual(Month(date, offsetSeconds: 0), Month(year: parts.year!, month: parts.month!), "\(date)")
        }
        let leap = ISO8601DateFormatter().date(from: "2024-02-29T23:59:59Z")!
        XCTAssertEqual(Month(leap, offsetSeconds: 0), Month(year: 2024, month: 2))
        XCTAssertEqual(Month(leap, offsetSeconds: 1), Month(year: 2024, month: 3))
    }

    /// Two time zones around midnight must not split a month in two.
    func testMonthsNeverGoForwardAgain() {
        let content = LibraryContent(assets: [
            photo(1, "2026-12-01T03:00:00Z", offset: 0), photo(2, "2026-12-01T02:00:00Z", offset: -18_000),
            photo(3, "2026-12-01T01:00:00Z", offset: 0), photo(4, "2026-11-20T01:00:00Z", offset: 0),
        ])
        XCTAssertEqual(content.months.map(\.month), [Month(year: 2026, month: 12), Month(year: 2026, month: 11)])
        XCTAssertEqual(content.months.map(\.range), [0..<1, 1..<4])
    }

    func testAspects() {
        XCTAssertEqual(LibraryContent.aspect(photo(1)), 1.5)
        XCTAssertEqual(LibraryContent.aspect(photo(1), edited: [1: 1]), 1, "a crop wins")
        XCTAssertEqual(LibraryContent.aspect(photo(1, size: nil)), 1.5)
        XCTAssertEqual(LibraryContent.aspect(photo(1, kind: .video, size: nil)), 16.0 / 9)
    }

    func testAPersonPageKnowsTheName() throws {
        let catalog = try Catalog.inMemory()
        var person: Int64?
        for index in 0..<3 {
            let asset = try catalog.insertAsset(photo(Int64(index + 1)), subjects: [], collections: [])
            person = try catalog.saveFaces(
                assetID: asset.id!, faces: [NewFace(
                    rect: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2), quality: 0.5, embedding: [1, 0], personID: person)],
                scannedAt: Date()).first?.personID
        }
        let id = try XCTUnwrap(person)
        let query = SearchQuery(tokens: [.person(id)])
        XCTAssertEqual(
            LibraryViewController.Headline.page(query, content: try .load(query, from: catalog), isFilter: false),
            .init(title: "No name yet", detail: "3 photos"))
        try catalog.renamePerson(id: id, name: "Nora")
        try catalog.setPersonHidden(id: id, hidden: true)
        XCTAssertEqual(
            LibraryViewController.Headline.page(query, content: try .load(query, from: catalog), isFilter: false),
            .init(title: "Nora", detail: "3 photos"))
    }
}

// MARK: - Headline

final class LibraryHeadlineTests: XCTestCase {
    private typealias Headline = LibraryViewController.Headline

    func testTheQuerySaysWhatThePageIs() {
        XCTAssertEqual(LibraryPage(SearchQuery()), .library)
        XCTAssertEqual(LibraryPage(SearchQuery(text: "  ")), .library)
        XCTAssertEqual(LibraryPage(SearchQuery(tokens: [.person(4)])), .person(4))
        XCTAssertEqual(LibraryPage(SearchQuery(tokens: [.collection("Dogs")])), .album("Dogs"))
        XCTAssertEqual(LibraryPage(SearchQuery(tokens: [.collection("Dogs")], text: "sea")), .search)
        XCTAssertEqual(LibraryPage(SearchQuery(tokens: [.person(4), .place("Sinaia")])), .search)
        XCTAssertEqual(LibraryPage(SearchQuery(text: "sea")), .search)
    }

    func testCountsSayPhotosAndVideos() {
        let video = photo(9, kind: .video)
        XCTAssertEqual(LibraryWords.count([photo(1)]), "1 photo")
        XCTAssertEqual(LibraryWords.count([photo(1), photo(2)]), "2 photos")
        XCTAssertEqual(LibraryWords.count([video]), "1 video")
        XCTAssertEqual(LibraryWords.count([video, video]), "2 videos")
        XCTAssertEqual(LibraryWords.count([photo(1), video]), "2 photos and videos")
        XCTAssertEqual(LibraryWords.count([]), "0 photos")
    }

    func testDates() {
        let june = Month(year: 2026, month: 6), december = Month(year: 2026, month: 12), old = Month(year: 2024, month: 9)
        XCTAssertEqual(LibraryWords.dates([]), "")
        XCTAssertEqual(LibraryWords.dates([june]), "June 2026")
        XCTAssertEqual(LibraryWords.dates([december, june]), "June to December 2026")
        XCTAssertEqual(LibraryWords.dates([december, june, old]), "2024 to 2026")
    }

    func testAlbumAndSearch() {
        let content = LibraryContent(assets: [photo(1), photo(2, "2026-06-01T10:00:00Z")])
        XCTAssertEqual(
            Headline.page(SearchQuery(tokens: [.collection("Best of 2026")]), content: content, isFilter: false),
            Headline(title: "Best of 2026", detail: "2 photos, June to December 2026"))
        XCTAssertEqual(
            Headline.page(SearchQuery(tokens: [.collection("New")]), content: LibraryContent(), isFilter: false),
            Headline(title: "New", detail: "0 photos"))
        XCTAssertEqual(
            Headline.page(
                SearchQuery(tokens: [.place("Sinaia"), .month(year: 2026, month: 12), .subject("dog")], text: " snow "),
                content: content, isFilter: false),
            Headline(title: "2 photos", detail: "June to December 2026"))
    }

    /// The bar says "Photos of Nora": the line below it does not say it again. A page of its own has the name.
    func testAFilterSaysHowManyAndFromWhen() {
        let content = LibraryContent(assets: [photo(1), photo(2, "2026-06-01T10:00:00Z")])
        for token in [SearchToken.person(1), .collection("Best of 2026"), .favourites] {
            XCTAssertEqual(
                Headline.page(SearchQuery(tokens: [token]), content: content, isFilter: true),
                Headline(title: "2 photos", detail: "June to December 2026"))
        }
        XCTAssertEqual(Headline.page(SearchQuery(), content: content, isFilter: true), Headline(title: "Library"))
    }

    func testTheLiveLineSaysTheMonthAndThePlacesInView() {
        let content = LibraryContent(assets: [
            photo(1, place: "Bucharest"), photo(2, place: "Bucharest"), photo(3), photo(4, place: "Sinaia"),
            photo(5, "2026-11-02T10:00:00Z", place: "Brașov"), photo(6, "2026-11-01T10:00:00Z"),
        ])
        XCTAssertEqual(Headline.live(content, run: 0, visible: 0..<6), Headline(title: "December 2026", detail: "Bucharest, Sinaia"))
        XCTAssertEqual(Headline.live(content, run: 0, visible: 3..<6), Headline(title: "December 2026", detail: "Sinaia"))
        XCTAssertEqual(Headline.live(content, run: 1, visible: 3..<6), Headline(title: "November 2026", detail: "Brașov"))
        XCTAssertEqual(Headline.live(content, run: 1, visible: 5..<6), Headline(title: "November 2026"))
        XCTAssertEqual(Headline.live(content, run: 1, visible: 0..<2), Headline(title: "November 2026"), "nothing of it in view")
        XCTAssertEqual(Headline.live(LibraryContent(), run: 0, visible: 0..<0), Headline(title: "Library"))
    }

    func testEmptyWords() {
        XCTAssertEqual(LibraryWords.empty(SearchQuery(text: "zebra")).title, "Nothing matches “zebra”")
        XCTAssertEqual(LibraryWords.empty(SearchQuery(tokens: [.collection("Dogs")])).title, "This album is empty")
        let first = LibraryWords.empty(SearchQuery())
        XCTAssertEqual(first.title, "Your first photos go here")
        XCTAssertEqual(first.message, "Put in a card, or drop photos on this window.")
    }

    func testSpokenWords() {
        XCTAssertEqual(LibraryWords.spoken(photo(1, place: "Sinaia")), "Photo, 20 December 2026, Sinaia")
        XCTAssertEqual(LibraryWords.spoken(photo(1, kind: .video, local: nil)), "Video, 20 December 2026, not on this Mac")
    }
}

// MARK: - Time line

final class LibraryTimelineTests: XCTestCase {
    private func month(_ year: Int, _ month: Int) -> Month { Month(year: year, month: month) }

    private var line: LibraryTimeline {
        LibraryTimeline(
            months: [month(2026, 12), month(2026, 11), month(2026, 6), month(2025, 10), month(2025, 7), month(2024, 9)],
            positions: [0, 0.3, 0.5, 0.7, 0.8, 0.9])
    }

    func testYearsAlwaysAndTheCurrentMonth() {
        XCTAssertEqual(line.labels(height: 700, current: 0, pointer: nil).map(\.text), ["2026", "2025", "2024"])
        XCTAssertEqual(line.labels(height: 700, current: 0, pointer: nil).map(\.isCurrent), [true, false, false])
        let inNovember = line.labels(height: 700, current: 1, pointer: nil)
        XCTAssertEqual(inNovember.map(\.text), ["2026", "Nov", "2025", "2024"])
        XCTAssertEqual(inNovember.filter(\.isCurrent).map(\.text), ["Nov"])
    }

    func testMonthsShowWithThePointer() {
        let labels = line.labels(height: 700, current: 0, pointer: line.y(of: 2, height: 700) + 1)
        XCTAssertEqual(labels.map(\.text), ["2026", "Nov", "Jun 2026", "2025", "Jul", "2024"])
        XCTAssertEqual(labels.filter(\.isPointed).map(\.text), ["Jun 2026"])
    }

    func testPositionsFollowTheGrid() {
        let y = (0..<6).map { line.y(of: $0, height: 700) }
        XCTAssertEqual(y[0], 23)
        XCTAssertEqual((y[2] - y[0]) / (y[1] - y[0]), 0.5 / 0.3, accuracy: 0.001)
        for index in 0..<6 {
            XCTAssertEqual(LibraryTimeline.position(at: y[index], height: 700), line.entries[index].position, accuracy: 0.001)
        }
        XCTAssertEqual(LibraryTimeline.position(at: -50, height: 700), 0)
        XCTAssertEqual(LibraryTimeline.position(at: 900, height: 700), 1)
    }

    /// Twelve years of months: no two labels lie on each other, and the current year stands for a month without room.
    func testLabelsNeverOverlap() {
        let months = (0..<144).map { month(2026 - $0 / 12, 12 - $0 % 12) }
        let crowded = LibraryTimeline(months: months, positions: months.indices.map { Double($0) / 144 })
        for pointer in [nil, 30, 222.5, 410] as [Double?] {
            for current in stride(from: 0, to: 144, by: 5) {
                let labels = crowded.labels(height: 420, current: current, pointer: pointer)
                for (upper, lower) in zip(labels, labels.dropFirst()) {
                    XCTAssertGreaterThanOrEqual(lower.y - upper.y, LibraryTimeline.labelHeight)
                }
                XCTAssertEqual(Set(labels.map(\.id)).count, labels.count)
                XCTAssertLessThanOrEqual(labels.filter(\.isCurrent).count, 1)
                if pointer != nil { XCTAssertEqual(labels.filter(\.isPointed).count, 1) }
            }
        }
        let labels = crowded.labels(height: 420, current: 13, pointer: nil)
        XCTAssertEqual(labels.filter(\.isCurrent).map(\.text), ["2025"], "November 2025 has no room")
    }

    func testAClickTakesTheLabelElseTheMonthThere() {
        let labels = line.labels(height: 700, current: 0, pointer: nil)
        XCTAssertEqual(line.entry(at: line.y(of: 3, height: 700) - 8, height: 700, labels: labels), 3, "just above the label")
        XCTAssertEqual(line.entry(at: line.y(of: 1, height: 700) + 30, height: 700, labels: labels), 1)
        XCTAssertEqual(line.entry(at: 0, height: 700, labels: []), 0)
        XCTAssertEqual(line.entry(at: 699, height: 700, labels: []), 5)
        XCTAssertNil(LibraryTimeline().entry(at: 10, height: 700, labels: []))
    }

    func testHiddenForOneMonthOrAShortPage() {
        XCTAssertTrue(LibraryTimeline.isUseful(months: 2, contentHeight: 3000, viewHeight: 700))
        XCTAssertFalse(LibraryTimeline.isUseful(months: 1, contentHeight: 3000, viewHeight: 700))
        XCTAssertFalse(LibraryTimeline.isUseful(months: 6, contentHeight: 900, viewHeight: 700))
    }
}

// MARK: - Selection

final class GridSelectionTests: XCTestCase {
    private let order: [Int64] = [1, 2, 3, 4, 5, 6, 7]

    func testToggleAndRange() {
        var selection = GridSelection()
        selection.toggle(2)
        selection.extend(to: 5, order: order)
        XCTAssertEqual(selection.ids, [2, 3, 4, 5])
        selection.extend(to: 3, order: order)
        XCTAssertEqual(selection.ids, [2, 3], "a new range from the same photo takes the place of the last")
        selection.extend(to: 1, order: order)
        XCTAssertEqual(selection.ids, [1, 2])
        selection.toggle(6)
        selection.extend(to: 7, order: order)
        XCTAssertEqual(selection.ids, [1, 2, 6, 7], "the photos from before stay")
        selection.toggle(1)
        XCTAssertEqual(selection.ids, [2, 6, 7])
    }

    func testRangeWithoutAStartIsOnePhoto() {
        var selection = GridSelection()
        selection.extend(to: 4, order: order)
        XCTAssertEqual(selection.ids, [4])
        selection.extend(to: 6, order: order)
        XCTAssertEqual(selection.ids, [4, 5, 6])
    }

    func testAllClearAndKeep() {
        var selection = GridSelection()
        selection.chooseAll(order)
        XCTAssertEqual(selection.count, 7)
        selection.keep([2, 3, 9])
        XCTAssertEqual(selection.ids, [2, 3])
        selection.clear()
        XCTAssertTrue(selection.isEmpty)
        selection.choose(3)
        selection.extend(to: 5, order: order)
        XCTAssertEqual(selection.ids, [3, 4, 5])
        XCTAssertEqual(selection.focus, 5)
    }
}

// MARK: - The page

@MainActor
final class LibraryViewControllerTests: XCTestCase {
    private func library(
        _ query: SearchQuery = SearchQuery(), isFilter: Bool = false, engine: any RollEngineAPI = PreviewEngine(),
        size: CGSize = CGSize(width: 1100, height: 700)
    ) -> (LibraryViewController, AppEnvironment) {
        let environment = AppEnvironment(engine: engine)
        environment.libraryRowHeight = 190
        let library = LibraryViewController(environment: environment, query: query, isFilter: isFilter)
        library.view.frame = NSRect(origin: .zero, size: size)
        library.view.layoutSubtreeIfNeeded()
        return (library, environment)
    }

    /// 120 photos, 20 a month, from December 2026 back.
    private var photos: [Asset] {
        (0..<120).map { index in
            let month = 12 - index / 20
            let date = String(format: "2026-%02d-%02dT10:00:00Z", month, 28 - index % 20)
            return photo(Int64(index + 1), date, place: month == 12 ? "Sinaia" : "Viscri")
        }
    }

    func testTheHeadlineAndTheTimeLineFollowTheScrolling() throws {
        let (library, _) = library()
        library.show(LibraryContent(assets: photos))
        XCTAssertEqual(library.headline, .init(title: "December 2026", detail: "Sinaia"))
        XCTAssertEqual(library.timeline.timeline.entries.count, 6)
        XCTAssertEqual(library.layout.insets.right, LibraryTimeline.width, "the photos leave room for the time line")
        for item in 0..<120 {
            XCTAssertLessThanOrEqual(try XCTUnwrap(library.layout.frame(of: item)).maxX, 1100 - LibraryTimeline.width)
        }

        library.jump(toMonth: 2)
        XCTAssertEqual(library.headline, .init(title: "October 2026", detail: "Viscri"), "also when September shares the row")
        XCTAssertEqual(library.timeline.current, 2)
        library.scroll(toPosition: 1)
        XCTAssertEqual(library.headline.title, "July 2026")
    }

    func testAShortPageHasNoTimeLine() {
        let (library, _) = library(SearchQuery(tokens: [.collection("Best")]))
        library.show(LibraryContent(assets: [photo(1), photo(2, "2026-06-01T10:00:00Z")]))
        XCTAssertEqual(library.layout.insets.right, Theme.pageTrailing)
        XCTAssertEqual(library.headline, .init(title: "Best", detail: "2 photos, June to December 2026"))
    }

    /// The bar above says the album. The line says how many, also when the same photos are read again.
    func testTheLineOfAFilterStaysAfterARefresh() {
        let (library, _) = library(SearchQuery(tokens: [.collection("Best")]), isFilter: true)
        for _ in 0..<2 {
            library.show(LibraryContent(assets: [photo(1), photo(2, "2026-06-01T10:00:00Z")]))
            XCTAssertEqual(library.headline, .init(title: "2 photos", detail: "June to December 2026"))
        }
    }

    func testThePhotoAtTheTopStaysWhenTheWidthChanges() throws {
        let (library, _) = library()
        library.show(LibraryContent(assets: photos))
        library.scroll(toPosition: 0.55)
        let top = try XCTUnwrap(library.layout.item(nearest: CGPoint(x: 1, y: library.scrollView.documentVisibleRect.minY + 1)))
        for width in [1060, 1000, 940, 800, 1100] {
            library.view.setFrameSize(NSSize(width: width, height: 700))
            library.view.layoutSubtreeIfNeeded()
            let visible = library.scrollView.documentVisibleRect
            let frame = try XCTUnwrap(library.layout.frame(of: top))
            XCTAssertTrue(frame.minY - 1 <= visible.minY && frame.maxY >= visible.minY, "width \(width)")
        }
    }

    func testARefreshKeepsThePhotoAtTheTop() throws {
        let (library, _) = library()
        library.show(LibraryContent(assets: photos))
        library.scroll(toPosition: 0.5)
        let y = library.scrollView.documentVisibleRect.minY
        let top = try XCTUnwrap(library.layout.item(nearest: CGPoint(x: 1, y: y + 1)))
        let id = library.content.assets[top].id
        library.show(LibraryContent(assets: (0..<9).map { photo(Int64(1000 + $0), "2026-12-30T10:00:00Z") } + photos))
        let frame = try XCTUnwrap(library.layout.frame(of: top + 9))
        XCTAssertEqual(library.content.assets[top + 9].id, id)
        let now = library.scrollView.documentVisibleRect.minY
        XCTAssertTrue(frame.minY - 1 <= now && frame.maxY >= now)
    }

    func testClicksOpenOrChoose() {
        let (library, environment) = library()
        let assets = photos
        library.show(LibraryContent(assets: assets))
        library.gridClicked(3, onCheck: false, modifiers: [])
        XCTAssertEqual(environment.route, .photo(4, context: SearchQuery()))

        library.gridClicked(0, onCheck: true, modifiers: [])
        XCTAssertEqual(library.selection.ids, [1])
        XCTAssertNotNil(environment.shell.bottomBar)
        library.gridClicked(2, onCheck: false, modifiers: [])
        XCTAssertEqual(library.selection.ids, [1, 3], "a plain click chooses while photos are chosen")
        library.gridClicked(5, onCheck: false, modifiers: .shift)
        XCTAssertEqual(library.selection.ids, [1, 3, 4, 5, 6])
        library.gridClicked(0, onCheck: false, modifiers: .command)
        XCTAssertEqual(library.chosen.compactMap(\.id), [3, 4, 5, 6])
        XCTAssertTrue(library.gridKey(.escape))
        XCTAssertTrue(library.selection.isEmpty)
        XCTAssertNil(environment.shell.bottomBar)
        XCTAssertFalse(library.gridKey(.escape), "nothing to clear: the key goes on")

        library.gridChooseAll()
        XCTAssertEqual(library.selection.count, 120)
    }

    /// Clicks, hover and hit areas through the views, in a window that never shows.
    func testEventsReachTheRightView() throws {
        let (library, environment) = library()
        library.show(LibraryContent(assets: photos))
        let window = NSWindow(contentRect: library.view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = library.view
        library.view.layoutSubtreeIfNeeded()
        library.gridView.layoutSubtreeIfNeeded()
        func event(_ type: NSEvent.EventType, _ item: Int, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
            let frame = try XCTUnwrap(library.layout.frame(of: item))
            return try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: library.gridView.convert(CGPoint(x: frame.minX + x, y: frame.minY + y), to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                pressure: 1))
        }
        let onCheck = try event(.leftMouseDown, 1, 15, 15)
        XCTAssertIdentical(library.view.hitTest(library.view.convert(onCheck.locationInWindow, from: nil)), library.gridView)
        library.gridView.mouseDown(with: onCheck)
        library.gridView.mouseUp(with: try event(.leftMouseUp, 1, 15, 15))
        XCTAssertEqual(library.selection.ids, [2])
        XCTAssertIdentical(window.firstResponder, library.gridView)
        library.clearSelection()

        library.gridView.mouseDown(with: try event(.leftMouseDown, 1, 80, 90))
        library.gridView.mouseUp(with: try event(.leftMouseUp, 2, 80, 90))
        XCTAssertEqual(environment.route, .library(SearchQuery()), "released on another photo: no click")

        library.gridView.mouseMoved(with: try event(.mouseMoved, 2, 60, 60))
        XCTAssertEqual(library.hovered?.item, 2)
        XCTAssertEqual(library.hovered?.onCheck, false)
        library.gridView.mouseMoved(with: try event(.mouseMoved, 2, 12, 12))
        XCTAssertEqual(library.hovered?.onCheck, true)

        library.gridView.mouseDown(with: try event(.leftMouseDown, 1, 80, 90))
        library.gridView.mouseUp(with: try event(.leftMouseUp, 1, 80, 90))
        XCTAssertEqual(environment.route, .photo(2, context: SearchQuery()))

        let atTheEdge = try XCTUnwrap(library.view.hitTest(NSPoint(x: 1100 - 20, y: 300)))
        XCTAssertFalse(atTheEdge.isDescendant(of: library.scrollView), "the time line takes the clicks at the edge")
    }

    /// "Always show scroll bars" in System Settings: the scroller takes width from the grid when the photos arrive.
    func testAScrollerThatAlwaysShowsKeepsThePageAlive() {
        let (library, _) = library()
        library.scrollView.scrollerStyle = .legacy
        // One month only: no time line, so the scroller shows.
        library.show(LibraryContent(assets: (0..<120).map { photo(Int64($0 + 1), place: $0 < 60 ? "Sinaia" : "Viscri") }))
        library.view.layoutSubtreeIfNeeded()
        library.scroll(toPosition: 0.9)
        library.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(library.headline, .init(title: "December 2026", detail: "Viscri"))
        XCTAssertLessThanOrEqual(
            library.layout.frame(of: 0)?.maxX ?? .infinity, library.scrollView.contentView.bounds.width)
    }

    /// A pinch: the photo under the fingers stays there, whatever the row height.
    func testThePhotoUnderThePinchStays() throws {
        let (library, _) = library()
        library.show(LibraryContent(assets: photos))
        library.scroll(toPosition: 0.5)
        let visible = library.scrollView.documentVisibleRect
        let anchor = try XCTUnwrap(library.anchor(at: CGPoint(x: 300, y: visible.minY + 260)))
        for height in [120, 150, 230, 400, 90, 190] {
            library.applyRowHeight(Double(height), anchor: anchor)
            let frame = try XCTUnwrap(library.layout.frame(of: anchor.item))
            let y = frame.minY + anchor.unitY * frame.height - library.scrollView.documentVisibleRect.minY
            XCTAssertEqual(y, anchor.viewY, accuracy: 1.5, "row height \(height)")
        }
    }

    func testTheArrowsChooseAndReturnOpens() {
        let (library, environment) = library()
        library.show(LibraryContent(assets: photos))
        XCTAssertFalse(library.gridKey(.open), "no photo is chosen")
        XCTAssertTrue(library.gridKey(.arrow(.right, extends: false)))
        XCTAssertEqual(library.selection.ids, [1])
        XCTAssertTrue(library.gridKey(.arrow(.right, extends: false)))
        XCTAssertEqual(library.selection.ids, [2])
        XCTAssertTrue(library.gridKey(.arrow(.right, extends: true)))
        XCTAssertEqual(library.selection.ids, [2, 3])
        XCTAssertTrue(library.gridKey(.arrow(.down, extends: false)))
        let below = library.layout.rows[1].items
        XCTAssertTrue(below.contains(Int(library.selection.focus!) - 1))
        XCTAssertTrue(library.gridKey(.open))
        XCTAssertEqual(environment.route, .photo(library.selection.focus!, context: SearchQuery()))
    }

    func testDeleteSaysWhatHappenedAndUndoRestores() async throws {
        let engine = StubEngine()
        let (library, environment) = library(engine: engine)
        library.show(LibraryContent(assets: photos))
        library.gridClicked(0, onCheck: true, modifiers: [])
        library.gridClicked(1, onCheck: true, modifiers: [])
        XCTAssertFalse(library.gridCanUndo)
        XCTAssertTrue(library.gridKey(.delete))
        try await waitFor { environment.toasts.current != nil }
        XCTAssertEqual(environment.toasts.current?.text, "2 photos deleted")
        XCTAssertEqual(engine.state.withLock { $0.libraryCalls }, ["delete 1,2"])
        XCTAssertTrue(library.selection.isEmpty)
        XCTAssertTrue(library.gridCanUndo)
        library.gridUndo()
        try await waitFor { engine.state.withLock { $0.libraryCalls.count } == 2 }
        XCTAssertEqual(engine.state.withLock { $0.libraryCalls }, ["delete 1,2", "restore 1,2"])
    }

    func testRemoveFromAlbumAndUndo() async throws {
        let engine = StubEngine()
        let (library, environment) = library(SearchQuery(tokens: [.collection("Dogs")]), engine: engine)
        library.show(LibraryContent(assets: photos))
        XCTAssertEqual(
            try XCTUnwrap(library.gridMenu(0)).items.map(\.title),
            ["Add to album…", "Remove from album", "Show in Finder", "", "Delete"])
        library.removeFromAlbum([library.content.assets[0]])
        try await waitFor { environment.toasts.current != nil }
        XCTAssertEqual(environment.toasts.current?.text, "1 photo removed from Dogs")
        environment.toasts.undo()
        try await waitFor { engine.state.withLock { $0.libraryCalls.count } == 2 }
        XCTAssertEqual(engine.state.withLock { $0.libraryCalls }, ["remove 1 from Dogs", "add 1 to Dogs"])
    }

    func testTheMenuIsForTheChosenPhotosOrForThisOne() throws {
        let (library, environment) = library()
        library.show(LibraryContent(assets: photos))
        for item in 0..<3 { library.gridClicked(item, onCheck: true, modifiers: []) }
        XCTAssertEqual(
            try XCTUnwrap(library.gridMenu(1)).items.map(\.title),
            ["Add to album…", "Show in Finder", "", "Group", "", "Delete 3 photos"])
        let other = try XCTUnwrap(library.gridMenu(7))
        XCTAssertEqual(other.items.last?.title, "Delete")
        XCTAssertEqual(library.selection.count, 3, "the chosen photos stay chosen")
        other.performActionForItem(at: 0)
        XCTAssertEqual(environment.albumPrompt, AlbumPrompt(assetIDs: [8]))
    }

    func testZoomKeysKeepTheRowHeight() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "library-zoom-keys-test"))
        defer { defaults.removePersistentDomain(forName: "library-zoom-keys-test") }
        let (library, environment) = library()
        library.zoomStore = defaults
        library.show(LibraryContent(assets: photos))
        XCTAssertTrue(library.gridKey(.zoom(1)))
        XCTAssertEqual(environment.libraryRowHeight, 190 * Theme.zoomStep)
        XCTAssertEqual(LibraryZoom.load(from: defaults), 190 * Theme.zoomStep, "the next launch starts with it")
        for _ in 0..<20 { _ = library.gridKey(.zoom(-1)) }
        XCTAssertEqual(library.layout.rowHeight, Theme.rowHeightRange.lowerBound)
    }

    func testKeptRowHeightIsInRange() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "library-zoom-test"))
        defer { defaults.removePersistentDomain(forName: "library-zoom-test") }
        defaults.removePersistentDomain(forName: "library-zoom-test")
        XCTAssertEqual(LibraryZoom.load(from: defaults), Theme.rowHeightDefault)
        LibraryZoom.save(9_000, to: defaults)
        XCTAssertEqual(LibraryZoom.load(from: defaults), Theme.rowHeightRange.upperBound)
    }

    /// A zoom step, a scroll step and a headline of a very large library.
    func testFiftyThousandPhotos() {
        let start = ISO8601DateFormatter().date(from: "2026-12-20T10:00:00Z")!
        let assets = (0..<50_000).map { index in
            Asset(
                id: Int64(index + 1), contentHash: "h\(index)", originalName: "P\(index)", kind: .photo,
                captureDate: start.addingTimeInterval(-Double(index) * 5_000), timeZoneOffsetSeconds: index % 3 == 0 ? nil : 7200,
                byteSize: 1, pixelWidth: index % 4 == 0 ? 2000 : 3000, pixelHeight: index % 4 == 0 ? 3000 : 2000,
                remoteID: "r\(index)", localPath: "/x")
        }
        let clock = ContinuousClock()
        var content = LibraryContent()
        let made = clock.measure { content = LibraryContent(assets: assets) }
        let (library, _) = library()
        let shown = clock.measure { library.show(content) }
        library.scroll(toPosition: 0.6)
        let anchor = library.anchorAtViewportCentre()
        let zoomed = clock.measure {
            for step in 0..<10 { library.applyRowHeight(190 + Double(step), anchor: anchor) }
        }
        let scrolled = clock.measure {
            for step in 0..<200 { library.scroll(toPosition: 0.2 + Double(step) / 400) }
        }
        print("50,000 photos: content \(made), show \(shown), zoom step \(zoomed / 10), scroll step \(scrolled / 200)")
        XCTAssertEqual(library.content.assets.count, 50_000)
        XCTAssertLessThan(scrolled / 200, .milliseconds(8), "a scroll step fits in a frame, also in a debug build")
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<250 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTFail("timed out")
    }
}

// MARK: - Keys

@MainActor
final class LibraryKeyTests: XCTestCase {
    private func key(_ code: UInt16, _ characters: String = "", _ flags: NSEvent.ModifierFlags = []) -> LibraryGridView.Key? {
        LibraryGridView.key(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!)
    }

    func testKeys() {
        XCTAssertEqual(key(123), .arrow(.left, extends: false))
        XCTAssertEqual(key(125, "", .shift), .arrow(.down, extends: true))
        XCTAssertEqual(key(36), .open)
        XCTAssertEqual(key(49, " "), .open)
        XCTAssertEqual(key(53), .escape)
        XCTAssertEqual(key(51), .delete)
        XCTAssertEqual(key(51, "", .command), .delete)
        XCTAssertEqual(key(24, "="), .zoom(1))
        XCTAssertEqual(key(27, "-"), .zoom(-1))
        XCTAssertNil(key(0, "a"))
        XCTAssertNil(key(123, "", .command))
    }
}

// MARK: - Favourites leave their page

final class FavouritesPageTests: XCTestCase {
    private func favourite(_ id: Int64, _ date: String) -> Asset {
        var asset = photo(id, date)
        asset.isFavourite = true
        return asset
    }

    private var content: LibraryContent {
        var content = LibraryContent(assets: [
            favourite(1, "2026-12-20T10:00:00Z"), favourite(2, "2026-12-19T10:00:00Z"), favourite(3, "2026-11-02T10:00:00Z"),
            favourite(4, "2026-11-01T10:00:00Z"),
        ])
        content.showOnlyFavourites(true)
        return content
    }

    func testOneThatIsNoFavouriteAnyMoreLeavesAndTheOrderStays() {
        var content = content
        XCTAssertEqual(content.tall, [], "nothing stands out where all are favourites")
        content.setFavourite([2], false)
        XCTAssertEqual(content.assets.map(\.id), [1, 3, 4])
        XCTAssertEqual(content.months.map(\.range), [0..<1, 1..<3])
        XCTAssertEqual(content.aspects.count, 3)
    }

    /// Undo, and an engine that did not do it.
    func testItComesBackToItsPlace() {
        var content = content
        content.setFavourite([1, 3], false)
        XCTAssertEqual(content.assets.map(\.id), [2, 4])
        content.setFavourite([1, 3], true)
        XCTAssertEqual(content.assets.map(\.id), [1, 2, 3, 4])
        XCTAssertTrue(content.hasSameTiles(as: self.content))
    }

    func testInTheLibraryNothingLeaves() {
        var content = content
        content.showOnlyFavourites(false)
        content.setFavourite([2], false)
        XCTAssertEqual(content.assets.map(\.id), [1, 2, 3, 4])
        XCTAssertEqual(content.tall, [0, 2, 3])
        XCTAssertFalse(content.hasSameTiles(as: self.content), "a favourite is higher here")
    }
}

/// How the tiles go to their new places.
final class GridGlideTests: XCTestCase {
    private let tile = CGRect(x: 100, y: 50, width: 200, height: 100)

    func testAPhotoGlidesOrFadesOrStays() {
        XCTAssertEqual(GridGlide.way(from: tile, to: tile, gridWidth: 1000), .stays)
        XCTAssertEqual(GridGlide.way(from: tile, to: tile.offsetBy(dx: -90, dy: 0), gridWidth: 1000), .glides(from: tile))
        XCTAssertEqual(GridGlide.way(from: tile, to: tile.offsetBy(dx: 0, dy: 104), gridWidth: 1000), .glides(from: tile))
        // From the start of a row to the end of the one above it.
        XCTAssertEqual(GridGlide.way(from: tile, to: tile.offsetBy(dx: 700, dy: -104), gridWidth: 1000), .fades)
        XCTAssertEqual(GridGlide.way(from: nil, to: tile, gridWidth: 1000), .fades)
    }

    /// The layer stands at its new place and is drawn over the old one, for each anchor point.
    func testTheTransformPutsTheTileOverItsOldPlace() {
        let new = CGRect(x: 20, y: 180, width: 100, height: 80)
        for anchor in [CGPoint.zero, CGPoint(x: 0.5, y: 0.5)] {
            let layer = CALayer()
            layer.anchorPoint = anchor
            layer.frame = new
            layer.transform = GridGlide.transform(from: tile, to: new, anchor: anchor)
            XCTAssertEqual(layer.frame.minX, tile.minX, accuracy: 0.001)
            XCTAssertEqual(layer.frame.minY, tile.minY, accuracy: 0.001)
            XCTAssertEqual(layer.frame.width, tile.width, accuracy: 0.001)
            XCTAssertEqual(layer.frame.height, tile.height, accuracy: 0.001)
        }
    }
}
