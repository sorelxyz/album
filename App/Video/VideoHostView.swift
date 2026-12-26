import AppKit

/// The picture of the playing video, exactly over the poster. It stays invisible until the first frame is ready, so
/// the poster never flashes away, and it stops the video when it leaves the window, when the window closes and when
/// it is hidden.
final class VideoHostView: NSView {
    private let playback: VideoPlayback
    private var videoLayer: CALayer?
    private var loop: ObservationLoop?

    /// Puts the video over `poster`, a view with constraints in its superview.
    @discardableResult
    static func install(_ playback: VideoPlayback, over poster: NSView) -> VideoHostView? {
        guard let superview = poster.superview else { return nil }
        let view = VideoHostView(playback: playback)
        view.translatesAutoresizingMaskIntoConstraints = false
        superview.addSubview(view, positioned: .above, relativeTo: poster)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: poster.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: poster.trailingAnchor),
            view.topAnchor.constraint(equalTo: poster.topAnchor),
            view.bottomAnchor.constraint(equalTo: poster.bottomAnchor),
        ])
        return view
    }

    init(playback: VideoPlayback) {
        self.playback = playback
        super.init(frame: .zero)
        wantsLayer = true
        loop = ObservationLoop { [weak self] in
            guard let self else { return }
            updateLayers(video: playback.player?.layer, visible: playback.showsVideo)
        }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(
            self, selector: #selector(volumeWillUnmount), name: NSWorkspace.willUnmountNotification, object: nil)
        workspace.addObserver(
            self, selector: #selector(volumeDidUnmount), name: NSWorkspace.didUnmountNotification, object: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// Clicks go to the controls above (`VideoStage`).
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // MARK: Layers

    private func updateLayers(video: CALayer?, visible: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if video !== videoLayer {
            videoLayer?.removeFromSuperlayer()
            videoLayer = video
            if let video {
                video.frame = bounds
                layer?.addSublayer(video)
            }
        }
        videoLayer?.opacity = visible ? 1 : 0
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer?.frame = bounds
        CATransaction.commit()
    }

    // MARK: Leaving

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        let center = NotificationCenter.default
        if let window {
            center.removeObserver(self, name: NSWindow.willCloseNotification, object: window)
        }
        if let newWindow {
            // The main window stays in memory when it closes, with its views in it.
            center.addObserver(
                self, selector: #selector(windowWillClose), name: NSWindow.willCloseNotification, object: newWindow)
        } else {
            playback.stop()
        }
    }

    override func viewDidHide() {
        super.viewDidHide()
        playback.stop()
    }

    @objc private func windowWillClose(_ notification: Notification) {
        playback.stop()
    }

    @objc private func volumeWillUnmount(_ notification: Notification) {
        if let volume = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL { playback.volumeWillUnmount(volume) }
    }

    @objc private func volumeDidUnmount(_ notification: Notification) {
        if let volume = notification.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL { playback.volumeDidUnmount(volume) }
    }
}
