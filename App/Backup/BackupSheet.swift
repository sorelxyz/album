import SwiftUI

/// A question over the backup page: a flat panel with a title, a text and its buttons at the bottom right. The page
/// behind it is pale and takes no clicks.
struct BackupSheet<Content: View, Buttons: View>: View {
    var title: String
    @ViewBuilder var content: Content
    @ViewBuilder var buttons: Buttons

    var body: some View {
        ZStack {
            Color.rollBackground.opacity(0.72)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture {}
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(.system(size: 20, weight: .bold))
                    .tracking(-0.4)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 8)
                    .accessibilityAddTraits(.isHeader)
                VStack(alignment: .leading, spacing: 14) { content }
                    .rollText()
                    .monospacedDigit()
                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    buttons
                }
                .padding(.top, 22)
            }
            .foregroundStyle(Color.rollInk)
            .padding(24)
            .frame(width: 440, alignment: .leading)
            .rollPanel()
        }
        .transition(.opacity)
    }
}

/// A paragraph of a sheet.
struct SheetText: View {
    var text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).fixedSize(horizontal: false, vertical: true)
    }
}

/// The label of a button whose work runs: a small spinner before the words.
struct BusyLabel: View {
    var title: String
    var busy: Bool

    var body: some View {
        HStack(spacing: 8) {
            if busy { ProgressView().controlSize(.small).tint(Color.rollOnInk) }
            Text(title)
        }
    }
}
