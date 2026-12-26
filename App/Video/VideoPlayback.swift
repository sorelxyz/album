import Foundation
import Observation
import QuartzCore
import RollEngine

/// A video that a one-up view can play.
struct VideoItem {
    enum Origin: Equatable, Sendable {
        /// A video of the library: its original, or the small copy when the original is only in the backup.
        case library
        /// A file on a camera card that is not imported yet.
        case card
    }

    var id: String
    var origin: Origin
    /// Finds the file. A video without its original and without a small copy comes from the backup first.
    var file: @Sendable () async throws -> URL
}

extension VideoItem {
    /// A library video. Each play asks again, so the original plays as soon as it is back.
    static func library(assetID: Int64, engine: any RollEngineAPI) -> VideoItem {
        VideoItem(id: "asset-\(assetID)", origin: .library) {
            try await engine.editSourceURL(assetID: assetID).url
        }
    }
}

/// Why a video does not play.
enum VideoProblem: Error, Equatable {
    /// The card was taken out.
    case cardMissing
    /// The card is there, but this file is not on it any more.
    case cardFileMissing
    /// macOS keeps the file from Roll (the privacy setting for removable volumes, or permissions).
    case notAllowed(VideoItem.Origin)
    /// The engine named a file that is not there (a library on a disk that is not connected).
    case originalMissing
    /// The engine could not give the original; its own reason.
    case originalUnavailable(String)
    /// AVFoundation cannot play this file; another app may.
    case notPlayable(URL)
    /// Reading the file failed (a bad card or reader).
    case unreadable(VideoItem.Origin)
}

enum VideoPlayerEvent {
    /// The first frame is on the player's layer.
    case ready
    /// The playback position, in seconds.
    case time(Double)
    case ended
    case failed(VideoProblem)
}

/// One open video file. `AVVideoPlayer` is the real one; tests use a fake.
@MainActor
protocol VideoPlayer: AnyObject, Sendable {
    /// Draws the video, fitted into its bounds.
    var layer: CALayer { get }
    /// In seconds; 0 when the file has none.
    var duration: Double { get }
    var isMuted: Bool { get set }
    var onEvent: ((VideoPlayerEvent) -> Void)? { get set }
    func play()
    func pause()
    /// `exact`: the very frame; otherwise a near one, which is faster while the user drags.
    func seek(to seconds: Double, exact: Bool)
    /// Stops and closes the file. The player is not used after this.
    func release()
}

/// The video of a one-up view: which file, and whether it shows its poster, loads, plays, is paused or failed.
///
/// The file is open only between a play and a stop. `show` (another item), `stop` and a failure close it, so a card
/// can be cleaned and ejected right after.
@MainActor
@Observable
final class VideoPlayback {
    enum Phase: Equatable {
        /// Only the poster shows, with the play mark.
        case poster
        /// Waiting for the file (an original may come from the cloud).
        case gettingFile
        /// The file is there; the first frame is not ready yet.
        case opening
        case playing
        case paused
        case failed(VideoProblem)
    }

    typealias Open = @MainActor (URL, VideoItem.Origin) async throws -> any VideoPlayer

    private(set) var phase = Phase.poster
    /// The video on screen; nil for a photo.
    private(set) var item: VideoItem?
    /// The open file; its layer goes above the poster.
    private(set) var player: (any VideoPlayer)?
    /// True once the first frame is ready: until then the poster stays.
    private(set) var showsVideo = false
    private(set) var time = 0.0
    private(set) var duration = 0.0
    private(set) var isMuted: Bool
    var bar = VideoBarVisibility()

    /// Mute stays on for the next videos until Roll quits.
    static var isMutedInThisSession = false

    @ObservationIgnored private let open: Open
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var fileURL: URL?
    /// Whether the video was playing when the user took the scrubber; nil when nobody drags it.
    @ObservationIgnored private var playsAfterScrub: Bool?

    init(open: @escaping Open = { try await AVVideoPlayer.open($0, origin: $1) }) {
        self.open = open
        isMuted = Self.isMutedInThisSession
    }

    /// `VideoHostView` stops the video before this. Not an `isolated deinit`: the Swift 6.2 runtime can abort in one
    /// ("pointer being freed was not allocated") when the last reference goes in an autorelease pool of a task.
    deinit {
        task?.cancel()
        if let player = _player {
            Task { @MainActor in player.release() }
        }
    }

    /// True while the video is on screen instead of its poster, or about to be.
    var isActive: Bool {
        switch phase {
        case .gettingFile, .opening, .playing, .paused: true
        case .poster, .failed: false
        }
    }

    /// Shows another item (nil: a photo, or nothing) with its poster. The same item again changes nothing.
    func show(_ item: VideoItem?) {
        guard item?.id != self.item?.id else { return }
        stop()
        self.item = item
    }

    /// A click on the video, or Space: plays, pauses, or stops loading. False when there is no video.
    @discardableResult
    func toggle() -> Bool {
        guard let item else { return false }
        switch phase {
        case .poster, .failed:
            start(item)
        case .gettingFile, .opening:
            stop()
        case .playing:
            player?.pause()
            phase = .paused
        case .paused:
            if isAtEnd {
                time = 0
                player?.seek(to: 0, exact: true)
            }
            player?.play()
            phase = .playing
        }
        return true
    }

    /// Back to the poster, with the file closed.
    func stop() {
        close()
        if phase != .poster { phase = .poster }
    }

    private func start(_ item: VideoItem) {
        close()
        phase = .gettingFile
        let open = open
        task = Task { [weak self] in
            do {
                let url: URL
                do {
                    url = try await item.file()
                } catch let error as VideoProblem {
                    throw error
                } catch {
                    throw VideoProblem.originalUnavailable(error.localizedDescription)
                }
                // `close` cancels this task: from then on it touches nothing.
                guard !Task.isCancelled else { return }
                self?.fileURL = url
                self?.phase = .opening
                let player = try await open(url, item.origin)
                guard let self, !Task.isCancelled else { return player.release() }
                attach(player)
            } catch {
                guard let self, !Task.isCancelled else { return }
                fail(error as? VideoProblem ?? .unreadable(item.origin))
            }
        }
    }

    private func attach(_ player: any VideoPlayer) {
        player.isMuted = isMuted
        duration = player.duration
        player.onEvent = { [weak self] event in self?.handle(event) }
        self.player = player
    }

    private func handle(_ event: VideoPlayerEvent) {
        switch event {
        case .ready:
            guard phase == .opening else { return }
            showsVideo = true
            phase = .playing
            player?.play()
        case .time(let seconds):
            if playsAfterScrub == nil, phase == .playing { time = seconds }
        case .ended:
            guard phase == .playing else { return }
            time = duration
            phase = .paused
        case .failed(let problem):
            fail(problem)
        }
    }

    private func fail(_ problem: VideoProblem) {
        close()
        phase = .failed(problem)
    }

    private func close() {
        task?.cancel()
        task = nil
        fileURL = nil
        playsAfterScrub = nil
        if let player {
            player.onEvent = nil
            player.release()
            self.player = nil
        }
        if showsVideo { showsVideo = false }
        if time != 0 { time = 0 }
        if duration != 0 { duration = 0 }
    }

    // MARK: Scrub and mute

    private var isAtEnd: Bool { time >= duration - 0.05 }

    /// The user drags the scrubber: the player waits and shows the frame under the knob.
    func scrub(to seconds: Double) {
        guard let player, showsVideo else { return }
        if playsAfterScrub == nil {
            playsAfterScrub = phase == .playing
            if phase == .playing { player.pause() }
        }
        time = min(max(seconds, 0), duration)
        player.seek(to: time, exact: false)
    }

    /// The user let the scrubber go: the exact frame, then the video goes on when it was playing.
    func endScrub() {
        guard let player, let plays = playsAfterScrub else { return }
        playsAfterScrub = nil
        player.seek(to: time, exact: true)
        guard plays else { return }
        if isAtEnd {
            phase = .paused
        } else {
            player.play()
        }
    }

    func toggleMute() {
        isMuted.toggle()
        Self.isMutedInThisSession = isMuted
        player?.isMuted = isMuted
    }

    // MARK: Volumes

    /// The Finder or macOS is about to eject `volume`: close the file on it, so the eject works.
    func volumeWillUnmount(_ volume: URL) {
        if isFile(on: volume) { stop() }
    }

    /// `volume` is gone. A card that was pulled out while its video was open is said, not left as a still picture.
    func volumeDidUnmount(_ volume: URL) {
        guard isFile(on: volume), let item else { return }
        fail(item.origin == .card ? .cardMissing : .originalMissing)
    }

    private func isFile(on volume: URL) -> Bool {
        guard let fileURL else { return false }
        let root = volume.standardizedFileURL.pathComponents
        return fileURL.standardizedFileURL.pathComponents.starts(with: root)
    }
}

/// The words of the player, in one place.
enum VideoTexts {
    static func message(_ problem: VideoProblem) -> String {
        switch problem {
        case .cardMissing:
            "The card is not connected, so put it back in the Mac and try again."
        case .cardFileMissing:
            "This video is no longer on the card, so close this import and open the card again."
        case .notAllowed(.card):
            "macOS does not let \(AppName.full) read this card, so turn on Removable Volumes for \(AppName.full) in System Settings and try again."
        case .notAllowed(.library):
            "macOS does not let \(AppName.full) read this video, so allow \(AppName.full) under Files & Folders in System Settings and try again."
        case .originalMissing:
            "The original is not on this Mac, so connect the disk with your library and try again."
        case .originalUnavailable(let reason):
            // Some reasons are a whole sentence about the original.
            reason.hasPrefix("The original") ? reason : "The original is not available. \(reason)"
        case .notPlayable:
            "\(AppName.full) cannot play this video, so open it in another app."
        case .unreadable(.card):
            "The video could not be read, so take the card out, put it back in and try again."
        case .unreadable(.library):
            "The video could not be read, so try again."
        }
    }

    static func loading(_ phase: VideoPlayback.Phase, origin: VideoItem.Origin?) -> String {
        phase == .gettingFile && origin == .library ? "Getting the original" : "Opening the video"
    }

    /// The elapsed time in whole seconds; at the end, exactly the total.
    static func elapsed(_ time: Double, of duration: Double) -> String {
        Formats.duration(time >= duration ? duration : time.rounded(.down))
    }
}
