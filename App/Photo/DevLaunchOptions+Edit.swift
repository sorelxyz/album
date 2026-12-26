import AppKit

/// The states of the edit list for pictures (`DevLaunchOptions`).
extension DevLaunchOptions {
    /// `ROLL_DEV_EDIT_DOWN=<points>` scrolls the list so far down; `ROLL_DEV_EDIT_NUMBER=<name>[,<text>]` clicks on the number
    /// of that slider and types the text. Used once, when the list can be changed.
    static func applyToEditList() {
        #if DEBUG
        let down = environment["ROLL_DEV_EDIT_DOWN"].flatMap(Double.init)
        let words = environment["ROLL_DEV_EDIT_NUMBER"]?.split(separator: ",", maxSplits: 1).map(String.init)
        guard down != nil || words != nil else { return }
        Task {
            // The list has all its rows by then.
            try? await Task.sleep(for: .milliseconds(1500))
            func numbers(_ view: NSView) -> [EditNumberView] {
                (view as? EditNumberView).map { [$0] } ?? view.subviews.flatMap(numbers)
            }
            let all = NSApp.windows.compactMap(\.contentView).flatMap(numbers)
            if let down, let list = all.compactMap(\.enclosingScrollView).first {
                list.contentView.scroll(to: CGPoint(x: 0, y: down))
                list.reflectScrolledClipView(list.contentView)
            }
            guard let words, let number = all.first(where: { $0.row.name == "\(words[0]), number" }) else { return }
            _ = number.accessibilityPerformPress()
            if words.count == 2, let editor = number.window?.firstResponder as? NSTextView {
                editor.insertText(words[1], replacementRange: editor.selectedRange())
            }
        }
        #endif
    }
}
