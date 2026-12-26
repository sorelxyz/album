import AVFoundation
import Foundation
import RollIngest
import XCTest
@testable import Roll

/// The real player with real files: it plays, turns the picture, says why it cannot play, and closes the file.
@MainActor
final class AVVideoPlayerTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        VideoPlayback.isMutedInThisSession = true
        folder = FileManager.default.temporaryDirectory.appending(path: "roll-video-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        VideoPlayback.isMutedInThisSession = false
        try? FileManager.default.removeItem(at: folder)
    }

    private func item(_ url: URL, origin: VideoItem.Origin = .library) -> VideoItem {
        VideoItem(id: url.path, origin: origin) { url }
    }

    private func wait(
        _ what: String, seconds: Double = 10, file: StaticString = #filePath, line: UInt = #line, until done: () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while !done() {
            guard ContinuousClock.now < deadline else { return XCTFail("timed out: \(what)", file: file, line: line) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: Playing

    func testAClipPlaysToTheEndAndAgain() async throws {
        let clip = folder.appending(path: "clip.mov")
        try await TestClip.make(at: clip)
        let playback = VideoPlayback()
        playback.show(item(clip))
        playback.toggle()
        try await wait("playing") { playback.phase == .playing }
        XCTAssertTrue(playback.showsVideo)
        XCTAssertEqual(playback.duration, 1, accuracy: 0.05)
        try await wait("time") { playback.time > 0.2 }
        try await wait("end") { playback.phase == .paused }
        XCTAssertEqual(playback.time, playback.duration)
        playback.toggle()
        XCTAssertEqual(playback.phase, .playing)
        try await wait("end again") { playback.phase == .paused }
        playback.stop()
    }

    func testAScrubShowsTheFrameUnderTheKnob() async throws {
        let clip = folder.appending(path: "clip.mov")
        try await TestClip.make(at: clip, seconds: 3)
        let playback = VideoPlayback()
        playback.show(item(clip))
        playback.toggle()
        try await wait("playing") { playback.phase == .playing }
        playback.toggle()
        for step in 1...20 { playback.scrub(to: Double(step) / 10) }
        playback.endScrub()
        let layer = try XCTUnwrap(playback.player?.layer as? AVPlayerLayer)
        try await wait("seek") { abs((layer.player?.currentTime().seconds ?? 0) - 2) < 0.001 }
        XCTAssertEqual(playback.phase, .paused)
        playback.stop()
    }

    /// A clip from a camera held upright: the stored frames are landscape, with a turn of 90°.
    func testARotatedClipShowsTheRightWayUpLikeItsPoster() async throws {
        let clip = folder.appending(path: "portrait.mov")
        try await TestClip.make(at: clip, transform: CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 240, ty: 0))
        let playback = VideoPlayback()
        playback.show(item(clip))
        playback.toggle()
        try await wait("playing") { playback.showsVideo }
        let layer = try XCTUnwrap(playback.player?.layer as? AVPlayerLayer)
        layer.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
        try await wait("fitted") { abs(layer.videoRect.height - 400) < 1 }
        XCTAssertEqual(layer.videoRect.width, 300, accuracy: 1, "portrait: 240 × 320 fitted into 600 × 400")

        // The poster has the same shape, so nothing jumps when the first frame replaces it.
        let data = try await Thumbnailer.thumbnails(for: clip, kind: .video, tiers: [.preview])[.preview]
        let poster = try XCTUnwrap(data.flatMap { NSBitmapImageRep(data: $0) })
        XCTAssertEqual(
            Double(poster.pixelsWide) / Double(poster.pixelsHigh), layer.videoRect.width / layer.videoRect.height,
            accuracy: 0.01)
        playback.stop()
    }

    // MARK: Release

    func testAStopClosesTheFile() async throws {
        let clip = folder.appending(path: "clip.mov")
        try await TestClip.make(at: clip, seconds: 3)
        let playback = VideoPlayback()
        for stop in ["stop", "another item", "pause, then stop"] {
            playback.show(item(clip, origin: .card))
            playback.toggle()
            try await wait("playing") { playback.phase == .playing }
            XCTAssertTrue(TestClip.isOpen(clip), "the test sees the open file")
            switch stop {
            case "stop": playback.stop()
            case "another item": playback.show(nil)
            default:
                playback.toggle()
                playback.stop()
            }
            try await wait("closed after \(stop)", seconds: 2) { !TestClip.isOpen(clip) }
        }
    }

    func testAStopWhileOpeningClosesTheFile() async throws {
        let clip = folder.appending(path: "clip.mov")
        try await TestClip.make(at: clip, seconds: 3)
        let playback = VideoPlayback()
        playback.show(item(clip))
        for delay in [0, 1, 3, 10, 30] {
            playback.toggle()
            try await Task.sleep(for: .milliseconds(delay))
            playback.stop()
            XCTAssertEqual(playback.phase, .poster)
        }
        try await Task.sleep(for: .milliseconds(200))
        try await wait("closed", seconds: 2) { !TestClip.isOpen(clip) }
        XCTAssertNil(playback.player)
    }

    // MARK: Problems

    private func problem(_ url: URL, origin: VideoItem.Origin) async throws -> VideoPlayback.Phase {
        let playback = VideoPlayback()
        playback.show(item(url, origin: origin))
        playback.toggle()
        try await wait("an answer") { if case .failed = playback.phase { true } else { false } }
        return playback.phase
    }

    func testAFileThatIsNoVideoOffersAnotherApp() async throws {
        let text = folder.appending(path: "text.mov")
        try Data(repeating: 0x42, count: 5000).write(to: text)
        let phase = try await problem(text, origin: .card)
        XCTAssertEqual(phase, .failed(.notPlayable(text)))
        XCTAssertFalse(OtherVideoApp.find(for: text).name.isEmpty)
        try await wait("closed", seconds: 2) { !TestClip.isOpen(text) }
    }

    func testAMissingFileSaysWhatIsGone() async throws {
        let gone = folder.appending(path: "gone.mov")
        let original = try await problem(gone, origin: .library)
        XCTAssertEqual(original, .failed(.originalMissing))
        let onCard = try await problem(gone, origin: .card)
        XCTAssertEqual(onCard, .failed(.cardFileMissing))
        let noCard = try await problem(folder.appending(path: "NO_CARD/DCIM/gone.mov"), origin: .card)
        XCTAssertEqual(noCard, .failed(.cardMissing))
    }

    func testAFileThatMacOSKeepsFromRollIsSaid() async throws {
        let clip = folder.appending(path: "locked.mov")
        try await TestClip.make(at: clip)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: clip.path)
        let phase = try await problem(clip, origin: .card)
        XCTAssertEqual(phase, .failed(.notAllowed(.card)))
        // The privacy setting for removable volumes answers EPERM.
        XCTAssertEqual(VideoFileCheck.problem(errno: EPERM, origin: .card, folderExists: true), .notAllowed(.card))
        XCTAssertEqual(VideoFileCheck.problem(errno: EIO, origin: .card, folderExists: true), .unreadable(.card))
    }

    // MARK: Real camera formats

    /// Every clip in the folder `ROLL_TEST_CLIPS` plays, or fails with a sentence; prints which.
    /// Run it with `TEST_RUNNER_ROLL_TEST_CLIPS=<folder> xcodebuild … test`.
    func testClipsOfAFolderPlayOrFailCleanly() async throws {
        guard let path = ProcessInfo.processInfo.environment["ROLL_TEST_CLIPS"] else {
            throw XCTSkip("Set ROLL_TEST_CLIPS to a folder of clips.")
        }
        let clips = try FileManager.default.contentsOfDirectory(at: URL(filePath: path), includingPropertiesForKeys: nil)
            .filter { ["mov", "mp4"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        XCTAssertFalse(clips.isEmpty)
        for clip in clips {
            let playback = VideoPlayback()
            playback.show(item(clip))
            playback.toggle()
            try await wait("\(clip.lastPathComponent): an answer") {
                if case .failed = playback.phase { true } else { playback.phase == .playing && playback.time > 0.3 }
            }
            print("CLIP \(clip.lastPathComponent): \(playback.phase)")
            playback.stop()
            try await wait("\(clip.lastPathComponent): closed", seconds: 2) { !TestClip.isOpen(clip) }
        }
    }
}
