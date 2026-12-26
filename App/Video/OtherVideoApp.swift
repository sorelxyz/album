import AppKit

/// The app that opens a video this app cannot play: the user's default app for the file, else QuickTime Player.
struct OtherVideoApp: Equatable {
    static let quickTimeBundleID = "com.apple.QuickTimePlayerX"
    /// System Settings → Privacy & Security → Files & Folders (removable volumes are in it).
    static let privacySettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!

    var name: String
    /// Nil: macOS chooses.
    var appURL: URL?

    @MainActor
    static func find(for url: URL) -> OtherVideoApp {
        let workspace = NSWorkspace.shared
        let app = workspace.urlForApplication(toOpen: url) ?? workspace.urlForApplication(withBundleIdentifier: quickTimeBundleID)
        guard let app else { return OtherVideoApp(name: "another app", appURL: nil) }
        let name = FileManager.default.displayName(atPath: app.path)
        return OtherVideoApp(name: name.hasSuffix(".app") ? String(name.dropLast(4)) : name, appURL: app)
    }

    @MainActor
    func open(_ url: URL) {
        guard let appURL else {
            NSWorkspace.shared.open(url)
            return
        }
        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
    }
}
