import AppKit
import SwiftUI

/// The text part of the field in the search panel. AppKit, so ↑ ↓ Return, Tab, Backspace and Esc reach the model before
/// the field editor handles them. It takes the keyboard when it appears and keeps it while the panel is open.
struct SearchTextField: NSViewRepresentable {
    var model: SearchModel

    static let font = NSFont.systemFont(ofSize: 19)

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeNSView(context: Context) -> PanelTextField {
        let field = PanelTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = Self.font
        field.textColor = Theme.ink
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.lineBreakMode = .byClipping
        field.delegate = context.coordinator
        field.stringValue = model.text
        field.setAccessibilityLabel("Search")
        return field
    }

    func updateNSView(_ field: PanelTextField, context: Context) {
        // The panel is inverted, so the field has the other appearance: the system draws the selection for it.
        field.appearance = NSAppearance(named: context.environment.colorScheme == .dark ? .aqua : .darkAqua)
        if field.stringValue != model.text {
            field.stringValue = model.text
            field.moveCaretToEnd()
        }
        field.placeholderAttributedString = NSAttributedString(
            string: model.tokens.isEmpty ? "People, albums, places, dates" : "",
            attributes: [.foregroundColor: Theme.muted, .font: Self.font])
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        let model: SearchModel

        init(model: SearchModel) {
            self.model = model
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            model.textDidChange(field.stringValue)
        }

        /// A page that appears below the open panel (⌘K in the importer), or a click on the panel, takes the keyboard:
        /// take it back.
        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = notification.object as? PanelTextField else { return }
            DispatchQueue.main.async { [model] in
                if model.isOpen, field.currentEditor() == nil { field.takeKeyboard(selectingAll: false) }
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveDown(_:)): move(by: 1)
            case #selector(NSResponder.moveUp(_:)): move(by: -1)
            case #selector(NSResponder.insertNewline(_:)): model.openHighlighted()
            case #selector(NSResponder.insertTab(_:)): model.addHighlighted()
            case #selector(NSResponder.insertBacktab(_:)): break
            case #selector(NSResponder.deleteBackward(_:)): return textView.string.isEmpty && model.removeLastToken()
            case #selector(NSResponder.cancelOperation(_:)): model.close()
            default: return false
            }
            return true
        }

        private func move(by step: Int) {
            model.moveHighlight(by: step)
            if let row = model.highlightedRow {
                AccessibilityNotification.Announcement("\(row.title), \(row.count)").post()
            }
        }
    }
}

final class PanelTextField: NSTextField {
    override class var cellClass: AnyClass? {
        get { PanelTextFieldCell.self }
        set {}
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { takeKeyboard(selectingAll: true) }
    }

    func takeKeyboard(selectingAll: Bool) {
        window?.makeFirstResponder(self)
        if !selectingAll { moveCaretToEnd() }
    }

    func moveCaretToEnd() {
        guard let editor = currentEditor() else { return }
        editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0)
    }
}

/// Has its own field editor, because the caret and the selection are black and white. The window's
/// field editor is shared with every other field.
private final class PanelTextFieldCell: NSTextFieldCell {
    private let editor: NSTextView = {
        let editor = NSTextView(frame: .zero)
        editor.isFieldEditor = true
        return editor
    }()

    override func fieldEditor(for controlView: NSView) -> NSTextView? { editor }

    override func setUpFieldEditorAttributes(_ textObj: NSText) -> NSText {
        let text = super.setUpFieldEditorAttributes(textObj)
        if let editor = text as? NSTextView {
            editor.insertionPointColor = Theme.ink
            editor.selectedTextAttributes = [.backgroundColor: NSColor(white: 0.5, alpha: 0.45)]
        }
        return text
    }
}
