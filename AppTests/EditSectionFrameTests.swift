import AppKit
import RollCore
import SwiftUI
import XCTest
@testable import Roll

/// The air around the headlines of the edit panel, and the headline that stays at the top.
@MainActor
final class EditSectionFrameTests: XCTestCase {
    func testTheAir() {
        XCTAssertEqual(EditSectionPlace.under, 24)
        XCTAssertEqual(EditSectionPlace.after, 48)
    }

    func testTheHeadlineStaysAtTheTopUntilTheNextOnePushesItOut() {
        func offset(_ top: CGFloat) -> CGFloat { EditSectionPlace.offset(top: top, section: 400) }
        XCTAssertEqual(offset(300), 0, "it is where it belongs")
        XCTAssertEqual(offset(10), 0)
        XCTAssertEqual(offset(0), 10)
        XCTAssertEqual(offset(-200), 210, "10 pt under the top")
        // The next headline is 400 pt further down. Its ground, 10 pt over it, never covers this one.
        for top in stride(from: CGFloat(0), through: -400, by: -10) {
            let bottom = top + offset(top) + EditSectionPlace.headline + EditSectionPlace.air
            XCTAssertLessThanOrEqual(bottom, top + 400 - EditSectionPlace.air)
        }
        XCTAssertEqual(EditSectionPlace.offset(top: -50, section: 0), 0, "before it was measured")
    }

    /// In the real list: with the headline over a row, the click is for the headline.
    func testARowUnderTheHeadlineTakesNoClick() async throws {
        let model = EditPanelModel(assetID: 7, service: EditPanelModelTests.FakeEdits(), defaults: nil)
        await model.load()
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 304, height: 500), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderBack(nil)
        let host = NSHostingView(rootView: EditPanel(model: model, source: .ready(EditPreviewRenderer.Info(
            isRAW: false, size: CGSize(width: 600, height: 400), supportsLensCorrection: false, supportsEnhanced: false))))
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }
        try await Task.sleep(for: .milliseconds(150))
        func first<View: NSView>(_ type: View.Type, in view: NSView) -> View? {
            view as? View ?? view.subviews.lazy.compactMap { first(type, in: $0) }.first
        }
        func all(_ view: NSView) -> [EditNumberView] { (view as? EditNumberView).map { [$0] } ?? view.subviews.flatMap(all) }
        let list = try XCTUnwrap(first(NSScrollView.self, in: host))
        let numbers = all(host).sorted { $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY }
        /// The fifth is Contrast: three of the crop and Exposure are before it.
        let contrast = numbers[4]
        XCTAssertEqual(contrast.row.name, "Contrast, number")
        func click(topOf number: NSView, at distance: CGFloat) async throws {
            let top = list.contentView.bounds.minY + host.bounds.height - number.convert(number.bounds, to: nil).midY
            list.contentView.scroll(to: CGPoint(x: 0, y: top - distance))
            list.reflectScrolledClipView(list.contentView)
            try await Task.sleep(for: .milliseconds(80))
            let place = number.convert(CGPoint(x: number.bounds.midX, y: number.bounds.midY), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                    with: type, location: place, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        try await click(topOf: contrast, at: 20)
        XCTAssertFalse(window.firstResponder is NSText, "\"Light\" is there")
        try await click(topOf: contrast, at: 120)
        XCTAssertTrue(window.firstResponder is NSText)
    }
}
