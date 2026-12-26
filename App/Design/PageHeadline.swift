import SwiftUI

/// The big headline of a page, with a muted text on the same baseline ("December 2026  Bucharest").
struct PageHeadline: View {
    var title: String
    var detail: String = ""
    /// A way to a part of the page further down ("12 new faces").
    var link: (title: String, open: () -> Void)?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(title)
                .font(.system(size: 30, weight: .bold))
                .tracking(-1.05)
                .lineLimit(1)
                .foregroundStyle(Color.rollInk)
                .layoutPriority(1)
                .accessibilityAddTraits(.isHeader)
            if !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 13.5))
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundStyle(Color.rollMuted)
            }
            if let link {
                Button(action: link.open) {
                    Text(link.title)
                        .font(.system(size: 13.5, weight: .medium))
                        .monospacedDigit()
                        .lineLimit(1)
                        .foregroundStyle(Color.rollInk)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, Theme.pageLeading)
        .padding(.trailing, Theme.pageTrailing)
        .padding(.bottom, 13)
    }
}
