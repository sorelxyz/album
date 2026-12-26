import SwiftUI

/// Centred text for an empty screen: a short bold line and a muted hint.
struct EmptyState: View {
    var title: String
    var message: String?

    var body: some View {
        VStack(spacing: 6) {
            Text(title)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Color.rollInk)
            if let message {
                Text(message)
                    .font(.system(size: 14))
                    .foregroundStyle(Color.rollMuted)
            }
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
