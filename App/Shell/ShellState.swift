import SwiftUI

/// What a page puts into the shell: its actions at the right of the top bar, and the bar of the chosen photos at the bottom
/// of the window. The shell clears both when the page changes.
@MainActor
@Observable
final class ShellState {
    /// The user opened the sidebar with its button (kept between launches).
    var sidebarOpen: Bool {
        didSet { UserDefaults.standard.set(sidebarOpen, forKey: Self.sidebarKey) }
    }
    /// Photos are dragged over the window: the sidebar opens for the drop.
    var opensForDrag = false
    /// The word beside an icon of the sidebar, while it is out (`point(at:)`).
    var tip: SidebarTip?
    /// What the circle of the backup draws (`followBackup`).
    var circle = SafeCircle()
    /// The bare icons and buttons at the right of the search field.
    var pageActions: AnyView?
    /// "3 selected … Add to album, delete, Done" (`BottomBar`).
    var bottomBar: AnyView?

    /// Where the message is.
    var messagePlace = MessagePlace.bottom

    enum MessagePlace {
        case bottom
        /// The box for the AI is at the bottom of the photo page.
        case aboveBox
        /// The black AI screen: the row and the box are at the bottom.
        case top
    }

    /// The small pictures of a photo and its AI edits are under the photo: the message is above them.
    var hasRowBelow = false

    /// "Open Settings" of the AI: the settings open at that part.
    var opensAISettings = false
    /// The same for the part "Sharing".
    var opensSharingSettings = false
    /// The same for "Backup places".
    var opensPlacesSettings = false

    /// The full screen of the window, and the photo alone on black.
    let fullScreen = FullScreen()

    /// The icon under the pointer: its word comes after a moment.
    @ObservationIgnored var pointed: SidebarTip?
    /// Where the word is, in the window from its top left.
    @ObservationIgnored var tipFrame = CGRect.zero
    @ObservationIgnored var tipTimer: Task<Void, Never>?
    @ObservationIgnored var safeTimer: Task<Void, Never>?

    static let sidebarKey = "sidebarOpen"

    init() {
        sidebarOpen = UserDefaults.standard.bool(forKey: Self.sidebarKey)
    }

    var showsOpenSidebar: Bool { sidebarOpen || opensForDrag }
    var sidebarWidth: CGFloat { showsOpenSidebar ? Theme.sidebarOpen : Theme.sidebarClosed }
}
