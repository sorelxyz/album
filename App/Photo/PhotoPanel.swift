import Foundation

/// The panel beside the photo: closed at first, then as the user left it, also after a restart. "Save as JPG" comes over
/// it for a moment: after it the panel is as before.
struct PhotoPanel: Equatable {
    private(set) var isOpen: Bool
    /// The choice for photos; a video always shows details.
    private(set) var tab: PhotoPanelTab
    /// Never remembered.
    private(set) var isExporting = false

    private let defaults: UserDefaults?

    /// - Parameter defaults: nil remembers nothing.
    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        isOpen = defaults?.bool(forKey: Self.openKey) ?? false
        tab = defaults?.string(forKey: Self.tabKey).flatMap(PhotoPanelTab.init) ?? .edit
    }

    static let openKey = "photoPanelOpen"
    static let tabKey = "photoPanelTab"

    /// What is shown now; nil when the panel is closed.
    func shown(isPhoto: Bool) -> PhotoPanelTab? {
        if isExporting, isPhoto { return .export }
        return isOpen ? (isPhoto ? tab : .details) : nil
    }

    /// An icon in the bar: opens its part, or closes the panel when that part is shown.
    mutating func press(_ pressed: PhotoPanelTab, isPhoto: Bool) {
        if shown(isPhoto: isPhoto) != pressed {
            show(pressed)
        } else if pressed == .export {
            isExporting = false
        } else {
            close()
        }
    }

    mutating func show(_ tab: PhotoPanelTab) {
        isExporting = tab == .export
        guard !isExporting else { return }
        self.tab = tab
        isOpen = true
        save()
    }

    mutating func close() {
        isExporting = false
        isOpen = false
        save()
    }

    private func save() {
        defaults?.set(isOpen, forKey: Self.openKey)
        defaults?.set(tab.rawValue, forKey: Self.tabKey)
    }
}
