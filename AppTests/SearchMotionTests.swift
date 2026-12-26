import AppKit
import RollCore
import RollEngine
import SwiftUI
import XCTest
@testable import Roll

/// The opening and the closing of the search, in a real window.
@MainActor
final class SearchPanelMotionTests: XCTestCase {
    private func wait(upTo seconds: Double = 5, for condition: () -> Bool) async throws {
        let end = Date.now.addingTimeInterval(seconds)
        while !condition(), Date.now < end { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// The end of the opening motion used to come while the panel was on its way back, and took it away.
    func testAnOldMotionDoesNotEndTheClosingOne() async throws {
        let environment = AppEnvironment(engine: StubEngine())
        let model = SearchModel(environment: environment)
        model.pillFrame = CGRect(x: 484, y: 14, width: 320, height: 36)
        model.open(reduceMotion: false)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1200, height: 780), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: SearchPanel(environment: environment, model: model))
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(150))
        model.close()
        let closed = Date.now
        try await wait { !model.isPresented }
        XCTAssertFalse(model.isPresented, "the closing motion ends")
        XCTAssertGreaterThan(Date.now.timeIntervalSince(closed), 0.2, "and it takes its own time")
    }

    /// A motion never delays an answer: while the panel closes, a click goes to the page and to the bar.
    func testTheClosingPanelLetsClicksThrough() async throws {
        let environment = AppEnvironment(engine: StubEngine())
        let controller = MainWindowController(environment: environment)
        environment.showsFirstRun = false
        let window = try XCTUnwrap(controller.window), content = try XCTUnwrap(window.contentView)
        // A window that is not on the screen gives no clicks to SwiftUI.
        window.orderBack(nil)
        defer { window.close() }
        func panel() -> NSHostingView<SearchPanel>? { content.subviews.lazy.compactMap { $0 as? NSHostingView<SearchPanel> }.first }
        try await wait { environment.searchFocusRequest == 0 && !content.subviews.isEmpty }
        controller.focusSearch()
        try await wait { panel() != nil }
        let host = try XCTUnwrap(panel()), model = host.rootView.model
        let middle = NSPoint(x: content.bounds.midX, y: content.bounds.midY)
        try await wait { content.hitTest(middle)?.isDescendant(of: host) == true }
        XCTAssertTrue(content.hitTest(middle)?.isDescendant(of: host) == true, "the open panel takes them")

        model.close()
        XCTAssertTrue(model.isPresented)
        XCTAssertFalse(content.hitTest(middle)?.isDescendant(of: host) == true)

        // The bar is not drawn in this moment, but a click on its place opens the search again.
        let bar = try XCTUnwrap(model.pillFrame).offsetBy(dx: environment.shell.sidebarWidth, dy: 0)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: bar.midX, y: content.bounds.height - bar.midY), modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                clickCount: 1, pressure: 1)))
        }
        try await wait(upTo: 1) { model.isOpen }
        XCTAssertTrue(model.isOpen)
    }
}

/// The bar and the traffic lights are on one line.
@MainActor
final class MiddleLineTests: XCTestCase {
    /// The middle of the drawn part of a view, from the top of it.
    private func drawnMiddle(of view: NSView) throws -> CGFloat {
        let picture = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: picture)
        let rows = (0..<picture.pixelsHigh).filter { y in
            (0..<picture.pixelsWide).contains { x in (picture.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 }
        }
        let first = try XCTUnwrap(rows.first), last = try XCTUnwrap(rows.last)
        return CGFloat(first + last + 1) / 2 * view.bounds.height / CGFloat(picture.pixelsHigh)
    }

    func testTheBarIsOnTheLineOfTheTrafficLights() async throws {
        let environment = AppEnvironment(engine: StubEngine())
        let controller = MainWindowController(environment: environment)
        environment.showsFirstRun = false
        let window = try XCTUnwrap(controller.window), content = try XCTUnwrap(window.contentView)
        defer { window.close() }
        content.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        let bar = try XCTUnwrap(content.subviews.lazy.compactMap { $0 as? NSHostingView<TopBar> }.first)
        let pill = try XCTUnwrap(bar.rootView.search.pillFrame)
        XCTAssertEqual(pill.height, 36)
        XCTAssertEqual(pill.width, 320)
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            let button = try XCTUnwrap(window.standardWindowButton(type))
            let place = button.convert(button.bounds, to: nil)
            let light = window.frame.height - place.maxY + (try drawnMiddle(of: button))
            XCTAssertEqual(light, pill.midY, accuracy: 0.25, "\(type.rawValue)")
        }
    }
}
