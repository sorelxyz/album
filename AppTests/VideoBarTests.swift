import XCTest
@testable import Roll

final class VideoBarTests: XCTestCase {
    func testTheBarShowsUnderThePointerOnly() {
        var bar = VideoBarVisibility()
        XCTAssertFalse(bar.isVisible(isPlaying: true))
        XCTAssertFalse(bar.isVisible(isPlaying: false))
        bar.pointerMoved()
        XCTAssertTrue(bar.isVisible(isPlaying: true))
        bar.pointerLeft()
        XCTAssertFalse(bar.isVisible(isPlaying: true))
        XCTAssertFalse(bar.isVisible(isPlaying: false))
    }

    func testAPointerAtRestHidesTheBarWhileTheVideoPlays() {
        var bar = VideoBarVisibility()
        bar.pointerMoved()
        bar.pointerRests()
        XCTAssertFalse(bar.isVisible(isPlaying: true))
        XCTAssertTrue(bar.isVisible(isPlaying: false), "a paused video keeps it")
        let moves = bar.moves
        bar.pointerMoved()
        XCTAssertTrue(bar.isVisible(isPlaying: true))
        XCTAssertNotEqual(bar.moves, moves, "the wait starts again")
    }

    func testAHeldScrubberAndVoiceOverKeepTheBar() {
        var bar = VideoBarVisibility()
        bar.pointerMoved()
        bar.isHeld = true
        bar.pointerRests()
        bar.pointerLeft()
        XCTAssertTrue(bar.isVisible(isPlaying: true))
        bar.isHeld = false
        XCTAssertFalse(bar.isVisible(isPlaying: true))
        XCTAssertTrue(bar.isVisible(isPlaying: true, always: true))
    }
}
