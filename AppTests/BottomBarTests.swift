import AppKit
import RollEngine
import SwiftUI
import XCTest

@testable import Roll

/// The bar of the chosen photos at the bottom of the window.
@MainActor
final class BottomBarTests: XCTestCase {
    private struct Shown {
        var environment: AppEnvironment
        var controller: MainWindowController
        var root: NSView { controller.window!.contentView! }
        @MainActor var bar: BottomBarHost { root.subviews.lazy.compactMap { $0 as? BottomBarHost }.first! }
        @MainActor var toast: NSView { root.subviews.lazy.compactMap { $0 as? NSHostingView<ToastView> }.first! }
    }

    private func show(engine: any RollEngineAPI = StubEngine(), width: CGFloat = 1200) async throws -> Shown {
        let environment = AppEnvironment(engine: engine)
        environment.shell.sidebarOpen = false
        let shown = Shown(environment: environment, controller: MainWindowController(environment: environment))
        environment.showsFirstRun = false
        shown.controller.window?.setContentSize(NSSize(width: width, height: 800))
        try await Task.sleep(for: .milliseconds(100))
        return shown
    }

    private func bar(_ count: Int = 3) -> AnyView {
        AnyView(SelectionBar(count: count) {} actions: {
            LibrarySelectionActions(
                isAlbum: true, areFavourites: false, hasPhotos: true, isExporting: { false }, addToAlbum: {}, removeFromAlbum: {},
                favourite: {}, export: {}, delete: {})
        })
    }

    private func settle(_ shown: Shown) async throws {
        try await Task.sleep(for: .milliseconds(200))
        shown.root.layoutSubtreeIfNeeded()
    }

    func testItFloatsAtTheBottomInTheMiddleAndTheTopBarStays() async throws {
        let shown = try await show()
        XCTAssertTrue(shown.bar.isHidden)
        shown.environment.shell.bottomBar = bar()
        try await settle(shown)
        XCTAssertFalse(shown.bar.isHidden)
        XCTAssertEqual(shown.bar.frame.minY, BottomBar.fromBottom, accuracy: 0.5)
        XCTAssertEqual(shown.bar.frame.height, BottomBar.height, accuracy: 0.5)
        XCTAssertEqual(shown.bar.frame.midX, shown.root.bounds.midX, accuracy: 1)
    }

    func testAMessageIsAboveTheBar() async throws {
        let shown = try await show()
        shown.environment.toasts.show("2 photos added to Favourites") {}
        try await settle(shown)
        XCTAssertEqual(shown.toast.frame.minY, 22, accuracy: 0.5)
        shown.environment.shell.bottomBar = bar()
        try await settle(shown)
        XCTAssertEqual(shown.toast.frame.minY, shown.bar.frame.maxY + BottomBar.gap, accuracy: 0.5)
        shown.environment.shell.bottomBar = nil
        try await settle(shown)
        XCTAssertEqual(shown.toast.frame.minY, 22, accuracy: 0.5)
    }

    func testTheBarIsAboveABanner() async throws {
        let shown = try await show(engine: UnavailableEngine(reason: "The engine did not start."))
        shown.environment.shell.bottomBar = bar()
        shown.environment.toasts.show("2 photos added to Favourites") {}
        try await settle(shown)
        let banner = try XCTUnwrap(shown.root.subviews.lazy.compactMap { $0 as? NSHostingView<EngineFailureBanner> }.first)
        XCTAssertGreaterThanOrEqual(shown.bar.frame.minY, banner.frame.maxY)
        XCTAssertGreaterThanOrEqual(shown.toast.frame.minY, shown.bar.frame.maxY)
    }

    /// The smallest window with an open sidebar.
    func testItStaysOverThePage() async throws {
        let shown = try await show(width: 720)
        shown.environment.shell.sidebarOpen = true
        shown.environment.shell.bottomBar = bar(1240)
        try await Task.sleep(for: .milliseconds(500))
        shown.root.layoutSubtreeIfNeeded()
        XCTAssertGreaterThanOrEqual(shown.bar.frame.minX, Theme.sidebarOpen)
        XCTAssertLessThanOrEqual(shown.bar.frame.maxX, shown.root.bounds.maxX)
        let room = shown.root.bounds.width - Theme.sidebarOpen - 24
        XCTAssertEqual(
            shown.bar.frame.width, min(room, shown.bar.intrinsicContentSize.width), accuracy: 1, "it moves before it gets narrow")
        shown.environment.shell.sidebarOpen = false
    }

    /// It takes no clicks from the moment that it leaves, and it is gone at the end. When it comes back in between, it stays.
    func testItLeaves() async throws {
        let shown = try await show()
        shown.environment.shell.bottomBar = bar()
        try await settle(shown)
        let middle = NSPoint(x: shown.bar.frame.midX, y: shown.bar.frame.midY)
        XCTAssertTrue(shown.root.hitTest(middle)?.isDescendant(of: shown.bar) == true)
        shown.environment.shell.bottomBar = nil
        try await settle(shown)
        XCTAssertFalse(shown.root.hitTest(middle)?.isDescendant(of: shown.bar) == true)
        shown.environment.shell.bottomBar = bar(4)
        try await Task.sleep(for: .seconds(1))
        XCTAssertFalse(shown.bar.isHidden)
        shown.environment.shell.bottomBar = nil
        for _ in 0..<300 where !shown.bar.isHidden { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(shown.bar.isHidden)
    }
}
