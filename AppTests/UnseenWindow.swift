import AppKit

/// A transparent window whose questions are transparent too. They are real ones, and nobody who works on this Mac sees them.
final class UnseenWindow: NSWindow {
    init(size: CGSize) {
        super.init(
            contentRect: CGRect(origin: .zero, size: size), styleMask: .titled, backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        alphaValue = 0
        ignoresMouseEvents = true
    }

    override func beginSheet(_ sheetWindow: NSWindow, completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil) {
        sheetWindow.alphaValue = 0
        sheetWindow.ignoresMouseEvents = true
        super.beginSheet(sheetWindow, completionHandler: handler)
    }
}
