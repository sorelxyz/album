import AppKit
import SwiftUI

/// The passphrase of new keys: six random words on tiles, or one field for the person's own. What stands here is what the engine
/// gets (`KeysSetupModel.passphrase`). In the first run and in the settings.
struct PassphraseEditor: View {
    @Bindable var model: KeysSetupModel
    /// Return in the field.
    var submit: () -> Void = {}

    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        VStack(spacing: 18) {
            if model.usesOwn {
                OwnPassphraseField(model: model, submit: submit)
            } else {
                tiles
            }
            note
        }
        .disabled(model.working)
        .onAppear { model.showWords() }
    }

    private var tiles: some View {
        VStack(spacing: 12) {
            ForEach(0..<2, id: \.self) { row in
                HStack(spacing: 12) {
                    ForEach(0..<3, id: \.self) { column in
                        let index = row * 3 + column
                        if model.words.indices.contains(index) {
                            WordTile(number: index + 1, word: model.words[index]) {
                                withAnimation(Motion.move.animation(reduced: reducesMotion)) { model.replaceWord(at: index) }
                            }
                        }
                    }
                }
            }
        }
        .background { CopyKey(help: "Copy the six words") { model.copyWords() } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Your passphrase")
    }

    @ViewBuilder private var note: some View {
        let problem = model.usesOwn && !model.own.isEmpty ? model.problem : nil
        if let error = model.error {
            WarningNote(text: error).fixedSize(horizontal: true, vertical: false)
        } else if let problem, problem != .tooShort {
            WarningNote(text: PassphraseRules.message(problem)).fixedSize(horizontal: true, vertical: false)
        } else {
            Text(model.advice)
                .font(.system(size: 15))
                .foregroundStyle(Color.rollMuted)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension StartHead {
    /// The passphrase page, for the tiles or for the own one.
    @MainActor static func ofWords(_ model: KeysSetupModel) -> StartHead {
        guard model.usesOwn else {
            return StartHead(title: "This is your passphrase", line: [
                .text("It opens the backup on another Mac. Click a word to change it, or "),
                .link("use your own", help: "Type your own passphrase") { model.useOwn() }, .text("."),
            ])
        }
        let rule = "At least \(PassphraseRules.minimumLength) characters."
        return StartHead(title: "Choose a passphrase", line: model.hasNoList ? [.text(rule)] : [
            .text(rule + " Or go "),
            .link("back to the random one", help: "Use the six random words") { model.useWords() }, .text("."),
        ])
    }
}

/// One word. A click rolls in another one.
private struct WordTile: View {
    var number: Int
    var word: String
    var change: () -> Void

    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        Button(action: change) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("\(number)").font(.system(size: 14)).monospacedDigit()
                    Spacer(minLength: 0)
                    GlyphIcon(.again, size: 17).opacity(hovering ? 1 : 0)
                }
                .foregroundStyle(Color.rollMuted)
                Spacer(minLength: 0)
                ZStack(alignment: .leading) {
                    Text(word)
                        .font(.system(size: 28, weight: .bold))
                        .tracking(-0.84)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .foregroundStyle(Color.rollInk)
                        .id(word)
                        .transition(reducesMotion ? .opacity : .asymmetric(
                            insertion: .move(edge: .bottom).combined(with: .opacity),
                            removal: .move(edge: .top).combined(with: .opacity)))
                }
                .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 36, alignment: .leading)
                .clipped()
            }
            .padding(EdgeInsets(top: 15, leading: 20, bottom: 13, trailing: 18))
            .frame(maxWidth: 226, minHeight: 118, maxHeight: 118)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(hovering ? Color.rollFill2 : .rollFill))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(Motion.touch.animation, value: hovering)
        .help("Click for another word. ⌘C copies all six.")
        .accessibilityLabel("Word \(number), \(word)")
        .accessibilityHint("Takes another word")
    }
}

/// The person's own passphrase, typed once where everybody can read it, with how many characters are missing.
private struct OwnPassphraseField: View {
    @Bindable var model: KeysSetupModel
    var submit: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        let missing = PassphraseRules.missing(model.own)
        HStack(spacing: 12) {
            TextField("Your own passphrase", text: $model.own)
                .textFieldStyle(.plain)
                .font(.system(size: 25, weight: .semibold))
                .tracking(-0.55)
                .foregroundStyle(Color.rollInk)
                .focused($isFocused)
                .exactTyping(isFocused)
                .onSubmit(submit)
                .accessibilityLabel("Your own passphrase")
            Group {
                if missing > 0 {
                    Text("\(missing) more").font(.system(size: 15)).monospacedDigit().foregroundStyle(Color.rollMuted)
                } else if model.problem == nil {
                    GlyphIcon(.tick, size: 22).foregroundStyle(Color.rollInk)
                        .accessibilityElement()
                        .accessibilityLabel("Long enough")
                }
            }
            .transition(.opacity)
            .animation(Motion.touch.animation, value: missing > 0)
        }
        .padding(.horizontal, 34)
        .frame(maxWidth: 740, minHeight: 80, maxHeight: 80)
        .background(Capsule().fill(Color.rollFill))
        .onAppear { isFocused = true }
    }
}

/// ⌘C for something that is no selected text. It takes no space.
struct CopyKey: View {
    var help: String
    var copy: () -> Void

    var body: some View {
        Button(help, action: copy)
            .keyboardShortcut("c", modifiers: .command)
            .opacity(0)
            .accessibilityHidden(true)
    }
}

extension View {
    /// macOS can turn a typed quote or two hyphens into other characters. A passphrase typed like that would not open anything in
    /// a field of dots, where macOS does not do it.
    func exactTyping(_ isFocused: Bool) -> some View {
        autocorrectionDisabled()
            .onChange(of: isFocused, initial: true) {
                guard isFocused else { return }
                // The text editor of the window comes to the field after the focus.
                Task { @MainActor in ExactTyping.apply(to: NSApp.keyWindow?.firstResponder) }
            }
    }
}

@MainActor
enum ExactTyping {
    static func apply(to responder: NSResponder?) {
        guard let editor = responder as? NSTextView else { return }
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.isAutomaticTextReplacementEnabled = false
        editor.isAutomaticSpellingCorrectionEnabled = false
    }
}
