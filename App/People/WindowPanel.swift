import SwiftUI

extension View {
    /// Shows `panel` over the whole window while `item` is set, as the add-to-album list. It works from the page and from
    /// the top bar, which are separate views of the window.
    func windowPanel<Item, Panel: View>(_ item: Item?, @ViewBuilder panel: @escaping (Item) -> Panel) -> some View {
        background(WindowPanel(panel: item.map(panel)).accessibilityHidden(true))
    }
}

/// The panels that are open over a window.
@MainActor
enum WindowPanels {
    static let identifier = NSUserInterfaceItemIdentifier("windowPanel")

    static func isOpen(in content: NSView) -> Bool {
        content.subviews.contains { $0.identifier == identifier }
    }
}

private struct WindowPanel<Panel: View>: NSViewRepresentable {
    var panel: Panel?

    func makeNSView(context: Context) -> Anchor { Anchor() }
    func updateNSView(_ view: Anchor, context: Context) { view.show(panel) }
    static func dismantleNSView(_ view: Anchor, coordinator: ()) { view.show(nil) }

    /// An empty view that knows the window.
    final class Anchor: NSView {
        private var panel: Panel?
        private var host: NSHostingView<Panel>?
        private weak var returnsTo: NSResponder?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { close() } else { show(panel) }
        }

        func show(_ panel: Panel?) {
            self.panel = panel
            guard let panel else {
                close()
                return
            }
            if let host {
                host.rootView = panel
                return
            }
            guard let content = window?.contentView else { return }
            // A text field edits through the window's own editor: the focus goes back to a view, not to that editor.
            let responder = window?.firstResponder
            returnsTo = responder is NSText ? nil : responder
            let host = NSHostingView(rootView: panel)
            host.identifier = WindowPanels.identifier
            host.sizingOptions = []
            host.safeAreaRegions = []
            host.frame = content.bounds
            host.autoresizingMask = [.width, .height]
            content.addSubview(host)
            self.host = host
        }

        private func close() {
            guard let host else { return }
            let window = host.window
            host.removeFromSuperview()
            self.host = nil
            if let returnsTo { window?.makeFirstResponder(returnsTo) }
        }
    }
}
