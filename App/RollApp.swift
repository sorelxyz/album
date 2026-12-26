import AppKit
import RollEngine

@main
@MainActor
enum RollApp {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(DevLaunchOptions.isUnseen ? .accessory : .regular)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var environment: AppEnvironment?
    private var mainWindow: MainWindowController?
    private var cardNotifier: CardNotifier?

    /// True when the app hosts the unit tests: no window, no engine events.
    private static var isHostingTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = makeMainMenu()
        guard !Self.isHostingTests else { return }
        // The engine choice may unregister the helper first (async), then the window opens.
        Task { @MainActor in
            let choice = await EngineSelection.make()
            launch(AppEnvironment(
                engine: choice.engine, mode: choice.mode, helperNeedsApproval: choice.helperNeedsApproval,
                devDataFolder: choice.devDataFolder))
        }
    }

    private func launch(_ environment: AppEnvironment) {
        // Development switches act only on the preview engine or on dev data, in Debug builds.
        DevLaunchOptions.configure(engine: environment.engine, devData: environment.devDataFolder != nil)
        DevLaunchOptions.applyAppearance()
        environment.start()
        // Compiles the photo editor's Core Image kernels in the background.
        EditPreviewRenderer.warmUp()
        let mainWindow = MainWindowController(environment: environment)
        if DevLaunchOptions.staysInBackground {
            if DevLaunchOptions.isUnseen {
                mainWindow.window?.alphaValue = 0
                mainWindow.window?.ignoresMouseEvents = true
            }
            mainWindow.window?.orderBack(nil)
        } else {
            mainWindow.showWindow(nil)
            NSApp.activate()
        }
        self.environment = environment
        self.mainWindow = mainWindow
        // Card notifications (Task 8): one per inserted card, with a Review action.
        let cardNotifier = CardNotifier(environment: environment)
        cardNotifier.start()
        self.cardNotifier = cardNotifier
        DevLaunchOptions.applyRoute(to: environment)
        if let window = mainWindow.window {
            DevLaunchOptions.takePicture(of: window)
            DevLaunchOptions.runSteps(in: window, environment)
        }
        checkHelper(environment)
        // The Finder folder (File Provider domain "Roll"), in helper mode only.
        environment.registerFinderFolder()
    }

    /// In helper mode: makes sure that launchd runs RollHelper, and registers it again once if not
    /// (`HelperRepair`). The first run waits for the helper's answer (`AppEnvironment.helperAnswered`).
    private func checkHelper(_ environment: AppEnvironment) {
        guard environment.engineMode == .helper, let client = environment.engine as? XPCEngineClient else { return }
        // Waiting for approval: the banner checks again after the user allows Roll (`HelperLaunchCheck.approved`).
        guard !environment.helperNeedsApproval else { return }
        Task { @MainActor in
            let repair = HelperRepair(agent: LiveHelperAgent(client: client))
            let outcome = await repair.run()
            await HelperLaunchCheck.finish(
                outcome, environment: environment, waitForAnswer: { await repair.waitForAnswer() },
                restartHelper: { await repair.agent.restart() })
        }
    }

    /// Quitting throws away a password that nobody copied and an unconfirmed recovery key on screen, and quitting the
    /// in-process engine stops the uploads: ask first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if DevLaunchOptions.staysInBackground { return .terminateNow }
        if let environment, !QuitQuestions.mayQuit(
            sharing: environment.sharing, keys: environment.keysSetup,
            asksAboutUploads: QuitRule.asksFirst(mode: environment.engineMode, pendingUploads: environment.status?.pendingUploads)
        ) { return .terminateCancel }
        guard let waits = environment.map(QuitWaits.init), waits.isNeeded else { return .terminateNow }
        Task { await waits.run { sender.reply(toApplicationShouldTerminate: true) } }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { mainWindow?.showWindow(nil) }
        return true
    }

    @objc func find(_ sender: Any?) {
        mainWindow?.showWindow(nil)
        mainWindow?.focusSearch()
    }

    private func makeMainMenu() -> NSMenu {
        let mainMenu = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Album", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide Album", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Album", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        mainMenu.addItem(submenu: appMenu, title: "Album")

        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "Save as JPG…", action: #selector((any SavesAsJPG).saveAsJPG(_:)), keyEquivalent: "e")
        mainMenu.addItem(submenu: fileMenu, title: "File")

        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(.separator())
        let find = NSMenuItem(title: "Find…", action: #selector(find(_:)), keyEquivalent: "k")
        find.target = self
        editMenu.addItem(find)
        // ⌘F does the same. A hidden item gives the second key.
        let findToo = NSMenuItem(title: "Find…", action: #selector(find(_:)), keyEquivalent: "f")
        findToo.target = self
        findToo.isHidden = true
        findToo.allowsKeyEquivalentWhenHidden = true
        editMenu.addItem(findToo)
        mainMenu.addItem(submenu: editMenu, title: "Edit")

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        // Without it there is no ⌃⌘F. macOS adds 🌐F, and calls it "Exit Full Screen" there.
        let fullScreen = windowMenu.addItem(
            withTitle: "Enter Full Screen", action: #selector(NSWindow.toggleFullScreen(_:)), keyEquivalent: "f")
        fullScreen.keyEquivalentModifierMask = [.command, .control]
        mainMenu.addItem(submenu: windowMenu, title: "Window")
        NSApp.windowsMenu = windowMenu

        return mainMenu
    }
}

private extension NSMenu {
    func addItem(submenu: NSMenu, title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        addItem(item)
    }
}

/// When quitting asks first. The engine in the app stops with it; the helper keeps uploading.
enum QuitRule {
    static let question = "Backups are not finished. Quit anyway?"
    static let explanation = "Album uploads only while it is open. When you open it again, the backup goes on from where it stopped."

    /// True in the in-process mode while uploads wait (or before the first status, to be safe).
    static func asksFirst(mode: EngineSelection.Mode, pendingUploads: Int?) -> Bool {
        guard mode == .inProcess else { return false }
        return (pendingUploads ?? 1) > 0
    }
}
