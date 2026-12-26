import AppKit
import Observation

/// The photo alone on black, and the full screen of the window under it: what a double-click, Esc and macOS do.
///
/// A double-click on a photo hides everything around it and brings the window to the full screen; the way back undoes
/// only that. A window that was in full screen before stays there. macOS changes the window with a slow movement and takes
/// no orders during it, so the rules keep the last wish until the window is there.
struct FullScreenRules: Equatable {
    enum Window { case normal, entering, full, leaving }

    private(set) var window = Window.normal
    /// Only the photo shows.
    private(set) var isAlone = false
    /// The double-click brought the full screen, so the way back ends it.
    private var broughtFullScreen = false
    /// What the window is not yet.
    private var wantsFull: Bool?

    // MARK: The user. True: change the window now

    mutating func doubleClick() -> Bool {
        guard !isAlone else { return back() }
        isAlone = true
        if window == .normal || window == .leaving {
            broughtFullScreen = true
            wantsFull = true
        } else if wantsFull == false {
            // The way back waits for the window: it stays now.
            broughtFullScreen = true
            wantsFull = nil
        }
        return settle()
    }

    /// Esc, and when the page of the photo closes.
    mutating func back() -> Bool {
        guard isAlone else { return false }
        isAlone = false
        if broughtFullScreen { wantsFull = false }
        broughtFullScreen = false
        return settle()
    }

    // MARK: macOS

    mutating func windowWill(enter: Bool) {
        window = enter ? .entering : .leaving
        // The green button, the menu or ⌃⌘F: the page is there while the window gets smaller.
        if !enter, wantsFull != true { showPage() }
    }

    /// True: change it again.
    mutating func windowDid(full: Bool) -> Bool {
        window = full ? .full : .normal
        if !full, wantsFull != true { showPage() }
        return settle()
    }

    /// The window did not do it, or closed.
    mutating func settled(isFull: Bool) {
        window = isFull ? .full : .normal
        wantsFull = nil
        showPage()
    }

    private mutating func showPage() {
        isAlone = false
        broughtFullScreen = false
    }

    private mutating func settle() -> Bool {
        switch (window, wantsFull) {
        case (.normal, true?): window = .entering
        case (.full, false?): window = .leaving
        case (.normal, false?), (.full, true?):
            wantsFull = nil
            return false
        default: return false
        }
        return true
    }
}

/// `FullScreenRules` for the main window. It is macOS's own full screen (a space of its own on the display of the window,
/// below the camera of a MacBook, the menu bar comes with the pointer at the top), so the green button, the menu and ⌃⌘F
/// work as everywhere.
@MainActor
@Observable
final class FullScreen: NSObject, NSWindowDelegate {
    private var rules = FullScreenRules()
    @ObservationIgnored private weak var window: NSWindow?
    @ObservationIgnored private var answer: Task<Void, Never>?

    /// Changes the window; the tests have their own.
    @ObservationIgnored var change: (NSWindow) -> Void = { $0.toggleFullScreen(nil) }
    /// macOS says at once that a window starts to change. Without a word for this long it does not.
    @ObservationIgnored var patience: Duration = .seconds(2)

    /// The photo is alone on black: no bar, no panel, no dots.
    var isAlone: Bool { rules.isAlone }
    /// In full screen, or on the way to it: macOS keeps the window buttons, so nothing in the page makes room for them.
    var isFull: Bool { rules.window == .full || rules.window == .entering }
    /// On the way there or back.
    var isMoving: Bool { rules.window == .entering || rules.window == .leaving }

    func attach(_ window: NSWindow) {
        self.window = window
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.delegate = self
    }

    func doubleClick() {
        apply { $0.doubleClick() }
        hidePointer()
    }

    func back() { apply { $0.back() } }

    /// Nothing lies on the photo until the user moves the pointer again.
    func hidePointer() {
        if isAlone { NSCursor.setHiddenUntilMouseMoves(true) }
    }

    private func apply(_ step: (inout FullScreenRules) -> Bool) {
        var next = rules
        let changes = step(&next)
        if next != rules { rules = next }
        guard changes else { return }
        guard let window else { return settle() }
        answer?.cancel()
        answer = Task { [weak self, patience] in
            guard (try? await Task.sleep(for: patience)) != nil else { return }
            self?.settle()
        }
        change(window)
    }

    /// Takes the window as it is.
    private func settle() {
        answer?.cancel()
        rules.settled(isFull: window?.styleMask.contains(.fullScreen) == true)
    }

    private func windowWill(enter: Bool) {
        answer?.cancel()
        rules.windowWill(enter: enter)
    }

    // MARK: NSWindowDelegate

    func windowWillEnterFullScreen(_ notification: Notification) { windowWill(enter: true) }
    func windowDidEnterFullScreen(_ notification: Notification) { apply { $0.windowDid(full: true) } }
    func windowWillExitFullScreen(_ notification: Notification) { windowWill(enter: false) }
    func windowDidExitFullScreen(_ notification: Notification) { apply { $0.windowDid(full: false) } }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { settle() }
    func windowDidFailToExitFullScreen(_ window: NSWindow) { settle() }

    /// The window stays in memory and opens again later.
    func windowWillClose(_ notification: Notification) {
        answer?.cancel()
        rules.settled(isFull: false)
    }
}
