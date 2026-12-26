import AppKit
import SwiftUI

extension EnvironmentValues {
    /// A number that changes now does it in one step, so its digits roll. Not while something is dragged.
    @Entry var numbersRoll = false
}

/// The number at the end of a slider's row. A click makes a field of it, with the same digits in the same place and all of
/// them selected. Return, Tab and a click elsewhere take the value, Esc leaves it as it was.
struct EditSliderNumber: View {
    /// What VoiceOver says.
    var name: String
    var number: EditNumber
    var value: Double
    /// In place of the number: "As shot".
    var rest: String?
    var isSet: Bool
    var isDragged: Bool
    /// The text of the open field; nil: it is closed.
    @Binding var typed: String?
    var set: (Double) -> Void
    var reset: () -> Void
    var editing: (Bool) -> Void

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.numbersRoll) private var numbersRoll
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var digits: String { typed ?? rest ?? number.digits(value) }
    private var unit: String { typed == nil && rest != nil ? "" : number.unit }

    var body: some View {
        let isOpen = typed != nil, rolls = numbersRoll && !isDragged && !reduceMotion
        HStack(spacing: 0) {
            // While it is open the digits are those of the field. This text keeps their room.
            digits(rolls: rolls).opacity(isOpen ? 0 : 1)
            Text(unit)
        }
        .monospacedDigit()
        .foregroundStyle(isOpen ? Color.rollOnInk : isSet || hovering && isEnabled ? .rollInk : .rollMuted)
        .background {
            Capsule()
                .fill(isOpen ? Color.rollInk : hovering && isEnabled ? .rollFill : .clear)
                .frame(height: EditNumberView.height)
                .padding(.horizontal, -EditNumberView.sides)
        }
        .overlay {
            EditNumberField(
                name: name, number: number, value: value, text: rest ?? number.text(value), isSet: isSet, isEnabled: isEnabled,
                typed: $typed, set: set, reset: reset, editing: editing)
                .frame(height: EditNumberView.height)
                .padding(.horizontal, -EditNumberView.sides)
        }
        .onHover { hovering = $0 }
        .pointerStyle(isEnabled ? .horizontalText : nil)
        .help("Type a number")
    }

    private func digits(rolls: Bool) -> some View {
        Text(digits)
            .contentTransition(rolls ? .numericText(value: value) : .identity)
            .animation(rolls ? Motion.move.animation : nil, value: digits)
    }
}

/// AppKit, so that the field opens with the press of the button, and the keys come here before the text gets them.
private struct EditNumberField: NSViewRepresentable {
    var name: String
    var number: EditNumber
    var value: Double
    var text: String
    var isSet: Bool
    var isEnabled: Bool
    @Binding var typed: String?
    var set: (Double) -> Void
    var reset: () -> Void
    var editing: (Bool) -> Void

    func makeNSView(context: Context) -> EditNumberView { EditNumberView(row) }
    func updateNSView(_ view: EditNumberView, context: Context) { view.row = row }
    static func dismantleNSView(_ view: EditNumberView, coordinator: ()) { view.leave() }

    private var row: EditNumberView.Row {
        EditNumberView.Row(
            name: name, number: number, value: value, text: text, isSet: isSet, isEnabled: isEnabled,
            show: { typed = $0 }, set: set, reset: reset, editing: editing)
    }
}

final class EditNumberView: NSView, NSTextFieldDelegate {
    struct Row {
        var name: String
        var number: EditNumber
        var value: Double
        var text: String
        var isSet: Bool
        var isEnabled: Bool
        /// The text of the field; nil: it closes.
        var show: (String?) -> Void
        var set: (Double) -> Void
        var reset: () -> Void
        var editing: (Bool) -> Void
    }

    static let height: CGFloat = 22
    /// The ground is so much wider than the text, at each side.
    static let sides: CGFloat = 8
    /// Room for every number, so that the text never scrolls in the field.
    private static let fieldWidth: CGFloat = 110
    private static let longest = 14

    var row: Row
    /// The row as it was when the field opened. The entry is for this photo and this mask, whatever the row shows by then.
    private var opened: Row?
    private var entry: EditNumberEntry?
    /// ↑ or ↓ changed the photo already.
    private var hasStepped = false
    private var field: NSTextField?
    private var monitor: Any?
    /// What had the keyboard before.
    private weak var returnsTo: NSResponder?

    init(_ row: Row) {
        self.row = row
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    // MARK: Begin and end

    override func mouseDown(with event: NSEvent) { begin() }

    private func begin() {
        guard row.isEnabled, entry == nil, let window else { return }
        // Without the mouse (VoiceOver) another number can still be open.
        ((window.firstResponder as? NSText)?.delegate as? EntryField)?.owner?.end(takesValue: true)
        let responder = window.firstResponder
        let entry = EditNumberEntry(number: row.number, value: row.value), field = EntryField()
        (field.stringValue, field.delegate) = (entry.text, self)
        field.setAccessibilityLabel(row.name)
        addSubview(field)
        place(field)
        guard window.makeFirstResponder(field) else { return field.removeFromSuperview() }
        returnsTo = responder is NSText ? nil : responder
        (self.entry, self.field, opened, hasStepped) = (entry, field, row, false)
        field.currentEditor()?.selectAll(nil)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.mouseWentDown(event) }
            return event
        }
        row.show(entry.text)
    }

    /// Before the click does anything: what it changes, or the photo that it goes to, comes after the value.
    private func mouseWentDown(_ event: NSEvent) {
        if event.window === window, bounds.contains(convert(event.locationInWindow, from: nil)) { return }
        end(takesValue: true)
    }

    private func end(takesValue: Bool, givesKeysBack: Bool = true) {
        guard let entry, let opened else { return }
        let hadStepped = hasStepped, value = takesValue ? entry.end() : nil
        close(givesKeysBack: givesKeysBack)
        if let value {
            if !hadStepped { opened.editing(true) }
            opened.set(value)
        } else if !takesValue, hadStepped {
            if opened.isSet { opened.set(opened.value) } else { opened.reset() }
        }
        if value != nil || hadStepped { opened.editing(false) }
        opened.show(nil)
    }

    /// The photo, the mask or the panel goes away under the field. Nothing of the text is taken: it may be half a number.
    func leave() {
        guard let opened else { return }
        let hadStepped = hasStepped
        close(givesKeysBack: true)
        if hadStepped { opened.editing(false) }
    }

    private func close(givesKeysBack: Bool) {
        (entry, opened, hasStepped) = (nil, nil, false)
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard let field else { return }
        self.field = nil
        guard givesKeysBack else {
            // The window is in the middle of it.
            field.isHidden = true
            DispatchQueue.main.async { field.removeFromSuperview() }
            return
        }
        let before = returnsTo as? NSView
        window?.makeFirstResponder(before?.window === window ? before : page)
        field.removeFromSuperview()
    }

    /// The page around the panel has the keys of the photo. When another field had the keyboard, or nothing, it gets it. The
    /// importer has no such view: there the window has the keys.
    private var page: NSView? { sequence(first: self as NSView, next: \.superview).first { $0 is PhotoKeyView } }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow !== window { leave() }
    }

    // MARK: Keys

    func controlTextDidChange(_ notification: Notification) {
        guard let field else { return }
        entry?.text = field.stringValue
        opened?.show(String(field.stringValue.suffix(Self.longest)))
    }

    /// Something else took the keyboard.
    func controlTextDidEndEditing(_ notification: Notification) { end(takesValue: true, givesKeysBack: false) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): end(takesValue: true)
        case #selector(NSResponder.cancelOperation(_:)): end(takesValue: false)
        case #selector(NSResponder.insertTab(_:)): goOn(by: 1)
        case #selector(NSResponder.insertBacktab(_:)): goOn(by: -1)
        case #selector(NSResponder.moveUp(_:)): step(by: 1)
        case #selector(NSResponder.moveDown(_:)): step(by: -1)
        case #selector(NSResponder.moveUpAndModifySelection(_:)): step(by: 10)
        case #selector(NSResponder.moveDownAndModifySelection(_:)): step(by: -10)
        default: return false
        }
        return true
    }

    private func step(by steps: Int) {
        guard let opened, let field, let value = entry?.step(by: steps) else { return }
        if !hasStepped { opened.editing(true) }
        hasStepped = true
        opened.set(value)
        field.stringValue = entry?.text ?? ""
        field.currentEditor()?.selectAll(nil)
        opened.show(field.stringValue)
    }

    /// Tab: the next number of the panel, from the top to the bottom. After the last one the entry is over.
    private func goOn(by step: Int) {
        let numbers = window?.contentView.map(Self.numbers) ?? []
        let index = numbers.firstIndex { $0 === self }.map { $0 + step }
        end(takesValue: true)
        guard let index, numbers.indices.contains(index) else { return }
        numbers[index].begin()
        // With room for the headline that stays at the top, and for the slider under the number.
        numbers[index].scrollToVisible(numbers[index].bounds.insetBy(dx: 0, dy: -60))
    }

    private static func numbers(in view: NSView) -> [EditNumberView] {
        func all(_ view: NSView) -> [EditNumberView] {
            guard !view.isHidden else { return [] }
            return (view as? EditNumberView).map { $0.row.isEnabled ? [$0] : [] } ?? view.subviews.flatMap(all)
        }
        return all(view).map { ($0, $0.convert($0.bounds, to: nil).midY) }.sorted { $0.1 > $1.1 }.map(\.0)
    }

    // MARK: Place

    override func layout() {
        super.layout()
        if let field { place(field) }
    }

    /// The digits of the field lie on those of the text, before the unit.
    private func place(_ field: NSTextField) {
        let unit = (row.number.unit as NSString).size(withAttributes: [.font: EntryField.digits]).width
        let height = field.intrinsicContentSize.height
        field.frame = CGRect(
            x: bounds.maxX - Self.sides - unit + EntryField.inset - Self.fieldWidth, y: ((bounds.height - height) / 2).rounded(),
            width: Self.fieldWidth, height: height)
    }

    // MARK: VoiceOver

    /// Open, the field itself is the element.
    override func isAccessibilityElement() -> Bool { entry == nil }
    override func accessibilityRole() -> NSAccessibility.Role? { .textField }
    override func accessibilityLabel() -> String? { row.name }
    override func accessibilityHelp() -> String? { "Type a number" }
    override func accessibilityValue() -> Any? { row.text }
    override func isAccessibilityEnabled() -> Bool { row.isEnabled }

    override func setAccessibilityValue(_ value: Any?) {
        guard row.isEnabled, let value = (value as? String).flatMap(row.number.value(of:)) else { return }
        row.editing(true)
        row.set(value)
        row.editing(false)
    }

    override func accessibilityPerformPress() -> Bool {
        begin()
        return entry != nil
    }
}

/// White on black while it is open. It has an editor of its own: the one of the window is shared with every other field.
private final class EntryField: NSTextField {
    static let digits = NSFont.monospacedDigitSystemFont(ofSize: Theme.fontSize, weight: .regular)
    /// The text of a field starts so far from its edge.
    static let inset: CGFloat = 2

    override class var cellClass: AnyClass? {
        get { Cell.self }
        set {}
    }

    init() {
        super.init(frame: .zero)
        isBordered = false
        drawsBackground = false
        focusRingType = .none
        font = Self.digits
        textColor = Theme.onInk
        alignment = .right
        cell?.isScrollable = true
        cell?.wraps = false
    }

    var owner: EditNumberView? { superview as? EditNumberView }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    private final class Cell: NSTextFieldCell {
        private let editor: NSTextView = {
            let editor = NSTextView(frame: .zero)
            editor.isFieldEditor = true
            return editor
        }()

        override func fieldEditor(for controlView: NSView) -> NSTextView? { editor }

        override func setUpFieldEditorAttributes(_ textObj: NSText) -> NSText {
            let text = super.setUpFieldEditorAttributes(textObj)
            if let editor = text as? NSTextView {
                editor.insertionPointColor = Theme.onInk
                editor.selectedTextAttributes = [
                    .backgroundColor: Theme.onInk.withAlphaComponent(0.34), .foregroundColor: Theme.onInk,
                ]
            }
            return text
        }
    }
}
