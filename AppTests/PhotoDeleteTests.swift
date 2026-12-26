import AppKit
import QuartzCore
import RollCore
import XCTest

@testable import Roll

/// The photo that takes the place of a deleted one, and where both are on their way.
@MainActor
final class PhotoOrderTests: XCTestCase {
    func testTheNextOneComesAndAtTheEndTheOneBefore() {
        XCTAssertEqual(PhotoOrder.after(2, in: [1, 2, 3])?.id, 3)
        XCTAssertEqual(PhotoOrder.after(2, in: [1, 2, 3])?.isLater, true)
        XCTAssertEqual(PhotoOrder.after(3, in: [1, 2, 3])?.id, 2)
        XCTAssertEqual(PhotoOrder.after(3, in: [1, 2, 3])?.isLater, false)
        XCTAssertNil(PhotoOrder.after(1, in: [1]))
        XCTAssertNil(PhotoOrder.after(9, in: [1, 2]), "a list that was read again without it")
    }

    func testAPhotoGetsSmallerAroundItsMiddle() {
        let size = CGSize(width: 400, height: 200)
        for anchor in [CGPoint.zero, CGPoint(x: 0.5, y: 0.5)] {
            let place = PhotoSwap.Side.small.transform(in: size, anchor: anchor)
            let middle = CGPoint(x: size.width * (0.5 - anchor.x), y: size.height * (0.5 - anchor.y))
            let moved = middle.applying(CATransform3DGetAffineTransform(place))
            XCTAssertEqual(moved.x, middle.x, accuracy: 0.01)
            XCTAssertEqual(moved.y, middle.y, accuracy: 0.01)
            XCTAssertEqual(place.m11, PhotoSwap.Side.smallest, accuracy: 0.001)
        }
        XCTAssertGreaterThan(PhotoSwap.Side.right.transform(in: size, anchor: .zero).m41, 0)
        XCTAssertLessThan(PhotoSwap.Side.left.transform(in: size, anchor: .zero).m41, 0)
    }
}

/// ⌫ on the photo page, and the Undo of its message.
@MainActor
final class PhotoDeleteTests: PhotoWindowTestCase {
    private var calls: [String] { engine.state.withLock { $0.libraryCalls } }

    private func shows(_ item: Int) async throws {
        try await waitUntil("photo \(item)") {
            self.page?.state.assetID == self.ids[item] && self.page?.shownPicture != nil && self.page?.swap.leaving == nil
                && self.page?.imageView.alphaValue == 1
        }
    }

    func testTheNextPhotoComesAndUndoBringsTheDeletedOneBack() async throws {
        let page = try await open(4), all = page.ids
        XCTAssertTrue(page.handle(.delete))
        XCTAssertTrue(page.handle(.delete), "the same photo is not deleted twice")
        XCTAssertNil(controller.window?.attachedSheet, "no question: the message has Undo")
        try await waitUntil("the photo that goes") { page.swap.leaving != nil }
        XCTAssertEqual(environment.toasts.current?.text, "1 photo deleted")
        XCTAssertNotNil(environment.toasts.current?.undo)
        try await shows(5)
        XCTAssertEqual(calls, ["delete \(ids[4])"])
        XCTAssertFalse(page.ids.contains(ids[4]))

        XCTAssertTrue(environment.toasts.undo())
        try await waitUntil("the next one goes") { page.swap.leaving != nil }
        try await shows(4)
        XCTAssertEqual(calls, ["delete \(ids[4])", "restore \(ids[4])"])
        XCTAssertEqual(page.ids, all, "in its old place")
        // It can go again.
        XCTAssertTrue(page.handle(.delete))
        try await shows(5)
        XCTAssertEqual(calls.last, "delete \(ids[4])")
        XCTAssertEqual(calls.count, 3)
    }

    func testAfterTheLastPhotoTheOneBeforeComes() async throws {
        let page = try await open(4)
        environment.openPhoto(ids[60], context: SearchQuery())
        try await shows(60)
        XCTAssertTrue(page.handle(.delete))
        try await shows(59)
        XCTAssertEqual(calls, ["delete \(ids[60])"])
    }

    /// Undo while the photo still goes: it turns around.
    func testUndoAtOnce() async throws {
        let page = try await open(4)
        XCTAssertTrue(page.handle(.delete))
        try await waitUntil("the message") { self.environment.toasts.current?.undo != nil }
        XCTAssertTrue(environment.toasts.undo())
        try await waitUntil("Undo") { self.calls.count == 2 }
        try await shows(4)
        XCTAssertEqual(page.ids.count, 61)
    }

    /// The page is closed: Undo brings the photo back and opens nothing.
    func testUndoOnTheGridOnlyRestores() async throws {
        let page = try await open(4)
        XCTAssertTrue(page.handle(.delete))
        try await shows(5)
        environment.closePhoto()
        try await waitUntil("the grid") { self.page == nil }
        XCTAssertTrue(environment.toasts.undo())
        try await waitUntil("Undo") { self.calls == ["delete \(self.ids[4])", "restore \(self.ids[4])"] }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(self.page)
    }

    /// Esc while the next photo comes.
    func testThePageCanCloseInTheMiddle() async throws {
        let page = try await open(4)
        XCTAssertTrue(page.handle(.delete))
        try await waitUntil("the photo that goes") { page.swap.leaving != nil }
        XCTAssertTrue(page.handle(.escape))
        try await waitUntil("the way out") { page.isLeaving }
        XCTAssertNil(page.swap.leaving)
        try await waitUntil("the grid") { self.page == nil }
        XCTAssertNil(library.away)
    }

    // MARK: Races

    /// The engine tells of the delete before it answers, so the page can have read its list again without the photo.
    func testTheNextPhotoComesWhenTheListIsReadAgainFirst() async throws {
        let page = try await open(4), all = page.ids
        let (gate, goOn) = AsyncStream<Void>.makeStream()
        engine.state.withLock { $0.onDelete = { for await _ in gate { return } } }
        XCTAssertTrue(page.handle(.delete))
        try await waitUntil("the engine") { !self.calls.isEmpty }
        try markDeleted(4)
        environment.thumbnailsChanged(contentHash: "")
        try await waitUntil("the new list") { !page.ids.contains(self.ids[4]) }
        goOn.yield()
        try await shows(5)
        XCTAssertTrue(environment.toasts.undo())
        try await shows(4)
        XCTAssertEqual(page.ids, all, "in its old place")
    }

    func testDeleteBeforeTheListIsRead() async throws {
        let page = try await open(4)
        page.show(assetID: ids[4], context: SearchQuery(tokens: [.kind(.photo)]))
        page.ids = []
        XCTAssertTrue(page.handle(.delete))
        try await shows(5)
        XCTAssertEqual(calls, ["delete \(ids[4])"])
    }

    /// The user steps on before the next photo is read.
    func testAQuickStepDoesNotWaitForThePhotoBetween() async throws {
        let page = try await open(4)
        try removePicture(5)
        page.swap.longest = .seconds(60)
        XCTAssertTrue(page.handle(.delete))
        try await waitUntil("the next photo") { page.state.assetID == self.ids[5] }
        XCTAssertTrue(page.handle(.right))
        try await shows(6)
    }

    /// The copy of the opening goes, and the photo that was deleted must not show in its place.
    func testDeleteDuringTheOpening() async throws {
        try removePicture(5)
        environment.openPhoto(ids[4], context: SearchQuery())
        try await waitUntil("the photo on its way") {
            self.flight != nil && self.page?.shownPicture != nil && self.page?.ids.count == 61
        }
        let page = try XCTUnwrap(page)
        page.swap.longest = .seconds(60)
        XCTAssertTrue(page.handle(.delete))
        try await waitUntil("the end of the copy") { self.flight == nil && page.state.assetID == self.ids[5] }
        XCTAssertEqual(page.imageView.alphaValue, 0)
        XCTAssertTrue(page.handle(.right))
        try await shows(6)
    }
}
