import AppKit
import SwiftUI

/// What the recovery adds to the main window: the bar of a Mac that only shows the library, between the top bar and the
/// page, and the question of its button. The window tells it when the top bar is away (the photo view, the importer).
@MainActor
final class RecoveryShell {
    private let environment: AppEnvironment
    private let root: NSView
    private let topBar: NSView
    /// The top of the page.
    private let contentTop: NSLayoutConstraint

    private var barHost: NSHostingView<InactiveMacBar>?
    private var barHeight: NSLayoutConstraint?
    private var sheetHost: NSHostingView<TakeOverSheet>?
    private var loop: ObservationLoop?
    private var showsTopBar = true

    init(environment: AppEnvironment, root: NSView, topBar: NSView, contentTop: NSLayoutConstraint) {
        self.environment = environment
        self.root = root
        self.topBar = topBar
        self.contentTop = contentTop
        loop = ObservationLoop { [weak self] in
            guard let self else { return }
            setBar(visible: environment.recovery.isInactive)
            setSheet(visible: environment.recovery.takeOver != nil)
        }
    }

    /// The page starts at the top of the window, or below the top bar and the bar.
    func place(showsTopBar: Bool) {
        self.showsTopBar = showsTopBar
        barHost?.isHidden = !showsTopBar
        contentTop.constant = showsTopBar ? Theme.topBarHeight + (barHeight?.constant ?? 0) : 0
    }

    /// The page of a photo is over the window. The page below keeps its place.
    func cover(_ covers: Bool) {
        barHost?.isHidden = covers || !showsTopBar
    }

    private func setBar(visible: Bool) {
        if visible, barHost == nil {
            let host = NSHostingView(rootView: InactiveMacBar(recovery: environment.recovery) { [weak self] height in
                guard let self, barHeight?.constant != height else { return }
                barHeight?.constant = height
                place(showsTopBar: showsTopBar)
            })
            host.sizingOptions = []
            host.safeAreaRegions = []
            host.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(host, positioned: .above, relativeTo: topBar)
            let height = host.heightAnchor.constraint(equalToConstant: 62)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: topBar.leadingAnchor),
                host.trailingAnchor.constraint(equalTo: topBar.trailingAnchor),
                host.topAnchor.constraint(equalTo: topBar.bottomAnchor),
                height,
            ])
            (barHost, barHeight) = (host, height)
            place(showsTopBar: showsTopBar)
        } else if !visible, let barHost {
            barHost.removeFromSuperview()
            (self.barHost, barHeight) = (nil, nil)
            place(showsTopBar: showsTopBar)
        }
    }

    private func setSheet(visible: Bool) {
        if visible, sheetHost == nil {
            let host = NSHostingView(rootView: TakeOverSheet(recovery: environment.recovery))
            host.sizingOptions = []
            host.safeAreaRegions = []
            host.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: root.leadingAnchor),
                host.trailingAnchor.constraint(equalTo: root.trailingAnchor),
                host.topAnchor.constraint(equalTo: root.topAnchor),
                host.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            ])
            sheetHost = host
        } else if !visible, let sheetHost {
            sheetHost.removeFromSuperview()
            self.sheetHost = nil
        }
    }
}
