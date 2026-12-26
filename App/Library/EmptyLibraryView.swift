import SwiftUI

/// The library before its first photo: the logo, alone in the middle, and where the photos come from.
struct EmptyLibraryView: View {
    nonisolated static let title = "Your first photos go here"
    nonisolated static let message = "Put in a card, or drop photos on this window."

    var body: some View {
        VStack(spacing: 0) {
            LogoRing(size: 280, turns: true)
                .padding(.bottom, 34)
            Text(Self.title)
                .font(.system(size: 34, weight: .bold))
                .tracking(-1.2)
                .foregroundStyle(Color.rollInk)
                .padding(.bottom, 8)
                .accessibilityAddTraits(.isHeader)
            Text(Self.message)
                .font(.system(size: 16))
                .foregroundStyle(Color.rollMuted)
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
