import RollEngine
import SwiftUI

/// The paper key, once: in groups to read and to write down, and the check of its last six characters in the same place.
/// `StartFlow` and `RecoveryOverlay` say when the page can close: never without the check.
struct PaperKeyPage: View {
    @Bindable var model: KeysSetupModel
    var kit: RecoveryKit
    /// Return in the field.
    var submit: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reducesMotion

    var body: some View {
        let groups = PaperKeyGroups(kit.recoveryIdentityBech32)
        VStack(spacing: 0) {
            Text(groups.start)
                .font(.system(size: 15, weight: .medium, design: .monospaced))
                .foregroundStyle(Color.rollMuted)
                .padding(.bottom, 14)
            // The key is wide: in a narrow window the letters are smaller, and a line never breaks.
            ViewThatFits(in: .horizontal) {
                lines(groups, size: 31)
                lines(groups, size: 27)
                lines(groups, size: 22)
            }
            note.padding(.top, 22)
        }
        .background {
            if !model.asksForTheEnd { CopyKey(help: "Copy the paper key") { model.copyPaperKey() } }
        }
        .animation(Motion.move.animation(reduced: reducesMotion), value: model.asksForTheEnd)
    }

    static func head(print: @escaping () -> Void) -> StartHead {
        StartHead(title: "And a spare key, for paper", line: [
            .text("It opens the same backup if you forget the passphrase. "),
            .link("Print it", help: "Print the paper key with its QR code", open: print),
            .text(" or write it down, you see it only this once."),
        ])
    }

    static let isWritten = "It’s on paper"

    /// The page does not close, but the key can be read again.
    static func showAgain(_ model: KeysSetupModel) -> StartButton {
        StartButton(title: "Show the whole key", help: "Show the last six characters again", isOn: !model.working) { model.showTheEnd() }
    }

    private func lines(_ groups: PaperKeyGroups, size: CGFloat) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(groups.lines.enumerated()), id: \.offset) { row, line in
                let isLastLine = row == groups.lines.count - 1
                HStack(spacing: size * 0.58) {
                    ForEach(Array(line.enumerated()), id: \.offset) { index, group in
                        if isLastLine, index == line.count - 1 {
                            LastGroup(model: model, text: group, size: size, submit: submit)
                        } else {
                            Text(group)
                        }
                    }
                }
                .frame(height: size * 1.74)
            }
        }
        .font(.system(size: size, weight: .semibold, design: .monospaced))
        .foregroundStyle(Color.rollInk)
        .fixedSize()
        .accessibilityElement(children: model.asksForTheEnd ? .contain : .ignore)
        .accessibilityLabel(model.asksForTheEnd ? "The last six characters are hidden" : Self.spoken(kit.recoveryIdentityBech32))
    }

    /// Letter by letter, as somebody writes it down.
    private static func spoken(_ key: String) -> String { "Paper key: " + key.map(String.init).joined(separator: " ") }

    @ViewBuilder private var note: some View {
        if let error = model.error {
            WarningNote(text: error).fixedSize(horizontal: true, vertical: false)
        } else {
            HStack(spacing: 8) {
                if model.working { ProgressView().controlSize(.small) }
                Text(hint)
            }
            .font(.system(size: 15))
            .foregroundStyle(Color.rollMuted)
            .multilineTextAlignment(.center)
            .frame(minHeight: 22)
        }
    }

    private var hint: String {
        if !model.asksForTheEnd {
            return "Keep it away from this Mac. If you lose the passphrase and this key, nobody can open the backup."
        }
        if model.endIsRight { return "Right. Put the paper where you keep your passport." }
        return model.typedSuffix.count == RecoveryConfirmation.length
            ? "Not the same as on the paper." : "Type the last six characters from your paper."
    }
}

extension KeysSetupModel {
    /// The sheet with the key, its QR code and how to use it.
    func printPaperKey() {
        guard case .recovery(let kit) = step else { return }
        let sheet = RecoveryKeyText.sheet(kit: kit, created: created)
        RecoveryKeyPrinter.print(text: sheet.text, qr: sheet.qr)
    }
}

/// The paper key of new keys made in the settings, over the whole window: no sidebar and no way out until the person confirms the
/// key. Quitting asks first (see `AppDelegate`).
struct RecoveryOverlay: View {
    var model: KeysSetupModel
    var engine: any RollEngineAPI

    var body: some View {
        StartPage(
            head: PaperKeyPage.head { model.printPaperKey() }, page: 0,
            leading: model.asksForTheEnd ? PaperKeyPage.showAgain(model) : nil, primary: primary
        ) { _ in
            if case .recovery(let kit) = model.step { PaperKeyPage(model: model, kit: kit, submit: confirm) }
        }
    }

    private var primary: StartButton {
        guard model.asksForTheEnd else { return StartButton(title: PaperKeyPage.isWritten, isOn: !model.working) { model.askForTheEnd() } }
        return StartButton(title: "Continue", isOn: model.endIsRight && !model.working, action: confirm)
    }

    private func confirm() { Task { await model.confirmKeys(engine: engine) } }
}

/// The last six characters: letters, or six boxes with what the person types.
private struct LastGroup: View {
    @Bindable var model: KeysSetupModel
    var text: String
    var size: CGFloat
    var submit: () -> Void

    @FocusState private var isFocused: Bool

    /// Letters and digits only, as on the paper.
    private var typed: Binding<String> {
        Binding(get: { model.typedSuffix }) { new in
            model.typedSuffix = String(new.uppercased().filter { !$0.isWhitespace }.prefix(RecoveryConfirmation.length))
        }
    }

    var body: some View {
        if model.asksForTheEnd {
            boxes
                .background(alignment: .leading) {
                    // The boxes show the text; the field behind them only takes the keys.
                    TextField("", text: typed)
                        .textFieldStyle(.plain)
                        .foregroundStyle(.clear)
                        .tint(.clear)
                        .font(.system(size: 4))
                        .frame(width: size * 0.7)
                        .focused($isFocused)
                        .exactTyping(isFocused)
                        .onSubmit(submit)
                        .accessibilityLabel("Last six characters")
                }
                .contentShape(Rectangle())
                .onTapGesture { isFocused = true }
                .onAppear { isFocused = true }
                .help("Type the last six characters from your paper")
        } else {
            Text(text)
        }
    }

    private var boxes: some View {
        let letters = Array(model.typedSuffix)
        return HStack(spacing: 3) {
            ForEach(0..<RecoveryConfirmation.length, id: \.self) { index in
                Text(index < letters.count ? String(letters[index]) : " ")
                    .frame(width: size * 0.94, height: size * 1.35)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(index == letters.count && isFocused ? Color.rollFill2 : .rollFill))
            }
        }
        .accessibilityHidden(true)
    }
}
