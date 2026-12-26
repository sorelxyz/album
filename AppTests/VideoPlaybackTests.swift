import Foundation
import QuartzCore
import XCTest
@testable import Roll

/// The state machine of the video player: poster → loading → playing → paused → failed, with a fake player.
@MainActor
final class VideoPlaybackTests: XCTestCase {
    /// A player that records its calls; the test sends its events.
    private final class FakePlayer: VideoPlayer {
        let layer = CALayer()
        var duration = 10.0
        var isMuted = false
        var onEvent: ((VideoPlayerEvent) -> Void)?
        var calls: [String] = []
        var isReleased: Bool { calls.contains("release") }

        func play() { calls.append("play") }
        func pause() { calls.append("pause") }
        func seek(to seconds: Double, exact: Bool) { calls.append("seek \(seconds)\(exact ? " exact" : "")") }
        func release() { calls.append("release") }
    }

    /// Opens fake players; `gate` holds the open back until the test lets it go.
    @MainActor
    private final class Opener {
        var players: [FakePlayer] = []
        var urls: [URL] = []
        var failure: VideoProblem?
        var isHeld = false

        func open(_ url: URL) async throws -> any VideoPlayer {
            urls.append(url)
            while isHeld { await Task.yield() }
            if let failure { throw failure }
            let player = FakePlayer()
            players.append(player)
            return player
        }
    }

    private let opener = Opener()
    private lazy var playback = VideoPlayback(open: { [opener] url, _ in try await opener.open(url) })

    override func setUp() async throws {
        VideoPlayback.isMutedInThisSession = false
    }

    private func item(_ id: String, origin: VideoItem.Origin = .library, failure: (any Error)? = nil) -> VideoItem {
        VideoItem(id: id, origin: origin) {
            if let failure { throw failure }
            return URL(filePath: "/videos/\(id).mov")
        }
    }

    private func wait(
        _ what: String, file: StaticString = #filePath, line: UInt = #line, until done: () -> Bool
    ) async {
        for _ in 0..<2000 {
            if done() { return }
            await Task.yield()
        }
        XCTFail("timed out: \(what)", file: file, line: line)
    }

    /// Plays `id` up to the first frame.
    private func play(_ id: String = "a") async throws -> FakePlayer {
        playback.show(item(id))
        playback.toggle()
        await wait("open") { playback.player != nil }
        let player = try XCTUnwrap(opener.players.last)
        player.onEvent?(.ready)
        return player
    }

    // MARK: Play and pause

    func testThePosterStaysUntilTheFirstFrameIsReady() async throws {
        playback.show(item("a"))
        XCTAssertEqual(playback.phase, .poster)
        XCTAssertFalse(playback.showsVideo)

        playback.toggle()
        XCTAssertEqual(playback.phase, .gettingFile)
        await wait("open") { playback.player != nil }
        XCTAssertEqual(playback.phase, .opening)
        XCTAssertFalse(playback.showsVideo, "the poster stays: no frame yet")
        let player = try XCTUnwrap(opener.players.first)
        XCTAssertFalse(player.calls.contains("play"), "no sound before the picture")

        player.onEvent?(.ready)
        XCTAssertEqual(playback.phase, .playing)
        XCTAssertTrue(playback.showsVideo)
        XCTAssertEqual(player.calls, ["play"])
        XCTAssertEqual(playback.duration, 10)
    }

    func testToggleAgainPausesAndResumes() async throws {
        let player = try await play()
        playback.toggle()
        XCTAssertEqual(playback.phase, .paused)
        XCTAssertTrue(playback.showsVideo, "a paused video keeps its frame")
        playback.toggle()
        XCTAssertEqual(playback.phase, .playing)
        XCTAssertEqual(player.calls, ["play", "pause", "play"])
        XCTAssertEqual(opener.urls.count, 1, "the file is opened once")
    }

    func testAVideoThatEndedPlaysFromTheStart() async throws {
        let player = try await play()
        player.onEvent?(.time(9.9))
        player.onEvent?(.ended)
        XCTAssertEqual(playback.phase, .paused)
        XCTAssertEqual(playback.time, 10)
        playback.toggle()
        XCTAssertEqual(playback.phase, .playing)
        XCTAssertEqual(playback.time, 0)
        XCTAssertEqual(player.calls.suffix(2), ["seek 0.0 exact", "play"])
    }

    func testToggleWithoutAVideoDoesNothing() {
        XCTAssertFalse(playback.toggle(), "a photo keeps its key")
        XCTAssertEqual(playback.phase, .poster)
        playback.show(item("a"))
        XCTAssertTrue(playback.toggle())
    }

    // MARK: Stop and release

    func testMovingToAnotherItemStopsAndReleases() async throws {
        let player = try await play("a")
        playback.show(item("b"))
        XCTAssertTrue(player.isReleased)
        XCTAssertNil(player.onEvent)
        XCTAssertNil(playback.player)
        XCTAssertEqual(playback.phase, .poster)
        XCTAssertFalse(playback.showsVideo)
        XCTAssertEqual(playback.time, 0)
        XCTAssertEqual(playback.item?.id, "b")
    }

    func testShowingTheSameItemAgainKeepsPlaying() async throws {
        let player = try await play("a")
        playback.show(item("a"))
        XCTAssertEqual(playback.phase, .playing)
        XCTAssertFalse(player.isReleased)
    }

    func testStopReleases() async throws {
        let player = try await play()
        playback.stop()
        XCTAssertTrue(player.isReleased)
        XCTAssertEqual(playback.phase, .poster)
        XCTAssertNotNil(playback.item, "the item can be played again")
    }

    func testAPlayerThatOpensAfterAStopIsReleased() async throws {
        opener.isHeld = true
        playback.show(item("a"))
        playback.toggle()
        await wait("opening") { playback.phase == .opening }
        playback.stop()
        opener.isHeld = false
        await wait("late player") { opener.players.first?.isReleased == true }
        XCTAssertNil(playback.player)
        XCTAssertEqual(playback.phase, .poster)
    }

    func testToggleWhileLoadingGoesBackToThePoster() async {
        opener.isHeld = true
        playback.show(item("a"))
        playback.toggle()
        playback.toggle()
        XCTAssertEqual(playback.phase, .poster)
        opener.isHeld = false
    }

    func testAReleasedPlaybackReleasesItsPlayer() async throws {
        let opener = opener
        var other: VideoPlayback? = VideoPlayback(open: { url, _ in try await opener.open(url) })
        other?.show(item("a"))
        other?.toggle()
        await wait("open") { other?.player != nil }
        other = nil
        await wait("release") { opener.players.last?.isReleased == true }
    }

    // MARK: Failures

    func testAProblemOfTheOpenIsShownAndCanBeTriedAgain() async throws {
        opener.failure = .cardMissing
        playback.show(item("a", origin: .card))
        playback.toggle()
        await wait("failed") { playback.phase == .failed(.cardMissing) }
        XCTAssertNil(playback.player)
        opener.failure = nil
        playback.toggle()
        await wait("open") { playback.player != nil }
        XCTAssertEqual(playback.phase, .opening)
    }

    func testAnOriginalThatIsNotAvailableShowsTheEnginesReason() async {
        struct Offline: LocalizedError { var errorDescription: String? { "No network." } }
        playback.show(item("a", failure: Offline()))
        playback.toggle()
        await wait("failed") { playback.phase == .failed(.originalUnavailable("No network.")) }
        XCTAssertTrue(opener.urls.isEmpty)
    }

    func testAFailureWhilePlayingReleasesTheFile() async throws {
        let player = try await play()
        player.onEvent?(.failed(.unreadable(.card)))
        XCTAssertEqual(playback.phase, .failed(.unreadable(.card)))
        XCTAssertTrue(player.isReleased)
        XCTAssertFalse(playback.showsVideo, "the poster is back")
    }

    // MARK: Volumes

    func testAnEjectOfTheCardStopsTheVideoFirst() async throws {
        let player = try await play()
        playback.volumeWillUnmount(URL(filePath: "/other"))
        XCTAssertEqual(playback.phase, .playing)
        playback.volumeWillUnmount(URL(filePath: "/videos"))
        XCTAssertTrue(player.isReleased)
        XCTAssertEqual(playback.phase, .poster)
    }

    func testAPulledCardIsSaid() async throws {
        playback.show(item("a", origin: .card))
        playback.toggle()
        await wait("open") { playback.player != nil }
        opener.players.last?.onEvent?(.ready)
        playback.volumeDidUnmount(URL(filePath: "/vid"))
        XCTAssertEqual(playback.phase, .playing, "another volume whose name starts the same")
        playback.volumeDidUnmount(URL(filePath: "/videos"))
        XCTAssertEqual(playback.phase, .failed(.cardMissing))
        XCTAssertEqual(opener.players.last?.isReleased, true)
    }

    // MARK: Scrub and mute

    func testScrubbingHoldsThePlayerAndGoesOnAfter() async throws {
        let player = try await play()
        playback.scrub(to: 4)
        XCTAssertEqual(playback.time, 4)
        player.onEvent?(.time(1))
        XCTAssertEqual(playback.time, 4, "the knob stays under the pointer")
        playback.scrub(to: 5)
        playback.endScrub()
        XCTAssertEqual(playback.phase, .playing)
        XCTAssertEqual(player.calls, ["play", "pause", "seek 4.0", "seek 5.0", "seek 5.0 exact", "play"])
        player.onEvent?(.time(5.1))
        XCTAssertEqual(playback.time, 5.1)
    }

    func testScrubbingAPausedVideoKeepsItPaused() async throws {
        let player = try await play()
        playback.toggle()
        playback.scrub(to: 25)
        XCTAssertEqual(playback.time, 10, "not past the end")
        playback.endScrub()
        XCTAssertEqual(playback.phase, .paused)
        XCTAssertEqual(player.calls.last, "seek 10.0 exact")
    }

    func testScrubbingToTheEndPauses() async throws {
        _ = try await play()
        playback.scrub(to: 10)
        playback.endScrub()
        XCTAssertEqual(playback.phase, .paused)
    }

    func testMuteStaysForTheNextVideo() async throws {
        let first = try await play("a")
        XCTAssertFalse(first.isMuted, "videos play with sound")
        playback.toggleMute()
        XCTAssertTrue(first.isMuted)
        XCTAssertTrue(playback.isMuted)
        let second = try await play("b")
        XCTAssertTrue(second.isMuted)
    }

    // MARK: Texts

    func testEveryProblemSaysWhatToDoInPlainWords() {
        let url = URL(filePath: "/videos/a.mov")
        let problems: [VideoProblem] = [
            .cardMissing, .cardFileMissing, .notAllowed(.card), .notAllowed(.library), .originalMissing, .originalUnavailable("No network."),
            .notPlayable(url), .unreadable(.card), .unreadable(.library),
        ]
        for problem in problems {
            let text = VideoTexts.message(problem)
            XCTAssertTrue(text.hasSuffix("."), text)
            XCTAssertFalse(text.contains("!"), text)
            XCTAssertFalse(text.contains("AVFoundation"), text)
        }
        XCTAssertEqual(
            VideoTexts.message(.cardMissing), "The card is not connected, so put it back in the Mac and try again.")
        XCTAssertTrue(VideoTexts.message(.notAllowed(.card)).contains("Removable Volumes"))
    }

    func testTimes() {
        XCTAssertEqual(VideoTexts.elapsed(0, of: 29.6), "0:00")
        XCTAssertEqual(VideoTexts.elapsed(2.9, of: 29.6), "0:02")
        XCTAssertEqual(VideoTexts.elapsed(29.6, of: 29.6), "0:30", "the end shows the total")
    }
}
