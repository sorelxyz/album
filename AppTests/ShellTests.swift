import RollCore
import RollEngine
import SwiftUI
import XCTest
@testable import Roll

/// The words next to the circle: how many of how many, how long, and one action.
final class BackupWordsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)  // 15 January 2027, 08:00 UTC
    private let utc = TimeZone(identifier: "UTC")!
    private let locale = Locale(identifier: "en_US")

    private func status(_ health: Health, pending: Int = 3, paused: Bool = false) -> EngineStatus {
        EngineStatus(health: health, pendingUploads: pending, lastSnapshotAt: nil, destinations: [], uploadsPaused: paused)
    }

    private func progress(
        hot: (Int64, Int64, Double), cold: (Int64, Int64, Double), safe: Int, total: Int, pause: PauseReason? = nil
    ) -> BackupProgress {
        func stage(_ v: (Int64, Int64, Double)) -> StageProgress {
            StageProgress(done: 0, total: 1, bytesDone: v.0, bytesTotal: v.1, bytesPerSecond: v.2)
        }
        return BackupProgress(
            local: .idle, hot: stage(hot), cold: stage(cold), files: [], pause: pause, filesTotal: total, filesSafe: safe)
    }

    private func words(
        _ status: EngineStatus?, _ progress: BackupProgress = .idle, copy: ImportProgress? = nil, library: Int = 0
    ) -> BackupWords {
        BackupWords.make(
            status: status, progress: progress, importProgress: copy, libraryCount: library, now: now, locale: locale,
            timeZone: utc)
    }

    func testCountsAndTimeWhileUploading() {
        // The slower cloud decides the time: 3,600 bytes at 1 byte a second.
        let w = words(status(.backingUp), progress(hot: (50, 100, 10), cold: (400, 4_000, 1), safe: 98, total: 312))
        XCTAssertEqual(w.state, .uploading)
        XCTAssertEqual(w.title, "98 of 312 backed up")
        XCTAssertEqual(w.detail?.replacingOccurrences(of: "\u{202F}", with: " "), "Done by 9:00 AM")
        XCTAssertEqual(w.action, .pause)
        XCTAssertEqual(w.fraction, 0.3, accuracy: 0.001)
    }

    func testNoTimeWithoutASpeed() {
        let w = words(status(.backingUp), progress(hot: (100, 100, 0), cold: (400, 4_000, 0), safe: 98, total: 312))
        XCTAssertEqual(w.title, "98 of 312 backed up")
        XCTAssertNil(w.detail)
    }

    /// Uploads can stop at any time, also on a slow network while a card is copied or a file has a problem.
    func testTheBackupPageCanAlwaysPause() {
        func button(_ health: Health, paused: Bool = false, copying: Bool = false) -> String? {
            BackupWords.pauseButton(status: status(health, paused: paused), copying: copying)?.title
        }
        XCTAssertEqual(button(.backingUp), "Pause")
        XCTAssertEqual(button(.attention("One file failed.")), "Pause")
        XCTAssertEqual(button(.backingUp, copying: true), "Pause backup")
        XCTAssertNil(button(.safe), "nothing is left to send")
        for health: Health in [.backingUp, .safe, .attention("One file failed.")] {
            XCTAssertEqual(button(health, paused: true), "Go on")
        }
        XCTAssertNil(BackupWords.pauseButton(status: nil, copying: false))
    }

    func testPausedSaysPausedAndGoesOn() {
        let w = words(
            status(.backingUp, paused: true),
            progress(hot: (0, 100, 0), cold: (0, 100, 0), safe: 98, total: 312, pause: .userPaused))
        XCTAssertEqual(w.state, .paused)
        XCTAssertEqual(w.detail, "Paused")
        XCTAssertEqual(w.action, .goOn)
    }

    func testCopyingComesFirst() {
        let copy = ImportProgress(cardID: "c", copied: 12, total: 98, bytesCopied: 1, bytesTotal: 2, currentFile: nil)
        let w = words(status(.backingUp), progress(hot: (0, 1, 1), cold: (0, 1, 1), safe: 0, total: 12), copy: copy)
        XCTAssertEqual(w.state, .copying)
        XCTAssertEqual(w.title, "12 of 98 copied")
        XCTAssertNil(w.action)
        XCTAssertEqual(w.fraction, 12.0 / 98, accuracy: 0.001)
    }

    /// "Backed up" is only for files that the engine calls safe on every cloud.
    func testSafeAndAttention() {
        XCTAssertEqual(words(status(.safe), library: 6_204).title, "All 6,204 backed up")
        XCTAssertEqual(words(status(.safe), library: 6_204).fraction, 1)
        let help = words(
            status(.attention("Cloud copy 1 refused the password")),
            progress(hot: (0, 10, 0), cold: (10, 10, 0), safe: 0, total: 5))
        XCTAssertEqual(help.state, .attention)
        XCTAssertEqual(help.title, "0 of 5 backed up")
        XCTAssertEqual(help.detail, "Cloud copy 1 refused the password.")
        XCTAssertEqual(help.action, .tryAgain)
        XCTAssertEqual(words(nil).state, .unknown)
        XCTAssertEqual(words(nil).fraction, 0)
    }

    func testWaitingReasons() {
        let p = progress(hot: (0, 10, 5), cold: (0, 10, 5), safe: 0, total: 5, pause: .noNetwork)
        XCTAssertEqual(words(status(.backingUp), p).detail, "Waits for the internet")
        XCTAssertEqual(
            BackupWords.reason(.destinationError(id: "hot", message: "x")), "One backup does not answer. Trying again.")
    }

    func testDoneByOnOtherDays() {
        func text(_ hours: Double) -> String {
            BackupWords.doneBy(now.addingTimeInterval(hours * 3600), now: now, locale: locale, timeZone: utc)
                .replacingOccurrences(of: "\u{202F}", with: " ")
        }
        XCTAssertEqual(text(2), "Done by 10:00 AM")
        XCTAssertEqual(text(24), "Done by tomorrow, 8:00 AM")
        XCTAssertEqual(text(72), "Done by Monday, 8:00 AM")
        XCTAssertEqual(text(24 * 9), "Done on January 24")
    }
}

@MainActor
final class SidebarTests: XCTestCase {
    func testTabsAreCentredClosedAndAtTheTopOpen() {
        let closed = SidebarLayout(height: 780, tabs: 4, open: false)
        XCTAssertEqual(closed.tabsTop, (780 - 218) / 2)
        XCTAssertEqual(closed.endTop + 3 * 50 + 2 * 6 + 14, 780)
        let open = SidebarLayout(height: 780, tabs: 4, open: true)
        XCTAssertEqual(open.tabsTop, 64)
        XCTAssertGreaterThan(open.albumsHeight, 200)
        XCTAssertLessThanOrEqual(open.albumsTop + open.albumsHeight, open.endTop)
    }

    func testRowsDoNotOverlapInTheSmallestWindow() {
        let closed = SidebarLayout(height: 540, tabs: 5, open: false)
        XCTAssertLessThan(closed.tabsTop + 5 * 50 + 4 * 6, closed.endTop)
        XCTAssertGreaterThanOrEqual(SidebarLayout(height: 540, tabs: 5, open: true).albumsHeight, 0)
    }

    func testEveryRouteHasItsRow() {
        for open in [false, true] {
            XCTAssertEqual(Sidebar.tab(for: .library(SearchQuery()), open: open), .library)
            XCTAssertEqual(Sidebar.tab(for: .person(1), open: open), .people)
            XCTAssertEqual(Sidebar.tab(for: .backup, open: open), .backup)
        }
        XCTAssertEqual(Sidebar.tab(for: .collection("Dogs"), open: true), .album("Dogs"))
        XCTAssertEqual(Sidebar.tab(for: .collection("Dogs"), open: false), .albums, "the album rows do not show")
    }

    func testAnOpenPhotoLeavesTheMarkerWhereItWas() {
        let photo = Route.photo(1, context: SearchQuery())
        XCTAssertEqual(Sidebar.page(for: photo, under: .collection("Dogs")), .collection("Dogs"))
        XCTAssertEqual(Sidebar.page(for: photo, under: nil), photo)
        XCTAssertEqual(Sidebar.page(for: .people, under: .collection("Dogs")), .people)
    }

    /// The marker is exactly behind the row of the page, in the closed and in the open sidebar.
    func testTheMarkerIsBehindTheRow() {
        let closed = SidebarLayout(height: 780, tabs: 4, open: false)
        XCTAssertEqual(closed.frame(of: .tab(0)), CGRect(x: 20, y: 281, width: 50, height: 50))
        XCTAssertEqual(closed.frame(of: .tab(3)), CGRect(x: 20, y: 281 + 3 * 56, width: 50, height: 50))
        XCTAssertEqual(closed.frame(of: .end(2)).maxY, 780 - 14)
        let open = SidebarLayout(height: 780, tabs: 4, open: true)
        XCTAssertEqual(open.frame(of: .tab(1)), CGRect(x: 12, y: 64 + 41, width: 208, height: 38))
        XCTAssertEqual(open.frame(of: .end(1)), CGRect(x: 12, y: 780 - 14 - 38 - 41, width: 208, height: 38))
        XCTAssertEqual(open.frame(of: .album(0)).minY, open.albumsTop + SidebarLayout.albumsTitle)
    }

    /// It goes with the scrolled albums, and shows only where they show.
    func testTheMarkerOfAnAlbumScrollsWithIt() {
        let layout = SidebarLayout(height: 780, tabs: 4, open: true)
        XCTAssertEqual(layout.frame(of: .album(5), scroll: 100).minY, layout.frame(of: .album(5)).minY - 100)
        XCTAssertEqual(layout.frame(of: .tab(1), scroll: 100), layout.frame(of: .tab(1)))
        let window = layout.window(of: .album(0))
        XCTAssertEqual(window.lowerBound, layout.frame(of: .album(0)).minY)
        XCTAssertLessThanOrEqual(window.upperBound, layout.endTop)
        XCTAssertEqual(layout.window(of: .end(1)), 0...780)
        // No room for the albums at all.
        let small = SidebarLayout(height: 540, tabs: 12, open: true).window(of: .album(0))
        XCTAssertEqual(small.lowerBound, small.upperBound)
    }

    private func tip(_ name: String, y: CGFloat = 10) -> SidebarTip { SidebarTip(words: .name(name), y: y) }

    /// The first word waits, so that the pointer can cross the icons without a label. With one out, the next comes at once.
    func testTheWordOfAnIconWaitsAndTheNextDoesNot() async throws {
        let shell = ShellState()
        shell.point(at: tip("Library"))
        XCTAssertNil(shell.tip)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(shell.tip)
        try await waitUntil("the first word") { shell.tip?.id == "Library" }
        // The pointer is on the next icon before it leaves the last one, or after it.
        shell.point(at: tip("People", y: 66))
        shell.leave(tip("Library"))
        XCTAssertEqual(shell.tip, tip("People", y: 66))
        shell.leave(tip("People", y: 66))
        shell.point(at: tip("Albums"))
        XCTAssertEqual(shell.tip?.id, "Albums")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(shell.tip?.id, "Albums", "the pointer is still there")
        shell.leave(tip("Albums"))
        XCTAssertNotNil(shell.tip)
        try await waitUntil("no word") { shell.tip == nil }
    }

    func testAPointerThatOnlyCrossesAnIconBringsNoWord() async throws {
        let shell = ShellState()
        shell.point(at: tip("Library"))
        shell.leave(tip("Library"))
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertNil(shell.tip)
        shell.point(at: tip("Library"))
        shell.hideTip()
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertNil(shell.tip)
    }

    private func waitUntil(_ what: String, _ isTrue: () -> Bool) async throws {
        for _ in 0..<200 where !isTrue() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(isTrue(), what)
    }

    func testCardName() {
        func card(_ volume: String, _ model: String = "DC-S5M2X") -> CardSummary {
            CardSummary(id: "c", volumeName: volume, cameraModel: model, cameraSerial: nil, newCount: 0, newBytes: 0, alreadyBackedUpCount: 0)
        }
        XCTAssertEqual(CardTexts.tab(card("LUMIX")), "LUMIX card")
        XCTAssertEqual(CardTexts.tab(card("NO NAME")), "LUMIX card")
        XCTAssertEqual(CardTexts.title(card("Untitled", "ILCE-7M4")), "ILCE-7M4 card")
        XCTAssertEqual(CardTexts.title(card("EOS_DIGITAL", "Canon EOS R6")), "EOS_DIGITAL Canon EOS R6 card")
        // A card with only videos can have no camera name.
        XCTAssertEqual(CardTexts.title(card("EOS_DIGITAL", "")), "EOS_DIGITAL card")
        XCTAssertEqual(CardTexts.tab(card("NO NAME", "")), "Camera card")
    }
}

/// The ring, the black disc of the moment, and the pale disc.
@MainActor
final class SafeCircleTests: XCTestCase {
    private func words(_ state: BackupWords.State, _ fraction: Double = 1) -> BackupWords {
        BackupWords(state: state, title: "", fraction: fraction)
    }

    func testEverythingIsSafeAtTheStart() {
        var circle = SafeCircle()
        circle.follow(words(.unknown, 0))
        XCTAssertEqual(circle.look, .ring)
        circle.follow(words(.safe))
        XCTAssertEqual(circle.look, .pale)
        XCTAssertFalse(circle.fades, "it is there at once")
    }

    func testTheBackupEndsWhileTheAppRuns() {
        var circle = SafeCircle()
        for state: BackupWords.State in [.uploading, .copying, .paused, .onePlace, .bringingBack, .attention] {
            circle.follow(words(state, 0.5))
            XCTAssertEqual(circle.look, .ring, "\(state)")
            circle.follow(words(.safe))
            XCTAssertEqual(circle.look, .black, "\(state)")
            circle.follow(words(.safe))
            XCTAssertEqual(circle.look, .black, "the same news again")
            circle.rest()
            XCTAssertEqual(circle.look, .pale)
            XCTAssertTrue(circle.fades)
            circle.follow(words(.safe))
            XCTAssertEqual(circle.look, .pale, "it stays")
        }
    }

    /// The helper starts again: nothing became safe by that.
    func testAnEngineThatIsAwayIsNoNews() {
        var circle = SafeCircle()
        circle.follow(words(.safe))
        circle.follow(words(.unknown, 0))
        XCTAssertEqual(circle.look, .ring)
        circle.follow(words(.safe))
        XCTAssertEqual(circle.look, .pale)
        // But an upload before it is not forgotten.
        circle.follow(words(.uploading, 0.5))
        circle.follow(words(.unknown, 0))
        circle.follow(words(.safe))
        XCTAssertEqual(circle.look, .black)
    }

    /// "408 of 410 backed up": two photos of a recovery wait for their files.
    func testPhotosThatWaitForTheirFileAreNotSafe() {
        var circle = SafeCircle()
        circle.follow(words(.safe, 408.0 / 410))
        XCTAssertEqual(circle.look, .ring)
    }

    func testNewWorkEndsTheMoment() async throws {
        let shell = ShellState()
        shell.followBackup(words(.uploading, 0.5))
        shell.followBackup(words(.safe))
        XCTAssertEqual(shell.circle.look, .black)
        shell.followBackup(words(.uploading, 0.5))
        XCTAssertEqual(shell.circle.look, .ring)
        shell.followBackup(words(.safe))
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertEqual(shell.circle.look, .black)
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertEqual(shell.circle.look, .pale)
    }
}

/// The time of a message, which its ring shows.
@MainActor
final class ToastTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private func after(_ seconds: Double) -> Date { start.addingTimeInterval(seconds) }

    func testTheClockRunsOut() {
        let clock = ToastClock(seconds: 8, now: start)
        XCTAssertEqual(clock.part(at: start), 1)
        XCTAssertEqual(clock.part(at: after(2)), 0.75, accuracy: 0.0001)
        XCTAssertEqual(clock.left(at: after(6)), 2, accuracy: 0.0001)
        XCTAssertEqual(clock.part(at: after(9)), 0)
        // The clock of the Mac was set back.
        XCTAssertEqual(clock.part(at: after(-60)), 1)
    }

    func testAStoppedClockStandsAndGoesOnFromThere() {
        var clock = ToastClock(seconds: 8, now: start)
        clock.stop(at: after(2))
        XCTAssertTrue(clock.stands)
        XCTAssertEqual(clock.part(at: after(2)), 0.75, accuracy: 0.0001)
        XCTAssertEqual(clock.part(at: after(500)), 0.75, accuracy: 0.0001)
        clock.stop(at: after(600))
        clock.goOn(at: after(1000))
        XCTAssertFalse(clock.stands)
        XCTAssertEqual(clock.left(at: after(1000)), 6, accuracy: 0.0001)
        clock.goOn(at: after(1003))
        XCTAssertEqual(clock.left(at: after(1004)), 2, accuracy: 0.0001, "it was running already")
    }

    func testAMessageWithAButtonStaysLonger() {
        let toasts = ToastCenter()
        toasts.show("Backed up")
        XCTAssertEqual(toasts.clock?.seconds, 4.2)
        toasts.show("2 photos deleted") {}
        XCTAssertEqual(toasts.clock?.seconds, 7)
        toasts.show("Saved", action: ToastCenter.Action(title: "Show in Finder") {})
        XCTAssertEqual(toasts.clock?.seconds, 7)
        toasts.dismiss()
        XCTAssertNil(toasts.clock)
    }

    /// The ring and the message have the same time, also after the pointer was on it.
    func testTheMessageGoesWhenItsTimeIsOverAndNotUnderThePointer() async throws {
        let toasts = ToastCenter()
        toasts.show("Backed up")
        try await Task.sleep(for: .seconds(3.8))
        toasts.hover(true)
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(toasts.current?.text, "Backed up")
        XCTAssertEqual(toasts.clock?.stands, true)
        toasts.hover(false)
        XCTAssertNotNil(toasts.current, "what was left is still left")
        try await Task.sleep(for: .seconds(0.7))
        XCTAssertNil(toasts.current)
        XCTAssertNil(toasts.clock)
    }

    /// A message under the pointer does not hold the next one.
    func testANewMessageHasItsOwnTime() {
        let toasts = ToastCenter()
        toasts.show("Backed up")
        toasts.hover(true)
        toasts.show("2 photos deleted") {}
        XCTAssertEqual(toasts.clock?.stands, false)
        toasts.undo()
        toasts.hover(false)
        XCTAssertNil(toasts.clock)
        XCTAssertNil(toasts.current)
    }
}

final class AlbumChoiceTests: XCTestCase {
    private func album(_ id: Int64, _ name: String) -> Album {
        Album(
            summary: CollectionSummary(id: id, name: name, count: 1, coverAssetIDs: [], firstDate: .distantPast, lastDate: .distantPast),
            coverHashes: [])
    }

    func testRows() {
        let albums = [album(1, "Sea trip"), album(2, "Dogs")]
        XCTAssertEqual(AlbumChoice.rows(albums, text: ""), albums.map(AlbumChoice.existing))
        XCTAssertEqual(AlbumChoice.rows(albums, text: "se"), [.existing(albums[0]), .new("se")])
        // The same name in another case is the same album.
        XCTAssertEqual(AlbumChoice.rows(albums, text: "dogs"), [.existing(albums[1])])
        XCTAssertEqual(AlbumChoice.rows(albums, text: "do", onlyNew: true), [.new("do")])
        // A new album with a name that exists: the row says so, and Return opens it.
        XCTAssertEqual(AlbumChoice.rows(albums, text: "DOGS", onlyNew: true), [.existing(albums[1])])
    }
}

/// What floats over the window.
@MainActor
final class WindowLayerTests: XCTestCase {
    private func views<T: NSView>(_ type: T.Type, in controller: MainWindowController) -> [T] {
        controller.window?.contentView?.subviews.compactMap { $0 as? T } ?? []
    }

    /// The list would stay over the search, and the hidden grid would get the keys: ⌫ would delete photos.
    func testTheSearchClosesTheAlbumList() async throws {
        let environment = AppEnvironment(engine: StubEngine())
        let controller = MainWindowController(environment: environment)
        environment.showsFirstRun = false
        try await Task.sleep(for: .milliseconds(100))
        environment.albumPrompt = AlbumPrompt(assetIDs: [1])
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(views(NSHostingView<AlbumList>.self, in: controller).count, 1)
        controller.focusSearch()
        XCTAssertNil(environment.albumPrompt)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(views(NSHostingView<AlbumList>.self, in: controller).count, 0)
        XCTAssertEqual(views(NSHostingView<SearchPanel>.self, in: controller).count, 1)
    }

    func testTheSearchWaitsForAnOpenPanel() async throws {
        let environment = AppEnvironment(engine: StubEngine())
        let controller = MainWindowController(environment: environment)
        environment.showsFirstRun = false
        try await Task.sleep(for: .milliseconds(100))
        let panel = NSView()
        panel.identifier = WindowPanels.identifier
        controller.window?.contentView?.addSubview(panel)
        let requests = environment.searchFocusRequest
        controller.focusSearch()
        XCTAssertEqual(environment.searchFocusRequest, requests)
        panel.removeFromSuperview()
        controller.focusSearch()
        XCTAssertEqual(environment.searchFocusRequest, requests + 1)
    }

    /// A message has the Undo of a delete: a banner must not cover it.
    func testAMessageIsAboveABanner() async throws {
        let environment = AppEnvironment(engine: UnavailableEngine(reason: "The engine did not start."))
        let controller = MainWindowController(environment: environment)
        environment.toasts.show("2 photos deleted") {}
        try await Task.sleep(for: .milliseconds(200))
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        let toast = try XCTUnwrap(views(NSHostingView<ToastView>.self, in: controller).first)
        let banner = try XCTUnwrap(views(NSHostingView<EngineFailureBanner>.self, in: controller).first)
        XCTAssertGreaterThan(toast.frame.height, 20)
        XCTAssertFalse(toast.frame.intersects(banner.frame), "\(toast.frame) \(banner.frame)")
    }

    private func page(in controller: MainWindowController) throws -> NSView {
        let content = try XCTUnwrap(controller.window?.contentView?.subviews.first)
        XCTAssertEqual(content.subviews.count, 1, "the old page is gone at once")
        return try XCTUnwrap(content.subviews.first)
    }

    /// The old page takes no click and no key from the moment of the change, and the new one is there: only its layer fades.
    func testAPageFadesInAndTheOldOneIsGoneAtOnce() async throws {
        let environment = AppEnvironment(engine: StubEngine())
        let controller = MainWindowController(environment: environment)
        environment.showsFirstRun = false
        try await Task.sleep(for: .milliseconds(200))
        let first = try page(in: controller)
        XCTAssertNil(first.layer?.animation(forKey: MainWindowController.fadeKey), "nothing fades when the app opens")
        func grid(in view: NSView) -> NSView? { view as? LibraryGridView ?? view.subviews.lazy.compactMap(grid).first }
        XCTAssertEqual(controller.window?.makeFirstResponder(try XCTUnwrap(grid(in: first))), true)

        environment.route = .people
        try await waitUntil { first.superview == nil }
        let people = try page(in: controller)
        let fade = try XCTUnwrap(people.layer?.animation(forKey: MainWindowController.fadeKey))
        XCTAssertEqual(fade.duration, Motion.appear.duration)
        XCTAssertEqual(people.layer?.opacity, 1)
        XCTAssertEqual(people.alphaValue, 1)
        XCTAssertEqual(controller.window?.firstResponder, controller.window, "the keys are not for the old photos")

        // The library fades in with its photos: before them there is nothing to see.
        environment.route = .library(SearchQuery())
        try await waitUntil { people.superview == nil }
        let library = try page(in: controller)
        try await waitUntil { library.layer?.animation(forKey: MainWindowController.fadeKey) != nil }
    }

    /// The label lies over the window, and must not take the clicks of the icons and the photos.
    func testTheWordOfAnIconTakesNoClick() async throws {
        let environment = AppEnvironment(engine: StubEngine())
        let controller = MainWindowController(environment: environment)
        environment.showsFirstRun = false
        environment.shell.sidebarOpen = false
        environment.shell.tip = SidebarTip(words: .name("People"), y: 400)
        try await Task.sleep(for: .milliseconds(400))
        let content = try XCTUnwrap(controller.window?.contentView)
        content.layoutSubtreeIfNeeded()
        let tips = try XCTUnwrap(views(NSHostingView<SidebarTipView>.self, in: controller).first)
        func hits(_ x: CGFloat, _ y: CGFloat) -> Bool {
            content.superview.flatMap { root in
                content.hitTest(root.convert(NSPoint(x: x, y: content.bounds.height - y), from: content))
            }?.isDescendant(of: tips) ?? false
        }
        for point in [(45.0, 400.0), (100, 400), (600, 400), (600, 30)] { XCTAssertFalse(hits(point.0, point.1), "\(point)") }
        // The words of the circle have a button, and a bridge to it.
        environment.shell.tip = SidebarTip(words: .backup, y: 400)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(hits(100, 400))
        XCTAssertTrue(hits(72, 400))
        XCTAssertFalse(hits(45, 400))
        XCTAssertFalse(hits(600, 400))
    }

    /// A problem can need two lines: the label grows with them, or its action is cut off.
    func testTheWordsOfTheCircleHaveRoomForTheirAction() {
        let environment = AppEnvironment(engine: StubEngine())
        func height(_ detail: String) -> CGFloat {
            let words = BackupWords(state: .attention, title: "27 of 54 backed up", detail: detail, fraction: 0.5, action: .tryAgain)
            return NSHostingView(rootView: CircleTip(environment: environment, words: words).fixedSize()).fittingSize.height
        }
        let line = height("The password is wrong.")
        XCTAssertGreaterThan(height("Cloud copy 2 refused the password. Check it in the settings, then try again."), line + 12)
    }

    private func waitUntil(_ isTrue: () -> Bool) async throws {
        for _ in 0..<200 where !isTrue() { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(isTrue())
    }

    /// The host of a message has its size: a button outside of it would take no click.
    func testAMessageHasRoomForItsButton() async throws {
        let environment = AppEnvironment(engine: StubEngine())
        let controller = MainWindowController(environment: environment)
        try await Task.sleep(for: .milliseconds(100))
        let toast = try XCTUnwrap(views(NSHostingView<ToastView>.self, in: controller).first)
        var widths: [CGFloat] = []
        for title in ["Show", "Show in Finder", "Show in Finder"] {
            environment.toasts.show("Saved in Prints", action: ToastCenter.Action(title: title) {})
            try await Task.sleep(for: .milliseconds(200))
            controller.window?.contentView?.layoutSubtreeIfNeeded()
            widths.append(toast.frame.width)
        }
        let words = NSAttributedString(string: " in Finder", attributes: [.font: NSFont.systemFont(ofSize: 13.5, weight: .semibold)])
        XCTAssertEqual(widths[1] - widths[0], words.size().width, accuracy: 4)
        XCTAssertEqual(widths[1], widths[2])
        XCTAssertEqual(toast.frame.height, ToastView.height)

        // The words of an error can be long: they stay inside the smallest window.
        environment.toasts.show(String(repeating: "The import could not start. ", count: 12), action: ToastCenter.Action(title: "Show in Finder") {})
        try await Task.sleep(for: .milliseconds(200))
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        XCTAssertLessThan(toast.frame.width, try XCTUnwrap(controller.window?.minSize.width) - 40)
        XCTAssertEqual(toast.frame.height, ToastView.height)
    }

    /// Edit → Undo works on every page, and only while the message is there.
    func testUndoIsInTheEditMenu() throws {
        let window = MainWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let toasts = ToastCenter()
        window.toasts = toasts
        let item = NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        func undo() { XCTAssertTrue(window.tryToPerform(Selector(("undo:")), with: nil)) }
        var undone = 0
        toasts.show("Backed up")
        XCTAssertFalse(window.validateMenuItem(item))
        toasts.show("Nora is hidden") { undone += 1 }
        XCTAssertTrue(window.validateMenuItem(item))
        undo()
        XCTAssertEqual(undone, 1)
        XCTAssertNil(toasts.current)
        XCTAssertFalse(window.validateMenuItem(item))

        // While the user types, ⌘Z is about the text.
        toasts.show("2 photos deleted") { undone += 1 }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 100, height: 22))
        window.contentView?.addSubview(field)
        window.makeFirstResponder(field)
        XCTAssertTrue(window.firstResponder is NSText)
        undo()
        XCTAssertEqual(undone, 1)
        window.makeFirstResponder(nil)
        undo()
        XCTAssertEqual(undone, 2)
    }
}

/// Every icon that the code names is in the asset catalog.
final class GlyphTests: XCTestCase {
    @MainActor
    func testEveryGlyphExists() {
        for glyph in Glyph.allCases { XCTAssertNotNil(glyph.nsImage, glyph.rawValue) }
    }
}
