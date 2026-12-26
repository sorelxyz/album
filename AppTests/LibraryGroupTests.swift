import AppKit
import RollCore
import RollEngine
import XCTest
@testable import Roll

/// Similar photos as one tile in the library: what shows, what a click does, and that nothing touches a photo that is hidden.
@MainActor
final class LibraryGroupTests: XCTestCase {
    /// Photo 1 is the newest one. One day lies between two photos.
    private func photo(
        _ id: Int64, kind: MediaKind = .photo, of source: Int64? = nil, day: Double? = nil, favourite: Bool = false
    ) -> Asset {
        Asset(
            id: id, contentHash: "hash\(id)", originalName: "P\(id).RW2", kind: kind,
            captureDate: Date(timeIntervalSince1970: 1_797_000_000 - (day ?? Double(source ?? id)) * 86_400), timeZoneOffsetSeconds: 0,
            byteSize: 1, pixelWidth: 3000, pixelHeight: 2000, durationSeconds: kind == .video ? 12 : nil, remoteID: "r\(id)",
            localPath: "/x", isFavourite: favourite, aiSourceID: source, aiPrompt: source == nil ? nil : "warmer")
    }

    private func groups(_ groups: PhotoGroup...) -> [Int64: PhotoGroup] { self.groups(groups) }

    private func groups(_ groups: [PhotoGroup]) -> [Int64: PhotoGroup] {
        groups.reduce(into: [:]) { found, group in for id in group.members { found[id] = group } }
    }

    private func ids(_ content: LibraryContent) -> [Int64] { content.assets.compactMap(\.id) }

    // MARK: What shows

    func testAGroupIsOneTileInThePlaceOfItsNewestPhoto() {
        var content = LibraryContent(
            assets: (1...8).map { photo($0) }, groups: groups(.init(id: 5, members: [2, 3, 4], top: 3), .init(id: 6, members: [7, 8], top: 7)))
        XCTAssertEqual(ids(content), [1, 3, 5, 6, 7])
        XCTAssertEqual(content.numbers, [1: .init(count: 3), 4: .init(count: 2)])
        XCTAssertEqual(content.aspects.count, 5)
        XCTAssertEqual(content.months.last?.range.upperBound, 5)

        content.setOpen([5])
        XCTAssertEqual(ids(content), [1, 2, 3, 4, 5, 6, 7])
        XCTAssertEqual(content.numbers, [1: .init(count: 3, isOpen: true), 6: .init(count: 2)])
        content.setOpen([99])
        XCTAssertEqual(ids(content), [1, 3, 5, 6, 7], "a group that is gone is not open")
        XCTAssertEqual(LibraryGroups.Number(count: 3).action, "Show all 3")
        XCTAssertEqual(LibraryGroups.Number(count: 3, isOpen: true).action, "Close the group")
    }

    /// Photos from far apart can be one group, by hand. Its tiles stand in one place, and the months stay in order.
    func testAnOpenGroupStandsTogether() {
        let photos = (1...5).map { photo(Int64($0), day: Double($0) * 40) }
        var content = LibraryContent(assets: photos, groups: groups(.init(id: 1, members: [2, 5], top: 5)))
        XCTAssertEqual(ids(content), [1, 5, 3, 4])
        XCTAssertEqual(content.months.count, 4)
        XCTAssertEqual(content.months.map(\.month), content.months.map(\.month).sorted(by: >))
        content.setOpen([1])
        XCTAssertEqual(ids(content), [1, 2, 5, 3, 4])
        XCTAssertEqual(content.months.map(\.range), [0..<1, 1..<3, 3..<4, 4..<5])
    }

    func testAIEditsStayBesideTheirPhoto() {
        let photos = [photo(1), photo(20, of: 1), photo(2), photo(21, of: 2), photo(22, of: 2), photo(3)]
        var content = LibraryContent(assets: photos, groups: groups(.init(id: 1, members: [1, 2], top: 2)))
        XCTAssertEqual(ids(content), [2, 21, 22, 20, 3], "first those of the photo that shows")
        XCTAssertEqual(content.numbers, [0: .init(count: 2)])
        content.setOpen([1])
        XCTAssertEqual(ids(content), [1, 20, 2, 21, 22, 3])
    }

    /// The photos and the groups are read one after the other.
    func testAPhotoThatIsGoneBetweenTheTwoReads() {
        let one = LibraryContent(assets: [photo(1), photo(3)], groups: groups(.init(id: 1, members: [1, 2], top: 2)))
        XCTAssertEqual(ids(one), [1, 3])
        XCTAssertEqual(one.numbers, [:])
        let two = LibraryContent(assets: [photo(1), photo(3)], groups: groups(.init(id: 1, members: [1, 2, 3], top: 2)))
        XCTAssertEqual(ids(two), [1])
        XCTAssertEqual(two.numbers, [0: .init(count: 2)])
    }

    func testSearchAndAlbumsHaveNoGroups() throws {
        let catalog = try Catalog.inMemory()
        let made = try (1...4).map { index in
            var asset = photo(Int64(index), favourite: true)
            asset.id = nil
            return try XCTUnwrap(catalog.insertAsset(asset, subjects: [("dog", 1)], collections: ["Rome"]).id)
        }
        try catalog.groupPhotos(ids: Array(made.prefix(3)))
        XCTAssertEqual(try LibraryContent.load(SearchQuery(), from: catalog).assets.count, 2)
        for query in [
            SearchQuery(text: "dog"), SearchQuery(tokens: [.collection("Rome")]), SearchQuery(tokens: [.favourites]),
            SearchQuery(tokens: [.kind(.photo)]),
        ] {
            let content = try LibraryContent.load(query, from: catalog)
            XCTAssertEqual(content.assets.count, 4)
            XCTAssertEqual(content.numbers, [:])
        }
    }

    // MARK: The page

    private struct Page {
        var library: LibraryViewController
        var environment: AppEnvironment
        var engine: StubEngine
        var window: NSWindow

        @MainActor var ids: [Int64] { library.content.assets.compactMap(\.id) }
        @MainActor var chosen: [Int64] { library.chosen.compactMap(\.id) }
        var calls: [String] { engine.state.withLock { $0.libraryCalls } }

        /// A click on the grid, through its events.
        @MainActor func click(_ point: CGPoint, _ modifiers: NSEvent.ModifierFlags = []) {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = NSEvent.mouseEvent(
                    with: type, location: library.gridView.convert(point, to: nil), modifierFlags: modifiers, timestamp: 100,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
                if type == .leftMouseDown { library.gridView.mouseDown(with: event) } else { library.gridView.mouseUp(with: event) }
            }
        }

        @MainActor func number(_ item: Int) -> CGPoint {
            let tile = library.layout.frame(of: item)!
            let number = PhotoCell.numberFrame(in: tile.size, count: library.content.numbers[item]!.count)
            return CGPoint(x: tile.minX + number.midX, y: tile.minY + number.midY)
        }

        @MainActor func titles(_ item: Int) -> [String] {
            library.gridMenu(item)?.items.filter { !$0.isSeparatorItem }.map(\.title) ?? []
        }

        @MainActor func press(_ title: String, on item: Int) {
            let menu = library.gridMenu(item)!
            menu.performActionForItem(at: menu.indexOfItem(withTitle: title))
        }
    }

    private func page(_ content: LibraryContent, query: SearchQuery = SearchQuery()) async throws -> Page {
        let engine = StubEngine()
        let environment = AppEnvironment(engine: engine)
        environment.libraryRowHeight = 190
        let library = LibraryViewController(environment: environment, query: query)
        library.view.frame = NSRect(x: 0, y: 0, width: 1100, height: 700)
        let window = NSWindow(contentRect: library.view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = library.view
        library.view.layoutSubtreeIfNeeded()
        // The page reads the empty catalog first; that must not take the photos away later.
        try await waitFor { library.emptyTitle != nil }
        library.show(content)
        library.view.layoutSubtreeIfNeeded()
        library.gridView.layoutSubtreeIfNeeded()
        return Page(library: library, environment: environment, engine: engine, window: window)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        for _ in 0..<400 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition())
    }

    /// 60 photos; 41, 42 and 43 are a group, and so are 2 to 6.
    private var library60: LibraryContent {
        LibraryContent(
            assets: (1...60).map { photo($0) },
            groups: groups(.init(id: 1, members: [2, 3, 4, 5, 6], top: 4), .init(id: 2, members: [41, 42, 43], top: 41)))
    }

    /// Everything that the library does with photos gets the top photo, and none that is hidden.
    func testAClosedGroupIsOnlyItsTopPhoto() async throws {
        let page = try await page(library60), library = page.library
        XCTAssertEqual(page.ids.prefix(3), [1, 4, 7])

        library.gridChooseAll()
        XCTAssertEqual(page.chosen, page.ids)
        XCTAssertEqual(page.chosen.count, 60 - 4 - 2)
        library.clearSelection()

        // ⇧ from the photo before the group to the one after it.
        library.gridClicked(0, onCheck: true, modifiers: [])
        library.gridClicked(2, onCheck: false, modifiers: .shift)
        XCTAssertEqual(page.chosen, [1, 4, 7])
        library.saveAsJPG(nil)
        XCTAssertEqual(page.environment.photosToExport, [1, 4, 7])
        page.environment.photosToExport = []
        library.addToAlbum(library.chosen)
        XCTAssertEqual(page.environment.albumPrompt?.assetIDs, [1, 4, 7])
        XCTAssertTrue(library.toggleFavourites())
        try await waitFor { page.calls.count == 1 }
        XCTAssertTrue(library.gridKey(.delete))
        try await waitFor { page.calls.count == 2 }
        XCTAssertEqual(page.calls, ["favourite 1,4,7", "delete 1,4,7"])
        library.clearSelection()

        // The menu of the tile, and a click on it.
        page.press("Delete", on: 1)
        try await waitFor { page.calls.count == 3 }
        XCTAssertEqual(page.calls.last, "delete 4")
        library.gridClicked(1, onCheck: false, modifiers: [])
        XCTAssertEqual(page.environment.route, .photo(4, context: SearchQuery()))
    }

    func testAClickOnTheNumberOpensAndCloses() async throws {
        let page = try await page(library60)
        page.click(page.number(1))
        XCTAssertEqual(page.ids.prefix(8), [1, 2, 3, 4, 5, 6, 7, 8])
        XCTAssertEqual(page.library.content.numbers[1], .init(count: 5, isOpen: true))
        XCTAssertEqual(page.environment.route, .library(SearchQuery()), "no photo opened")

        // While photos are chosen the number is still a number, and a photo that hides is not chosen any more.
        page.library.gridClicked(3, onCheck: true, modifiers: [])
        page.library.gridClicked(4, onCheck: true, modifiers: [])
        XCTAssertEqual(page.chosen, [4, 5])
        page.click(page.number(1))
        XCTAssertEqual(page.ids.prefix(3), [1, 4, 7])
        XCTAssertEqual(page.chosen, [4])
        // With ⌘ a click chooses, wherever it is.
        page.click(page.number(1), .command)
        XCTAssertEqual(page.chosen, [])
    }

    /// The engine says that something changed: an open group stays open. A search closes it.
    func testAnOpenGroupStaysOpenAfterARefresh() async throws {
        let page = try await page(library60)
        page.click(page.number(1))
        page.library.show(library60)
        XCTAssertEqual(page.ids.count, 60 - 2)
        page.library.show(LibraryContent(assets: [photo(1)]))
        page.library.show(library60)
        XCTAssertEqual(page.ids.count, 60 - 4 - 2)
    }

    /// The first photo of each group is wide and its top photo is not, so some tiles change their line when a group opens.
    func testOpeningKeepsTheScrollPlace() async throws {
        let photos = (1...200).map { id in
            var asset = photo(Int64(id))
            (asset.pixelWidth, asset.pixelHeight) = id % 7 == 0 ? (4000, 1500) : id % 7 == 2 ? (2000, 3000) : (3000, 2000)
            return asset
        }
        let made = (3...24).map { (index: Int64) in
            PhotoGroup(id: index, members: [index * 7, index * 7 + 1, index * 7 + 2], top: index * 7 + 2)
        }
        let page = try await page(LibraryContent(assets: photos, groups: groups(made))), library = page.library
        var moves = 0
        for group in made {
            let item = try XCTUnwrap(page.ids.firstIndex(of: group.top)), y = try XCTUnwrap(library.layout.frame(of: item)).minY
            library.scroll(toY: y - 200)
            page.click(page.number(item))
            XCTAssertEqual(page.ids[item...].prefix(3), group.members[...])
            let opened = try XCTUnwrap(library.layout.frame(of: item)).minY
            XCTAssertEqual(opened - library.scrollView.documentVisibleRect.minY, 200, accuracy: 1, "opened")
            page.click(page.number(item))
            let closed = try XCTUnwrap(library.layout.frame(of: item)).minY
            XCTAssertEqual(closed - library.scrollView.documentVisibleRect.minY, 200, accuracy: 1, "closed")
            if abs(opened - closed) > 1 { moves += 1 }
        }
        XCTAssertGreaterThan(moves, 0, "else this test proves nothing")
    }

    /// The first scan makes groups all over the library while the user looks at it. The photo at the top can be one that a
    /// closed group hides.
    func testThePhotoAtTheTopGoesIntoAGroup() async throws {
        let photos = (1...200).map { photo($0) }
        let page = try await page(LibraryContent(assets: photos)), library = page.library
        let item = try XCTUnwrap(page.ids.firstIndex(of: 130))
        library.scroll(toY: try XCTUnwrap(library.layout.frame(of: item)).minY)
        let first = page.ids[try XCTUnwrap(library.topAnchor?.item)], y = library.scrollView.documentVisibleRect.minY
        // Groups of five; the photo at the top is not the one that stands for its group.
        let made = stride(from: Int64(1), to: 200, by: 5).map { start in
            PhotoGroup(id: start, members: Array(start..<(start + 5)), top: first == start ? start + 1 : start)
        }
        library.show(LibraryContent(assets: photos, groups: groups(made)))
        XCTAssertFalse(page.ids.contains(first))
        let group = try XCTUnwrap(made.first { $0.members.contains(first) })
        let tile = try XCTUnwrap(library.layout.frame(of: XCTUnwrap(page.ids.firstIndex(of: group.top))))
        XCTAssertLessThan(library.scrollView.documentVisibleRect.minY, y, "else this test proves nothing")
        XCTAssertTrue(library.scrollView.documentVisibleRect.contains(CGPoint(x: tile.midX, y: tile.midY)))
        XCTAssertEqual(tile.minY, library.scrollView.documentVisibleRect.minY, accuracy: 10)
    }

    func testTheTileShowsAndSaysItsNumber() async throws {
        let page = try await page(library60)
        func cell(_ item: Int) throws -> PhotoCell {
            try XCTUnwrap(page.library.gridView.item(at: IndexPath(item: item, section: 0)) as? PhotoCell)
        }
        XCTAssertNil(try cell(0).number)
        XCTAssertEqual(try cell(1).number, .init(count: 5))
        let names = try XCTUnwrap(cell(1).view.accessibilityCustomActions()?.map(\.name))
        XCTAssertEqual(names, ["Choose", "Add to Favourites", "Show all 5"])
        XCTAssertEqual(try cell(1).view.accessibilityCustomActions()?.last?.handler?(), true)
        page.library.gridView.layoutSubtreeIfNeeded()
        XCTAssertEqual(try cell(1).number, .init(count: 5, isOpen: true))
        XCTAssertEqual(try cell(1).view.accessibilityCustomActions()?.last?.name, "Close the group")
        XCTAssertNil(try cell(2).number)

        // A circle, and a capsule for a number with two digits or more.
        let size = CGSize(width: 285, height: 190)
        XCTAssertEqual(PhotoCell.numberFrame(in: size, count: 5), CGRect(x: 253, y: 6, width: 26, height: 26))
        XCTAssertGreaterThan(PhotoCell.numberFrame(in: size, count: 124).width, 26)
        XCTAssertFalse(PhotoCell.numberFrame(in: CGSize(width: 90, height: 60), count: 12).intersects(PhotoCell.checkFrame))
    }

    // MARK: The menu

    func testTheMenuOfAPhoto() async throws {
        let page = try await page(library60), library = page.library
        let plain = ["Add to album…", "Show in Finder", "Delete"]
        XCTAssertEqual(page.titles(0), plain, "a photo that stands alone")
        XCTAssertEqual(page.titles(1), ["Add to album…", "Show in Finder", "Take out of the group", "Delete"], "the top photo")
        page.click(page.number(1))
        XCTAssertEqual(page.titles(1), ["Add to album…", "Show in Finder", "Put on top", "Take out of the group", "Delete"])
        page.press("Put on top", on: 1)
        try await waitFor { page.calls == ["top 2"] }
        page.press("Take out of the group", on: 2)
        try await waitFor { page.calls == ["top 2", "take out 3"] }
        // Each clears the selection when it is done.
        try await Task.sleep(for: .milliseconds(30))

        // Several of one group are a group already.
        library.gridClicked(1, onCheck: true, modifiers: [])
        library.gridClicked(2, onCheck: true, modifiers: [])
        XCTAssertFalse(page.titles(1).contains("Group"))
        library.gridClicked(6, onCheck: true, modifiers: [])
        XCTAssertTrue(page.titles(6).contains("Group"))
        XCTAssertFalse(page.titles(6).contains("Take out of the group"), "one of them is in none")
        page.press("Group", on: 6)
        try await waitFor { page.calls.count == 3 }
        XCTAssertEqual(page.calls.last, "group 2,3,7")
        try await waitFor { library.selection.isEmpty }
    }

    func testVideosAIEditsAndOtherPagesHaveNoGroupMenu() async throws {
        let photos = [photo(1), photo(20, of: 1), photo(2, kind: .video), photo(3)]
        let first = try await page(LibraryContent(assets: photos))
        for item in 0..<3 { first.library.gridClicked(item, onCheck: true, modifiers: []) }
        XCTAssertFalse(first.titles(0).contains("Group"), "one photo, its AI edit and a video")
        first.library.gridClicked(3, onCheck: true, modifiers: [])
        first.press("Group", on: 0)
        try await waitFor { first.calls == ["group 1,3"] }

        let album = try await page(LibraryContent(assets: photos), query: SearchQuery(tokens: [.collection("Rome")]))
        album.library.gridClicked(0, onCheck: true, modifiers: [])
        album.library.gridClicked(3, onCheck: true, modifiers: [])
        XCTAssertFalse(album.titles(0).contains("Group"), "nothing would show it there")
    }

    // MARK: Under the photo

    func testTheRowsUnderAPhoto() throws {
        let catalog = try Catalog.inMemory()
        let made = try (1...4).map { index in
            var asset = photo(Int64(index))
            asset.id = nil
            return try XCTUnwrap(catalog.insertAsset(asset, subjects: [], collections: []).id)
        }
        try catalog.groupPhotos(ids: Array(made.prefix(3)))
        var edit = photo(9)
        (edit.id, edit.aiPrompt) = (nil, "warmer")
        let ai = try XCTUnwrap(catalog.insertAIEdit(edit, of: made[1], subjects: []).id)
        func rows(_ id: Int64) throws -> [[Int64]] {
            let details = try XCTUnwrap(PhotoDetails.load(catalog: catalog, assetID: id))
            let state = PhotoViewState()
            (state.assetID, state.details) = (id, details)
            XCTAssertEqual(state.showsRow, !(details.family + details.group).isEmpty)
            return [details.family.map(\.id), details.group.map(\.id)]
        }
        XCTAssertEqual(try rows(made[0]), [[], Array(made.prefix(3))], "its group, in the order of the library")
        XCTAssertEqual(try rows(made[1]), [[made[1], ai], []], "a photo with AI edits keeps their row")
        XCTAssertEqual(try rows(ai), [[made[1], ai], []])
        XCTAssertEqual(try rows(made[3]), [[], []])
        // A turned photo of the group has its turned shape.
        var turn = EditRecipe()
        turn.crop.quarterTurns = 1
        try catalog.saveEdit(assetID: made[2], recipe: turn, now: Date())
        let shapes = try XCTUnwrap(PhotoDetails.load(catalog: catalog, assetID: made[0])).group.map(\.aspect)
        XCTAssertEqual(shapes, [1.5, 1.5, 2.0 / 3])
        XCTAssertEqual(GroupRow.name(1, of: 3), "Photo 2 of 3 in this group")
    }
}
