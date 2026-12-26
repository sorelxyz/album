import RollEngine
import SwiftUI

/// The bar above the page of a Mac that only shows the library: which Mac uses it, since when, and "Use this Mac again".
struct InactiveMacBar: View {
    var recovery: RecoveryCenter
    /// The text can take more than one line: the window gives the bar this much room.
    var heightChanged: (CGFloat) -> Void

    var body: some View {
        if let keys = recovery.keys {
            HStack(spacing: 16) {
                Text(RecoveryTexts.inactiveBar(keys))
                    .rollText()
                    .foregroundStyle(Color.rollInk)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button(keys.movedFromAnotherMac ? "Use this Mac" : "Use this Mac again") { recovery.useThisMac() }
                    .buttonStyle(.roll(small: true, onPanel: true))
                    .fixedSize()
            }
            .padding(.leading, 18)
            .padding(.trailing, 12)
            .padding(.vertical, 11)
            .rollPanel()
            .padding(EdgeInsets(top: 0, leading: Theme.pageLeading, bottom: 14, trailing: Theme.pageTrailing))
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heightChanged($0) }
            .frame(maxHeight: .infinity, alignment: .top)
            .accessibilityElement(children: .contain)
        }
    }
}

/// The question before "Use this Mac again": what happens to the other Mac, and what does not come over. A second one when no place
/// gives the newer work of the other Mac: its safe answer is to try again.
struct TakeOverSheet: View {
    var recovery: RecoveryCenter

    var body: some View {
        if let takeOver = recovery.takeOver, let keys = recovery.keys {
            BackupSheet(title: takeOver.missing == nil ? "Use the library on this Mac again?" : RecoveryTexts.missingWorkTitle) {
                ForEach(takeOver.missing.map(RecoveryTexts.missingWork) ?? RecoveryTexts.takeOverParagraphs(keys), id: \.self) {
                    SheetText($0)
                }
                if let problem = takeOver.problem { WarningNote(text: problem) }
                if takeOver.isWorking {
                    SheetText("Album gets the library from your backup. This can take some minutes.")
                        .foregroundStyle(Color.rollMuted)
                }
            } buttons: {
                Button("Cancel") { recovery.closeTakeOver() }
                    .buttonStyle(.roll(.plain, onPanel: true))
                    .keyboardShortcut(.cancelAction)
                    .disabled(takeOver.isWorking)
                if takeOver.missing != nil {
                    Button("Go on without it") { Task { await recovery.confirmTakeOver(withoutNewerWork: true) } }
                        .buttonStyle(.roll(onPanel: true))
                        .disabled(takeOver.isWorking)
                }
                Button { Task { await recovery.confirmTakeOver() } } label: {
                    BusyLabel(title: takeOver.missing == nil ? "Use this Mac again" : "Try again", busy: takeOver.isWorking)
                }
                .buttonStyle(.roll(.primary))
                .keyboardShortcut(.defaultAction)
                .disabled(takeOver.isWorking)
            }
        }
    }
}
