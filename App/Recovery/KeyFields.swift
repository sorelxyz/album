import RollEngine
import SwiftUI

/// A field for a passphrase or a paper key: dots, and the text itself with the eye. A paper key is long, so the open text
/// wraps and has letters of one width.
struct KeyField: View {
    var label: String
    var prompt: String
    @Binding var text: String
    /// The user can type at once when the page opens.
    var takesKeyboard = false
    /// On a page of its own: a big round field.
    var isLarge = false
    var submit: () -> Void

    @State private var isShown = DevLaunchOptions.recoveryState == .paper
    /// The eye puts another field in the place of this one, and that one takes the keys.
    @State private var wasSwitched = false
    @FocusState private var isFocused: Bool

    var body: some View {
        Group {
            if isShown {
                field(TextField(prompt, text: $text, axis: .vertical)
                    .lineLimit(1...4)
                    .padding(.vertical, isLarge ? 14 : 8)
                    .font(.system(size: isLarge ? 15 : 13, design: .monospaced)))
            } else {
                field(SecureField(prompt, text: $text))
            }
        }
        .focused($isFocused)
        .exactTyping(isFocused)
        .onSubmit(submit)
        .accessibilityLabel(label)
        .takesFocus($isFocused, when: takesKeyboard || wasSwitched, again: isShown)
        .overlay(alignment: .topTrailing) {
            Button {
                isFocused = false
                isShown.toggle()
                wasSwitched = true
            } label: {
                GlyphIcon(isShown ? .eyeoff : .eye, size: 18)
                    .foregroundStyle(Color.rollMuted)
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
                    .padding(isLarge ? 11 : 0)
            }
            .buttonStyle(.plain)
            .help(isShown ? "Hide what you typed" : "Show what you typed")
            .accessibilityLabel(isShown ? "Hide what you typed" : "Show what you typed")
        }
    }

    @ViewBuilder private func field(_ field: some View) -> some View {
        if isLarge {
            field
                .textFieldStyle(.plain)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(Color.rollInk)
                .padding(.leading, 24)
                .padding(.trailing, 56)
                .frame(minHeight: 56)
                .background(RoundedRectangle(cornerRadius: 28, style: .continuous).fill(Color.rollFill))
        } else {
            field.padding(.trailing, 26).rollField()
        }
    }
}

/// A big key field with its name above it, for a page with two of them.
struct LabelledKeyField: View {
    var label: String
    var prompt: String?
    @Binding var text: String
    var takesKeyboard = false
    var submit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.system(size: 13.5, weight: .medium)).foregroundStyle(Color.rollInk).padding(.leading, 24)
            KeyField(label: label, prompt: prompt ?? label, text: $text, takesKeyboard: takesKeyboard, isLarge: true, submit: submit)
        }
    }
}

/// The one field for either key, and the second one when the backup needs both. Under them: what the app sees in the field,
/// or what went wrong.
struct KeyFields: View {
    @Binding var typed: TypedKeys
    var problem: String?
    var isWorking = false
    var takesKeyboard = false
    var isLarge = false
    var submit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: isLarge ? 14 : 10) {
            if isLarge {
                large
            } else {
                small
            }
            if let hint = typed.hint {
                Text(hint)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.rollMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, isLarge ? 24 : 132)
            }
            if let problem { WarningNote(text: problem) }
        }
        .disabled(isWorking)
    }

    /// With one field, the field itself says what it takes.
    private var firstPrompt: String { typed.needsBoth ? typed.firstLabel : "Passphrase or paper key" }

    @ViewBuilder private var small: some View {
        FormRow(label: typed.firstLabel) {
            KeyField(label: firstPrompt, prompt: firstPrompt, text: $typed.first, takesKeyboard: takesKeyboard, submit: submit)
        }
        if typed.needsBoth {
            FormRow(label: typed.secondLabel) {
                KeyField(label: typed.secondLabel, prompt: typed.secondLabel, text: $typed.second, submit: submit)
            }
        }
    }

    @ViewBuilder private var large: some View {
        if typed.needsBoth {
            LabelledKeyField(label: typed.firstLabel, text: $typed.first, takesKeyboard: takesKeyboard, submit: submit)
            LabelledKeyField(label: typed.secondLabel, text: $typed.second, submit: submit)
        } else {
            KeyField(
                label: firstPrompt, prompt: firstPrompt, text: $typed.first, takesKeyboard: takesKeyboard, isLarge: true, submit: submit)
        }
    }
}
