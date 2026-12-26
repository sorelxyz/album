import RollCore
import XCTest
@testable import Roll

/// The library grid with favourites that are two rows high.
final class LibraryRowsTests: XCTestCase {
    /// SplitMix64: the same photos in each run.
    struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private let gap = 4.0

    private func rows(_ aspects: [Double], _ favourites: [Int], width: Double, target: Double) -> LibraryRows {
        LibraryRows(aspects: aspects, favourites: favourites, width: width, targetHeight: target, gap: gap)
    }

    /// Photos as cameras make them: most 3:2, some portraits, 4:3 and 16:9, a few panoramas.
    private func photos(_ count: Int, _ generator: inout Generator) -> [Double] {
        (0..<count).map { _ in
            switch Int.random(in: 0..<20, using: &generator) {
            case 0..<11: 1.5
            case 11..<15: 0.667
            case 15..<17: 1.333
            case 17: 1.778
            case 18: 1
            default: Double.random(in: 2...6, using: &generator)
            }
        }
    }

    private func check(
        _ rows: LibraryRows, _ aspects: [Double], width: Double, target: Double, _ about: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        func fail(_ words: String) { XCTFail("\(about): \(words)", file: file, line: line) }
        guard rows.frames.count == aspects.count else { return fail("\(rows.frames.count) frames") }
        XCTAssertEqual(rows.rows.flatMap(\.items), Array(aspects.indices), "\(about): each photo once", file: file, line: line)
        var bottom = -gap
        for (index, row) in rows.rows.enumerated() {
            if row.minY != bottom + gap { fail("row \(index) does not follow the row before it") }
            bottom = row.maxY
            let frames = row.items.map { rows.frames[$0] }
            let bounds = CGRect(x: 0, y: row.minY, width: width, height: row.maxY - row.minY)
            for frame in frames where !bounds.contains(frame) { fail("\(frame) is outside of row \(index)") }
            // With half a gap around them, the photos of a full row cover it, and none covers another one.
            var covered = 0.0
            for (a, frame) in frames.enumerated() {
                covered += (frame.width + gap) * (frame.height + gap)
                let near = frame.insetBy(dx: -gap + 0.01, dy: -gap + 0.01)
                for other in frames[(a + 1)...] where near.intersects(other) { fail("\(frame) and \(other) touch") }
            }
            if row.isFull {
                if abs(covered - (bounds.width + gap) * (bounds.height + gap)) > 0.5 { fail("a hole in row \(index)") }
            } else if index != rows.rows.count - 1 {
                fail("row \(index) is not full")
            }
            // The upper line from the left to the right, then the lower one.
            let upper = frames.prefix { $0.minY == row.minY }, lower = frames.dropFirst(upper.count)
            if lower.contains(where: { $0.minY == row.minY }) { fail("the lines of row \(index) are mixed") }
            for line in [Array(upper), Array(lower)] {
                for (a, b) in zip(line, line.dropFirst()) where a.maxX > b.minX { fail("row \(index) is not in order") }
            }
            guard !row.tall.isEmpty else {
                if !lower.isEmpty { fail("a plain row with two lines") }
                continue
            }
            for item in row.items {
                let frame = rows.frames[item]
                if row.tall.contains(item) {
                    if frame.height != bounds.height { fail("a tall favourite of \(frame.height) in \(bounds.height)") }
                    if frame.width > width * LibraryRows.widestTall + 1 { fail("a favourite of \(frame.width)") }
                } else if !(target * 0.66 - 1...target * 1.5 + 1).contains(frame.height) {
                    fail("a line of \(frame.height) for \(target)")
                }
                // Nothing is cut: a picture has its own shape, but for the rounding to whole points.
                let shape = JustifiedRows.aspect(aspects[item])
                if abs(frame.width - frame.height * shape) > 1.5 + shape { fail("photo \(item) has another shape: \(frame)") }
            }
        }
    }

    func testRandomPhotosFillTheGridWithoutHoles() {
        var generator = Generator(state: 7)
        for round in 0..<1_500 {
            let aspects = photos(Int.random(in: 0...90, using: &generator), &generator)
            let share = [0.02, 0.1, 0.35, 1][round % 4]
            let favourites = aspects.indices.filter { _ in Double.random(in: 0...1, using: &generator) < share }
            let width = Double(Int.random(in: 240...2_600, using: &generator))
            let target = Double(Int.random(in: 70...420, using: &generator))
            check(rows(aspects, favourites, width: width, target: target), aspects, width: width, target: target,
                  "round \(round), \(aspects.count) photos, \(width) pt, rows of \(target)")
        }
    }

    func testStrangeShapes() {
        var generator = Generator(state: 21)
        for round in 0..<400 {
            let aspects = (0..<40).map { _ in
                [0, -1, .nan, .infinity, 0.05, 0.2, 1, 9, 30].randomElement(using: &generator)!
            }
            let width = Double(Int.random(in: 300...1_600, using: &generator))
            let result = rows(aspects, Array(aspects.indices), width: width, target: 190)
            XCTAssertEqual(result.frames.count, 40, "round \(round)")
            XCTAssertTrue(result.frames.allSatisfy { $0.width >= 1 && $0.minX >= 0 && $0.maxX.isFinite && $0.maxY.isFinite })
            XCTAssertEqual(result.rows.flatMap(\.items), Array(0..<40))
        }
    }

    func testWithoutFavouritesNothingChanges() {
        var generator = Generator(state: 3)
        for _ in 0..<50 {
            let aspects = photos(60, &generator)
            let width = Double(Int.random(in: 300...1_800, using: &generator))
            let plain = JustifiedRows(aspects: aspects, width: width, targetHeight: 190, gap: gap)
            let result = rows(aspects, [], width: width, target: 190)
            XCTAssertEqual(result.rows.map(\.items), plain.rows.map(\.range))
            XCTAssertEqual(result.frames.map(\.minX), plain.rows.flatMap { $0.frames.map(\.minX) })
        }
    }

    /// The picture of the design: a favourite with two rows of photos beside it.
    func testAFavouriteIsAsHighAsTwoRows() {
        let aspects = Array(repeating: 1.5, count: 40)
        for favourite in 0..<12 {
            for width in [900.0, 1_100, 1_400, 1_800] {
                let result = rows(aspects, [favourite], width: width, target: 190)
                XCTAssertEqual(result.rows.flatMap(\.tall), [favourite], "photo \(favourite) at \(width)")
                XCTAssertGreaterThan(result.frames[favourite].height, 1.4 * 190)
                check(result, aspects, width: width, target: 190, "photo \(favourite) at \(width)")
            }
        }
    }

    func testFavouritesAreTallInANormalWindow() {
        var generator = Generator(state: 11)
        var all = (wanted: 0, tall: 0), alone = (wanted: 0, tall: 0), lines: [Double] = []
        for _ in 0..<300 {
            let aspects = photos(120, &generator)
            let favourites = aspects.indices.filter { aspects[$0] < 1.8 && Int.random(in: 0..<14, using: &generator) == 0 }
            let width = Double(Int.random(in: 850...1_900, using: &generator))
            let result = rows(aspects, favourites, width: width, target: 190)
            let tall = Set(result.rows.flatMap(\.tall))
            for item in favourites {
                all.wanted += 1
                all.tall += tall.contains(item) ? 1 : 0
                // Away from other favourites, panoramas and the end of the photos.
                let near = max(0, item - 5)...min(119, item + 5)
                guard item < 112, !near.contains(where: { aspects[$0] > 2 || ($0 != item && favourites.contains($0)) })
                else { continue }
                alone.wanted += 1
                alone.tall += tall.contains(item) ? 1 : 0
            }
            for row in result.rows where !row.tall.isEmpty {
                lines += row.items.filter { !tall.contains($0) }.map { result.frames[$0].height }
            }
        }
        XCTAssertGreaterThan(Double(alone.tall) / Double(alone.wanted), 0.96, "\(alone)")
        XCTAssertGreaterThan(Double(all.tall) / Double(all.wanted), 0.85, "\(all)")
        let far = lines.filter { !(190 * 0.75...190 * 1.33).contains($0) }
        XCTAssertLessThan(Double(far.count) / Double(lines.count), 0.1, "the rows beside them are near the size of the others")
    }

    func testTwoFavouritesNextToEachOtherAreBothTall() {
        let aspects = Array(repeating: 1.5, count: 24)
        // The first photos of a row, for each width.
        for (width, first) in [(900.0, 6), (1_100, 8), (1_400, 10)] {
            let pair = [first, first + 1]
            XCTAssertEqual(rows(aspects, pair, width: width, target: 190).rows.flatMap(\.tall), pair, "at \(width)")
        }
    }

    /// A small album: the photos do not fill the width, and the favourite still has two rows beside it.
    func testAFewPhotosWithAFavourite() {
        let result = rows([1.5, 1.5, 1.5, 1.5, 1.5], [0], width: 1_600, target: 190)
        XCTAssertEqual(result.rows.map(\.tall), [[0]])
        XCTAssertEqual(result.frames[0], CGRect(x: 0, y: 0, width: 576, height: 384))
        XCTAssertFalse(result.rows[0].isFull)
        XCTAssertEqual(result.frames[1].minX, 580)
        XCTAssertEqual(result.frames[3].origin, CGPoint(x: 580, y: 194))
    }

    func testNoRoomBesideIt() {
        let aspects = Array(repeating: 1.5, count: 20)
        // Two rows would take more than the window.
        let narrow = rows(aspects, [4], width: 330, target: 190)
        XCTAssertTrue(narrow.rows.allSatisfy(\.tall.isEmpty))
        XCTAssertEqual(narrow, rows(aspects, [], width: 330, target: 190))
        // The narrow window with the sidebar still has room for one column.
        XCTAssertEqual(rows(aspects, [4], width: 620, target: 190).rows.flatMap(\.tall), [4])
        // A panorama is wide enough in one row.
        var panorama = aspects
        panorama[4] = 4
        XCTAssertTrue(rows(panorama, [4], width: 1_100, target: 190).rows.allSatisfy(\.tall.isEmpty))
        // Nobody is beside it.
        XCTAssertTrue(rows([1.5], [0], width: 1_100, target: 190).rows.allSatisfy(\.tall.isEmpty))
        XCTAssertTrue(rows([1.5, 1.5], [0], width: 1_100, target: 190).rows.allSatisfy(\.tall.isEmpty))
    }

    /// More photos at the end, as an older card gives: what is above the last rows stays where it is.
    func testMorePhotosAtTheEndMoveNothingAbove() {
        var generator = Generator(state: 5)
        for round in 0..<200 {
            let aspects = photos(150, &generator)
            let favourites = aspects.indices.filter { _ in Int.random(in: 0..<6, using: &generator) == 0 }
            let width = Double(Int.random(in: 500...1_800, using: &generator))
            let all = rows(aspects, favourites, width: width, target: 190)
            let count = Int.random(in: 40...140, using: &generator)
            let part = rows(Array(aspects.prefix(count)), favourites.filter { $0 < count }, width: width, target: 190)
            // A block looks at most three rows ahead.
            let settled = part.rows.dropLast(4)
            XCTAssertEqual(Array(settled), Array(all.rows.prefix(settled.count)), "round \(round)")
        }
    }

    func testAChangedHeartOnlyMovesTheRowsFromThere() {
        var generator = Generator(state: 9)
        let aspects = photos(400, &generator)
        let before = rows(aspects, [], width: 1_100, target: 190), after = rows(aspects, [200], width: 1_100, target: 190)
        let same = before.rows.prefix { !$0.items.contains(200) }
        XCTAssertEqual(Array(same), Array(after.rows.prefix(same.count)))
    }

    /// A wide window, small photos and a heart on every third one: many groups of photos between the favourites of a row.
    func testManyFavouritesInAWideWindowAreFast() {
        var generator = Generator(state: 7)
        let aspects = (0..<4_000).map { _ in Double.random(in: 0..<1, using: &generator) < 0.7 ? 0.667 : 1.5 }
        let favourites = aspects.indices.filter { _ in Double.random(in: 0..<1, using: &generator) < 0.3 }
        let start = ContinuousClock.now
        let result = rows(aspects, favourites, width: 2_400, target: 70)
        let time = start.duration(to: .now)
        print("4,000 photos, 30% favourites, 2,400 pt: \(time), \(result.rows.count) rows")
        XCTAssertLessThan(time, .milliseconds(1_500))
        check(result, aspects, width: 2_400, target: 70, "many favourites")
        let tall = result.rows.reduce(0) { $0 + $1.tall.count }
        XCTAssertGreaterThan(tall, favourites.count / 2, "most hearts are still two rows high")
    }

    func testManyPhotosAreFast() {
        var generator = Generator(state: 1)
        let aspects = photos(20_000, &generator)
        for share in [30, 1] {
            let favourites = aspects.indices.filter { $0 % share == 0 }
            let start = ContinuousClock.now
            let result = rows(aspects, favourites, width: 1_400, target: 190)
            let time = start.duration(to: .now)
            print("20,000 photos, 1 favourite in \(share): \(time), \(result.rows.count) rows")
            XCTAssertLessThan(time, .milliseconds(share == 1 ? 1_500 : 250))
        }
    }
}
