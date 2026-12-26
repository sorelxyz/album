import AppKit
import RollCore
import RollEngine
import XCTest
@testable import Roll

/// The selection box, the hearts and the bar of a library page, through the events of the grid in a window that never shows.
@MainActor
final class LibrarySelectTests: XCTestCase {
    private func photo(_ index: Int, kind: MediaKind = .photo, favourite: Bool = false) -> Asset {
        Asset(
            id: Int64(index + 1), contentHash: "hash\(index)", originalName: "P\(index).RW2", kind: kind,
            captureDate: Date(timeIntervalSince1970: 1_798_000_000 - Double(index) * 86_400), timeZoneOffsetSeconds: 0, byteSize: 1,
            pixelWidth: 3000, pixelHeight: 2000, durationSeconds: kind == .video ? 12 : nil, remoteID: "r\(index)",
            localPath: "/x", isFavourite: favourite)
    }

    private struct Page {
        var library: LibraryViewController
        var environment: AppEnvironment
        var engine: StubEngine
        var window: NSWindow

        @MainActor func event(
            _ type: NSEvent.EventType, _ point: CGPoint, at time: TimeInterval = 100, _ modifiers: NSEvent.ModifierFlags = []
        ) -> NSEvent {
            NSEvent.mouseEvent(
                with: type, location: library.gridView.convert(point, to: nil), modifierFlags: modifiers, timestamp: time,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }

        /// A quick drag through points of the grid.
        @MainActor func drag(_ points: [CGPoint], _ modifiers: NSEvent.ModifierFlags = [], ends: Bool = true) {
            library.gridView.mouseDown(with: event(.leftMouseDown, points[0], modifiers))
            for point in points.dropFirst() { library.gridView.mouseDragged(with: event(.leftMouseDragged, point, modifiers)) }
            if ends { library.gridView.mouseUp(with: event(.leftMouseUp, points.last!, modifiers)) }
        }

        @MainActor private func event(_ type: NSEvent.EventType, _ point: CGPoint, _ modifiers: NSEvent.ModifierFlags) -> NSEvent {
            event(type, point, at: 100, modifiers)
        }

        @MainActor func middle(_ item: Int) -> CGPoint {
            let frame = library.layout.frame(of: item)!
            return CGPoint(x: frame.midX, y: frame.midY)
        }
    }

    private func page(_ assets: [Asset]? = nil, size: NSSize = NSSize(width: 1100, height: 700)) async throws -> Page {
        let engine = StubEngine()
        let environment = AppEnvironment(engine: engine)
        environment.libraryRowHeight = 190
        let library = LibraryViewController(environment: environment, query: SearchQuery())
        library.view.frame = NSRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: library.view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = library.view
        library.view.layoutSubtreeIfNeeded()
        // The page reads the empty catalog first; that must not take the photos away later.
        try await waitFor { library.emptyTitle != nil }
        library.show(LibraryContent(assets: assets ?? (0..<120).map { photo($0) }))
        library.view.layoutSubtreeIfNeeded()
        library.gridView.layoutSubtreeIfNeeded()
        return Page(library: library, environment: environment, engine: engine, window: window)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }

    // MARK: A photo that waits for its file

    /// The reasons come after the page: a tile that is on the screen says them too, and forgets them.
    func testATileWithoutAPictureSaysWhyItWaits() async throws {
        var assets = (0..<3).map { photo($0) }
        assets[1].localPath = nil
        let page = try await page(assets), library = page.library
        func words(_ item: Int) -> String? {
            (library.gridView.item(at: IndexPath(item: item, section: 0)) as? PhotoCell)?.placeholder
        }
        try await waitFor { words(1) != nil }
        let keys = KeysStatus(activeMac: .init(isThisMac: true, name: "This Mac"))
        XCTAssertFalse(try XCTUnwrap(words(1)).contains("Missing"))
        let waiting = WaitingPhoto(assetID: 2, name: "P1055388.RW2", date: .now, reason: .missing)
        page.environment.recovery.take(RecoveryStatus(phase: .idle, waiting: [waiting]), keys: keys, hasKeys: true)
        try await waitFor { words(1)?.hasSuffix("Missing") == true }
        XCTAssertNil(words(0), "its file is on this Mac")
        // The cloud says that a click opens it from the backup.
        func hasCloud(_ item: Int) -> Bool? {
            (library.gridView.item(at: IndexPath(item: item, section: 0)) as? PhotoCell)?.showsCloud
        }
        XCTAssertEqual(hasCloud(1), false)
        for (reason, shows) in [(WaitingPhoto.Reason.neverUploaded, false), (.otherCopy, true), (.archived, true)] {
            var other = waiting
            other.reason = reason
            page.environment.recovery.take(RecoveryStatus(phase: .idle, waiting: [other]), keys: keys, hasKeys: true)
            try await waitFor { hasCloud(1) == shows }
        }
        page.environment.recovery.take(RecoveryStatus(phase: .idle, waiting: [waiting]), keys: keys, hasKeys: true)
        try await waitFor { words(1)?.hasSuffix("Missing") == true }
        let spoken = library.gridView.item(at: IndexPath(item: 1, section: 0))?.view.accessibilityLabel()
        XCTAssertEqual(spoken?.hasSuffix("not on this Mac, missing"), true)
        page.environment.recovery.take(.idle, keys: keys, hasKeys: true)
        try await waitFor { words(1)?.contains("Missing") == false }
        XCTAssertEqual(hasCloud(1), true)
        XCTAssertEqual(hasCloud(0), false)
    }

    /// The cloud of a tile that waits, and of one that opens from its small copy: two rules for one mark.
    func testASmallCopyNeedsNoCloudWhateverItsOriginalWaitsFor() async throws {
        let catalog = try Catalog.inMemory()
        for index in 0..<3 {
            var asset = photo(index)
            asset.id = nil
            if index > 0 { asset.localPath = nil }
            try catalog.insertAsset(asset, subjects: [], collections: [])
        }
        let ids = try catalog.search(SearchQuery()).compactMap(\.id)
        try await catalog.database.write { db in try LocalCopy(assetID: ids[1], state: .ready, version: 1, updatedAt: .now).insert(db) }
        let page = try await page([]), library = page.library
        library.show(try LibraryContent.load(SearchQuery(), from: catalog))
        library.view.layoutSubtreeIfNeeded()
        library.gridView.layoutSubtreeIfNeeded()
        func clouds() -> [Bool?] {
            (0..<3).map { (library.gridView.item(at: IndexPath(item: $0, section: 0)) as? PhotoCell)?.showsCloud }
        }
        XCTAssertEqual(clouds(), [false, false, true])
        let keys = KeysStatus(activeMac: .init(isThisMac: true, name: "This Mac"))
        for (reason, expected) in [(WaitingPhoto.Reason.missing, [false, false, false]), (.otherCopy, [false, false, true])] {
            let waiting = ids.dropFirst().map { WaitingPhoto(assetID: $0, name: "P.RW2", date: .now, reason: reason) }
            page.environment.recovery.take(RecoveryStatus(phase: .idle, waiting: waiting), keys: keys, hasKeys: true)
            try await waitFor { clouds() == expected }
        }
    }

    // MARK: Save as JPG

    func testSaveAsJPGFollowsTheChosenPhotosAndClosesWithThem() async throws {
        let page = try await page([photo(0), photo(1, kind: .video), photo(2), photo(3)])
        let library = page.library, environment = page.environment
        let save = NSMenuItem(title: "", action: #selector(SavesAsJPG.saveAsJPG(_:)), keyEquivalent: "")
        XCTAssertFalse(library.validateMenuItem(save), "nothing is chosen")
        library.gridClicked(1, onCheck: true, modifiers: [])
        XCTAssertFalse(library.validateMenuItem(save), "a video has no JPG")
        XCTAssertEqual(environment.photosToExport, [])

        library.gridClicked(0, onCheck: true, modifiers: [])
        XCTAssertTrue(library.validateMenuItem(save))
        library.saveAsJPG(nil)
        XCTAssertEqual(environment.photosToExport, [1])
        library.gridClicked(2, onCheck: true, modifiers: [])
        XCTAssertEqual(environment.photosToExport, [1, 3], "one more photo while the panel is open")

        library.saveAsJPG(nil)
        XCTAssertEqual(environment.photosToExport, [], "the same icon closes the panel")
        XCTAssertEqual(library.selection.ids, [1, 2, 3])
        library.saveAsJPG(nil)
        library.clearSelection()
        XCTAssertEqual(environment.photosToExport, [])
    }

    // MARK: The box

    func testADragOnAPhotoDrawsABoxAndChoosesWhatItTouches() async throws {
        let page = try await page(), library = page.library
        let first = library.layout.rows[0].items, second = library.layout.rows[1].items
        page.drag([page.middle(0), page.middle(1)], ends: false)
        XCTAssertFalse(library.boxView.isHidden)
        XCTAssertEqual(library.selection.ids, [1, 2])
        XCTAssertEqual(page.environment.draggedAssets, [], "no photo is picked up")
        // Down to the second row: every photo that the box touches, also a corner of it.
        library.gridView.mouseDragged(with: page.event(.leftMouseDragged, page.middle(second.lowerBound + 1)))
        XCTAssertTrue(library.selection.ids.isSuperset(of: [1, 2, Int64(second.lowerBound + 1), Int64(second.lowerBound + 2)]))
        XCTAssertFalse(library.selection.contains(Int64(first.upperBound)), "the last photo of the first row is not in the box")
        // Back: the box gets smaller.
        library.gridView.mouseDragged(with: page.event(.leftMouseDragged, page.middle(0).applying(.init(translationX: 9, y: 0))))
        XCTAssertEqual(library.selection.ids, [1])
        library.gridView.mouseUp(with: page.event(.leftMouseUp, page.middle(0)))
        XCTAssertTrue(library.boxView.isHidden)
        XCTAssertEqual(library.selection.ids, [1], "the end of a drag is not a click")
        XCTAssertEqual(page.environment.route, .library(SearchQuery()))
        XCTAssertNotNil(page.environment.shell.bottomBar)
    }

    func testABoxStartsAgainOrAdds() async throws {
        let page = try await page(), library = page.library
        page.drag([page.middle(0), page.middle(1)])
        page.drag([page.middle(3), page.middle(3).applying(.init(translationX: 12, y: 0))])
        XCTAssertEqual(library.selection.ids, [4], "a new box starts a new selection")
        page.drag([page.middle(0), page.middle(1)], .shift)
        XCTAssertEqual(library.selection.ids, [1, 2, 4])
        let below = library.layout.rows[1].items.lowerBound
        page.drag([page.middle(below), page.middle(below).applying(.init(translationX: 0, y: 12))], .command)
        XCTAssertEqual(library.selection.ids, [1, 2, 4, Int64(below + 1)])
        // Then ⇧ and a click, from the box on.
        library.gridClicked(below + 2, onCheck: false, modifiers: .shift)
        XCTAssertTrue(library.selection.ids.isSuperset(of: [1, 2, 4, Int64(below + 1), Int64(below + 2), Int64(below + 3)]))
    }

    func testABoxFromEmptySpace() async throws {
        let assets = (0..<6).map { photo($0) }
        let page = try await page(assets), library = page.library
        let below = CGPoint(x: 700, y: library.layout.photosHeight + 90)
        page.drag([below, page.middle(5)])
        XCTAssertTrue(library.selection.contains(6))
        // A click beside the photos takes the selection away, a click with ⌘ does not.
        library.gridView.mouseDown(with: page.event(.leftMouseDown, below))
        library.gridView.mouseUp(with: page.event(.leftMouseUp, below, .command))
        XCTAssertFalse(library.selection.isEmpty)
        library.gridView.mouseDown(with: page.event(.leftMouseDown, below))
        library.gridView.mouseUp(with: page.event(.leftMouseUp, below))
        XCTAssertTrue(library.selection.isEmpty)
        // An empty box too.
        library.gridClicked(0, onCheck: true, modifiers: [])
        page.drag([below, below.applying(.init(translationX: 40, y: 10))])
        XCTAssertTrue(library.selection.isEmpty)
    }

    /// The headline is a part of the page. Behind it are photos that were scrolled away: they are not in the box.
    func testABoxFromTheHeadline() async throws {
        let page = try await page(), library = page.library
        library.scroll(toPosition: 0.4)
        let headline = NSPoint(x: 300, y: 700 - 20)
        let hit = try XCTUnwrap(library.view.hitTest(headline))
        XCTAssertTrue(hit is LibraryPageView)
        func event(_ type: NSEvent.EventType, _ point: NSPoint) -> NSEvent {
            NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: 100, windowNumber: page.window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        }
        hit.mouseDown(with: event(.leftMouseDown, headline))
        hit.mouseDragged(with: event(.leftMouseDragged, NSPoint(x: 330, y: 700 - 160)))
        let top = library.scrollView.documentVisibleRect.minY
        XCTAssertFalse(library.selection.isEmpty)
        for id in library.selection.ids {
            XCTAssertGreaterThan(try XCTUnwrap(library.layout.frame(of: Int(id) - 1)).maxY, top)
        }
        hit.mouseUp(with: event(.leftMouseUp, NSPoint(x: 330, y: 700 - 160)))
        XCTAssertNil(library.box)
    }

    func testThePageScrollsAtItsEdgesAndTheBoxGrows() async throws {
        let page = try await page(), library = page.library
        page.drag([page.middle(1), CGPoint(x: 400, y: 648)], ends: false)
        let before = library.selection.count
        // The pointer stands still at the lower edge.
        try await waitFor { library.scrollView.documentVisibleRect.minY > 900 }
        XCTAssertGreaterThanOrEqual(library.selection.count, before + 4)
        XCTAssertTrue(library.selection.contains(2), "the start stays in the box")
        // Esc takes the box back, and the button that goes up later is no click.
        let escape = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 100, windowNumber: page.window.windowNumber, context: nil,
            characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        library.gridView.keyDown(with: escape)
        XCTAssertTrue(library.selection.isEmpty)
        XCTAssertTrue(library.boxView.isHidden)
        let place = library.scrollView.documentVisibleRect.minY
        library.gridView.mouseUp(with: page.event(.leftMouseUp, page.middle(1)))
        XCTAssertEqual(page.environment.route, .library(SearchQuery()))
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(library.scrollView.documentVisibleRect.minY, place, "the page stands still")
    }

    func testScrollSpeed() async throws {
        XCTAssertEqual(BoxScroll.speed(y: 300, height: 600), 0)
        XCTAssertLessThan(BoxScroll.speed(y: 20, height: 600), 0)
        XCTAssertGreaterThan(BoxScroll.speed(y: 590, height: 600), 0)
        XCTAssertGreaterThan(BoxScroll.speed(y: 620, height: 600), BoxScroll.speed(y: 590, height: 600))
        XCTAssertEqual(BoxScroll.speed(y: 5_000, height: 600), BoxScroll.fastest)
        XCTAssertEqual(BoxScroll.speed(y: -5_000, height: 600), -BoxScroll.fastest)
        XCTAssertEqual(BoxScroll.speed(y: 40, height: 80), 0, "a very low page can rest too")
    }

    /// A face scan or an import refreshes the page while the user draws.
    func testTheBoxStaysOnItsPhotosWhenNewOnesArrive() async throws {
        let page = try await page(), library = page.library
        page.drag([page.middle(0), page.middle(1)], ends: false)
        let more = (0..<4).map { index in
            var asset = photo(index)
            asset.id = Int64(1_000 + index)
            asset.contentHash = "new\(index)"
            return asset
        }
        library.show(LibraryContent(assets: more + (0..<120).map { photo($0) }))
        XCTAssertNotNil(library.box)
        XCTAssertTrue(library.selection.contains(1), "the box begins at the same photo")
        library.gridView.mouseUp(with: page.event(.leftMouseUp, page.middle(1)))
        XCTAssertNil(library.box)
    }

    // MARK: Picking photos up

    func testWhatADragDoes() async throws {
        let page = try await page(), library = page.library
        let spy = SpyActions()
        library.gridView.actions = spy
        func drag(after time: TimeInterval) {
            let start = page.middle(2)
            library.gridView.mouseDown(with: page.event(.leftMouseDown, start, at: 10))
            library.gridView.mouseDragged(with: page.event(.leftMouseDragged, start.applying(.init(translationX: 3, y: 0)), at: 10 + time))
            library.gridView.mouseDragged(with: page.event(.leftMouseDragged, start.applying(.init(translationX: 20, y: 0)), at: 10 + time))
            library.gridView.mouseUp(with: page.event(.leftMouseUp, start, at: 11))
        }
        drag(after: 0.1)
        XCTAssertEqual(spy.calls, ["box", "end"], "a quick drag draws a box")
        spy.calls = []
        drag(after: 0.3)
        XCTAssertEqual(spy.calls, ["drag 2"], "held down first: the photo comes along")
        spy.calls = []
        spy.taken = 2
        drag(after: 0.05)
        XCTAssertEqual(spy.calls, ["drag 2"], "a chosen photo comes along at once")
        spy.calls = []
        // A long press without a drag is a click.
        library.gridView.mouseDown(with: page.event(.leftMouseDown, page.middle(4), at: 10))
        library.gridView.mouseUp(with: page.event(.leftMouseUp, page.middle(4), at: 12))
        XCTAssertEqual(spy.calls, ["click 4"])
    }

    func testAHeldPhotoShowsIt() async throws {
        let page = try await page(), library = page.library
        library.gridView.mouseDown(with: page.event(.leftMouseDown, page.middle(2)))
        XCTAssertNil(library.held)
        try await waitFor { library.held == 2 }
        library.gridView.mouseUp(with: page.event(.leftMouseUp, page.middle(2)))
        XCTAssertNil(library.held)
        XCTAssertEqual(page.environment.route, .photo(3, context: SearchQuery()))
        XCTAssertTrue(library.gridTakes(0) == false)
    }

    // MARK: Hearts

    func testAClickOnTheHeart() async throws {
        let page = try await page(), library = page.library
        let frame = try XCTUnwrap(library.layout.frame(of: 1))
        let corner = CGPoint(x: frame.maxX - 15, y: frame.maxY - 14)
        library.gridView.mouseMoved(with: page.event(.mouseMoved, corner))
        XCTAssertEqual(library.hovered, GridHit(item: 1, part: .heart))
        library.gridView.mouseDown(with: page.event(.leftMouseDown, corner))
        library.gridView.mouseUp(with: page.event(.leftMouseUp, corner))
        XCTAssertEqual(page.environment.route, .library(SearchQuery()), "the photo does not open")
        XCTAssertEqual(library.content.assets[1].isFavourite, true, "at once")
        XCTAssertGreaterThan(try XCTUnwrap(library.layout.frame(of: 1)).height, frame.height * 1.4, "two rows high")
        try await waitFor { page.engine.state.withLock { $0.libraryCalls } == ["favourite 2"] }
        XCTAssertNil(page.environment.toasts.current, "one heart needs no message")

        // While photos are chosen, the corner chooses.
        library.gridClicked(0, onCheck: true, modifiers: [])
        let now = try XCTUnwrap(library.layout.frame(of: 1))
        XCTAssertEqual(library.gridItem(at: CGPoint(x: now.maxX - 15, y: now.maxY - 14))?.part, .photo)
    }

    func testTheKeyFAndTheHeartOfTheBar() async throws {
        let page = try await page([photo(0, favourite: true)] + (1..<30).map { photo($0) }), library = page.library
        XCTAssertFalse(library.gridKey(.favourite), "nothing is chosen")
        library.gridHovered(GridHit(item: 4))
        XCTAssertTrue(library.gridKey(.favourite), "the photo under the pointer")
        try await waitFor { page.engine.state.withLock { $0.libraryCalls } == ["favourite 5"] }

        for item in 0..<3 { library.gridClicked(item, onCheck: true, modifiers: []) }
        XCTAssertTrue(library.gridKey(.favourite))
        XCTAssertEqual(library.selection.count, 3, "the photos stay chosen")
        try await waitFor { page.environment.toasts.current != nil }
        XCTAssertEqual(page.environment.toasts.current?.text, "2 photos added to Favourites", "one was a favourite")
        library.gridUndo()
        try await waitFor { page.engine.state.withLock { $0.libraryCalls.count } == 3 }
        XCTAssertEqual(
            page.engine.state.withLock { $0.libraryCalls }, ["favourite 5", "favourite 2,3", "no favourite 2,3"],
            "the one from before stays a favourite")
        XCTAssertEqual(library.content.assets.prefix(3).map(\.isFavourite), [true, false, false])

        // All chosen ones are favourites: the key takes them back.
        library.gridClicked(1, onCheck: true, modifiers: [])
        library.gridClicked(2, onCheck: true, modifiers: [])
        XCTAssertTrue(library.gridKey(.favourite))
        XCTAssertFalse(library.content.assets[0].isFavourite)
    }

    func testTheKeyF() async throws {
        func key(_ characters: String, _ modifiers: NSEvent.ModifierFlags = []) -> LibraryGridView.Key? {
            LibraryGridView.key(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: 3)!)
        }
        XCTAssertEqual(key("f"), .favourite)
        XCTAssertEqual(key("F", .shift), .favourite)
        XCTAssertNil(key("f", .command), "⌘F searches")
    }

    func testVoiceOverChoosesAndMarks() async throws {
        let page = try await page([photo(0, favourite: true)] + (1..<20).map { photo($0) }), library = page.library
        let cell = try XCTUnwrap(library.gridView.item(at: IndexPath(item: 0, section: 0)))
        XCTAssertTrue(try XCTUnwrap(cell.view.accessibilityLabel()).hasSuffix(", favourite"))
        let actions = try XCTUnwrap(cell.view.accessibilityCustomActions())
        XCTAssertEqual(actions.map(\.name), ["Choose", "Remove from Favourites"])
        XCTAssertEqual(actions[0].handler?(), true)
        XCTAssertEqual(library.selection.ids, [1])
        XCTAssertEqual(cell.view.accessibilityCustomActions()?.first?.name, "Leave out")
        XCTAssertEqual(actions[1].handler?(), true)
        XCTAssertFalse(library.content.assets[0].isFavourite)
    }

    /// The page that shows only favourites has plain rows: there nothing would stand out.
    func testTheFavouritesPageHasPlainRows() async throws {
        let catalog = try Catalog.inMemory()
        for index in 0..<8 {
            var asset = photo(index, favourite: true)
            asset.id = nil
            _ = try catalog.insertAsset(asset, subjects: [], collections: [])
        }
        let ids = try catalog.search(SearchQuery()).compactMap(\.id)
        _ = try catalog.setFavourite(ids: ids, isFavourite: true)
        XCTAssertEqual(try LibraryContent.load(SearchQuery(), from: catalog).tall.count, 8)
        XCTAssertEqual(try LibraryContent.load(SearchQuery(tokens: [.favourites]), from: catalog).tall, [])
    }

    // MARK: Keys and places with tall favourites

    /// The arrows reach every photo, and up and down stay inside of a block.
    func testArrowsAroundATallFavourite() async throws {
        let page = try await page((0..<40).map { photo($0, favourite: $0 == 0) }), layout = page.library.layout
        let block = layout.rows[0]
        let tall = try XCTUnwrap(layout.frame(of: 0))
        XCTAssertEqual(tall.height, block.maxY - block.minY)
        let lower = try XCTUnwrap(block.items.dropFirst().first { layout.frame(of: $0)!.minY > block.minY })
        XCTAssertEqual(layout.item(.right, of: 0), 1)
        XCTAssertEqual(layout.item(.down, of: 1), lower)
        XCTAssertEqual(layout.item(.up, of: lower), 1)
        XCTAssertNil(layout.item(.up, of: 0))
        XCTAssertNil(layout.item(.up, of: 1))
        XCTAssertTrue(layout.rows[1].items.contains(try XCTUnwrap(layout.item(.down, of: 0))))
        XCTAssertEqual(layout.item(.up, of: layout.rows[1].items.lowerBound), 0)
        XCTAssertNil(layout.item(.down, of: 39))
        // Every point of the grid belongs to the photo that is drawn there.
        for item in 0..<40 {
            XCTAssertEqual(layout.item(at: page.middle(item)), item)
            XCTAssertEqual(layout.item(nearest: page.middle(item)), item)
        }
    }

    func testTheHeartOfAVideoIsBesideItsLength() async throws {
        let size = CGSize(width: 280, height: 190)
        let photo = PhotoCell.heartFrame(in: size, duration: ""), video = PhotoCell.heartFrame(in: size, duration: "0:12")
        XCTAssertEqual(photo.maxX, 276)
        XCTAssertLessThan(video.maxX, photo.minX + 5)
        XCTAssertEqual(video.minY, photo.minY)
        let narrow = PhotoCell.heartFrame(in: CGSize(width: 42, height: 74), duration: "12:34")
        XCTAssertGreaterThanOrEqual(narrow.minX, 0)
        XCTAssertLessThan(narrow.minY, 74 - 3 - 26)
    }
}

/// Writes down what the grid view asks for.
@MainActor
private final class SpyActions: LibraryGridActions {
    var calls: [String] = []
    var taken: Int?

    func gridItem(at point: CGPoint) -> GridHit? { GridHit(item: point.x < 900 && point.x > 580 ? 2 : 4) }
    func gridClicked(_ hit: GridHit, modifiers: NSEvent.ModifierFlags) { calls.append("click \(hit.item)") }
    func gridClickedBeside(modifiers: NSEvent.ModifierFlags) { calls.append("beside") }
    func gridHeld(_ item: Int?) {}
    func gridTakes(_ item: Int) -> Bool { taken == item }
    func gridDragged(_ item: Int, with event: NSEvent) { calls.append("drag \(item)") }
    func gridBoxBegan(at point: CGPoint, modifiers: NSEvent.ModifierFlags) { calls.append("box") }
    func gridBoxMoved(to windowPoint: CGPoint) {}
    func gridBoxEnded(keeps: Bool) { calls.append("end") }
    func gridHovered(_ hit: GridHit?) {}
    func gridMenu(_ item: Int) -> NSMenu? { nil }
    func gridKey(_ key: LibraryGridView.Key) -> Bool { false }
    func gridChooseAll() {}
    var gridCanUndo: Bool { false }
    func gridUndo() {}
}
