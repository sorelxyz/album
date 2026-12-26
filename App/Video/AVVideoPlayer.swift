import AVFoundation
import Foundation

/// Plays one file with AVFoundation, on an `AVPlayerLayer`. It holds the only references to the asset, the player item
/// and the player: `release` drops them, and AVFoundation then closes the file (within about a tenth of a second).
/// The owner always calls `release`; there is no `deinit` that does it.
@MainActor
final class AVVideoPlayer: VideoPlayer {
    let duration: Double
    var onEvent: ((VideoPlayerEvent) -> Void)?
    var layer: CALayer { playerLayer }

    private let url: URL
    private let origin: VideoItem.Origin
    private let playerLayer = AVPlayerLayer()
    private var player: AVPlayer?
    private var observations: [NSKeyValueObservation] = []
    private var notifications: [any NSObjectProtocol] = []
    private var timeObserver: Any?
    private var isReady = false

    /// Opens the file off the main thread and checks that this Mac can play it. Throws a `VideoProblem`.
    static func open(_ url: URL, origin: VideoItem.Origin) async throws -> any VideoPlayer {
        // First without AVFoundation, whose errors do not tell a missing card from a privacy setting.
        try await VideoFileCheck.checkReadable(url, origin: origin)
        let asset = AVURLAsset(url: url)
        do {
            let (isPlayable, duration) = try await asset.load(.isPlayable, .duration)
            // A file whose sound plays but whose picture does not decode is no video to look at.
            guard isPlayable, let track = try await asset.loadTracks(withMediaType: .video).first,
                  try await track.load(.isDecodable)
            else { throw VideoProblem.notPlayable(url) }
            return AVVideoPlayer(
                asset: asset, duration: duration.isNumeric ? max(0, duration.seconds) : 0, url: url, origin: origin)
        } catch {
            asset.cancelLoading()
            throw await problem(url: url, origin: origin)
        }
    }

    /// What is wrong with a file that AVFoundation refused: it cannot be read any more, or not be played.
    private static func problem(url: URL, origin: VideoItem.Origin) async -> VideoProblem {
        do {
            try await VideoFileCheck.checkReadable(url, origin: origin)
            return .notPlayable(url)
        } catch {
            return error
        }
    }

    private init(asset: AVURLAsset, duration: Double, url: URL, origin: VideoItem.Origin) {
        self.duration = duration
        self.url = url
        self.origin = origin
        let item = AVPlayerItem(asset: asset)
        let player = AVPlayer(playerItem: item)
        player.actionAtItemEnd = .pause
        self.player = player
        // Fitted like the poster (`PhotoImageView`); the layer turns the picture as the camera was held.
        playerLayer.videoGravity = .resizeAspect
        playerLayer.player = player

        observations = [
            playerLayer.observe(\.isReadyForDisplay) { [weak self] _, _ in
                Task { @MainActor in self?.update() }
            },
            item.observe(\.status) { [weak self] _, _ in
                Task { @MainActor in self?.update() }
            },
        ]
        let center = NotificationCenter.default
        notifications = [
            center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.onEvent?(.ended) }
            },
            center.addObserver(forName: AVPlayerItem.failedToPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.fail() }
            },
        ]
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 10), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.isSeeking, time.isNumeric else { return }
                self.onEvent?(.time(time.seconds))
            }
        }
        // The layer may be ready before the owner sets `onEvent`.
        Task { [weak self] in self?.update() }
    }

    private func update() {
        guard let player, let item = player.currentItem else { return }
        if item.status == .failed {
            fail()
        } else if !isReady, item.status == .readyToPlay, playerLayer.isReadyForDisplay, let onEvent {
            isReady = true
            onEvent(.ready)
        }
    }

    private func fail() {
        let (url, origin) = (url, origin)
        Task { [weak self] in
            let problem = await Self.problem(url: url, origin: origin)
            // AVFoundation accepted this file before, so an error now is a read error.
            self?.onEvent?(.failed(self?.isReady == true && problem == .notPlayable(url) ? .unreadable(origin) : problem))
        }
    }

    // MARK: Controls

    var isMuted: Bool {
        get { player?.isMuted ?? false }
        set { player?.isMuted = newValue }
    }

    func play() { player?.play() }

    func pause() { player?.pause() }

    private var isSeeking = false
    private var nextSeek: (seconds: Double, exact: Bool)?

    /// One seek at a time: while one runs, only the newest target waits.
    func seek(to seconds: Double, exact: Bool) {
        nextSeek = (seconds, exact)
        if !isSeeking { seekNext() }
    }

    private func seekNext() {
        guard let player, let target = nextSeek else { return }
        nextSeek = nil
        isSeeking = true
        let tolerance = target.exact ? CMTime.zero : CMTime(seconds: 0.25, preferredTimescale: 600)
        player.seek(
            to: CMTime(seconds: target.seconds, preferredTimescale: 600), toleranceBefore: tolerance, toleranceAfter: tolerance
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isSeeking = false
                self?.seekNext()
            }
        }
    }

    func release() {
        guard let player else { return }
        self.player = nil
        onEvent = nil
        nextSeek = nil
        observations.forEach { $0.invalidate() }
        observations = []
        notifications.forEach(NotificationCenter.default.removeObserver)
        notifications = []
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        player.pause()
        playerLayer.player = nil
        player.currentItem?.asset.cancelLoading()
        player.replaceCurrentItem(with: nil)
    }
}

/// Opens a file and reads one byte, to tell why a video cannot be read.
enum VideoFileCheck {
    /// Runs on a background queue: the first read of a card can wait for the user's answer to the macOS question
    /// "Roll would like to access files on a removable volume".
    static func checkReadable(_ url: URL, origin: VideoItem.Origin) async throws(VideoProblem) {
        let found: VideoProblem? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let code = readError(url)
                let folder = url.deletingLastPathComponent().path
                continuation.resume(returning: problem(
                    errno: code, origin: origin, folderExists: code == 0 || FileManager.default.fileExists(atPath: folder)))
            }
        }
        if let found { throw found }
    }

    /// 0, or the `errno` of the open or the read.
    private static func readError(_ url: URL) -> Int32 {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return errno }
        defer { Darwin.close(descriptor) }
        var byte: UInt8 = 0
        return Darwin.read(descriptor, &byte, 1) < 0 ? errno : 0
    }

    /// `folderExists`: the file's folder is still there, so only the file is gone, not the whole card.
    static func problem(errno code: Int32, origin: VideoItem.Origin, folderExists: Bool) -> VideoProblem? {
        switch code {
        case 0: nil
        case EPERM, EACCES: .notAllowed(origin)
        case ENOENT, ENOTDIR, ENXIO, ENODEV:
            switch origin {
            case .library: .originalMissing
            case .card: folderExists ? .cardFileMissing : .cardMissing
            }
        default: .unreadable(origin)
        }
    }
}
