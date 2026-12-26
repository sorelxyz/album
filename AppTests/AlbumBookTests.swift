import RollCore
import XCTest
@testable import Roll

final class AlbumPagesTests: XCTestCase {
    private func pages(_ count: Int) -> AlbumPages {
        AlbumPages(photos: (0..<count).map { "p\($0)" })
    }

    func testSpreads() {
        XCTAssertEqual(pages(0).count, 1)
        XCTAssertEqual(pages(1).count, 1, "one photo: the cover and the title, no pages to turn")
        XCTAssertEqual(pages(2).count, 2)
        XCTAssertEqual(pages(3).count, 2)
        XCTAssertEqual(pages(9).count, 5)
        XCTAssertEqual(pages(3).spread(0).left, "p0")
        XCTAssertNil(pages(3).spread(0).right, "the title")
        XCTAssertEqual(pages(3).spread(1).left, "p1")
        XCTAssertEqual(pages(3).spread(1).right, "p2")
        XCTAssertNil(pages(4).spread(2).right, "the last page is empty")
        XCTAssertNil(pages(0).spread(0).left)
    }

    func testThePointerTurnsThePages() {
        let book = pages(9)
        XCTAssertEqual([0, 0.19, 0.21, 0.5, 0.99, 1, 1.2, -0.1].map { book.spread(at: $0, width: 430) }, [0, 0, 1, 2, 4, 4, 4, 0])
        XCTAssertEqual(pages(1).spread(at: 0.9, width: 430), 0)
        XCTAssertEqual(pages(0).spread(at: 0.9, width: 430), 0)
    }

    /// 400 photos on 430 points: not every spread shows, but each one that does can be seen.
    func testAThickAlbumSkipsPages() {
        let stops = pages(400).stops(width: 430)
        XCTAssertEqual(stops.count, 30)
        XCTAssertEqual(stops.first, 0)
        XCTAssertEqual(stops.last, 200)
        XCTAssertEqual(stops, stops.sorted())
        XCTAssertEqual(Set(stops).count, stops.count)
    }

    func testNeighboursAreLoadedFirst() {
        XCTAssertEqual(pages(9).neighbours(of: 0, width: 430), ["p0", "p1", "p2", "p3", "p4"])
        XCTAssertEqual(pages(9).neighbours(of: 4, width: 430), ["p3", "p4", "p5", "p6", "p7", "p8"])
        XCTAssertEqual(pages(1).neighbours(of: 0, width: 430), ["p0"])
        XCTAssertTrue(pages(400).neighbours(of: 0, width: 430).contains("p12"), "the next stop of a thick album")
    }
}

final class AlbumWordsTests: XCTestCase {
    func testDetail() {
        XCTAssertEqual(AlbumWords.detail(photos: 38, albums: 6), "38 photos in 6 albums")
        XCTAssertEqual(AlbumWords.detail(photos: 1, albums: 1), "1 photo in 1 album")
        XCTAssertEqual(AlbumWords.detail(photos: 0, albums: 2), "2 albums")
        XCTAssertEqual(AlbumWords.detail(photos: 0, albums: 0), "")
    }

    func testDates() {
        func date(_ text: String) -> Date { try! Date("\(text)T12:00:00Z", strategy: .iso8601) }
        XCTAssertEqual(AlbumWords.dates(from: date("2026-08-02"), to: date("2026-08-15")), "August 2026")
        XCTAssertEqual(AlbumWords.dates(from: date("2026-06-02"), to: date("2026-08-15")), "2026")
        XCTAssertEqual(AlbumWords.dates(from: date("2024-06-02"), to: date("2026-08-15")), "2024 to 2026")
    }
}
