import RollEngine
import SwiftUI

/// Removes the ready files from a place with a delete lock, with a key the user pastes: two fields, Access key and Secret key, and Remove.
/// The key goes to the engine for this one call. This view keeps it only in its fields and clears them after the
/// call; the app never saves it.
struct OVHRemovalSheet: View {
    var engine: any RollEngineAPI
    var status: OVHRemovalStatus
    /// "Cloud copy 2".
    var place: String
    /// Called when the sheet closes, with the result of a removal that ran (nil when cancelled).
    var close: (OVHRemovalResult?) -> Void

    @State private var accessKey = ""
    @State private var secretKey = ""
    @State private var running = false
    @State private var result: OVHRemovalResult?
    @State private var failure: String?

    var body: some View {
        ZStack {
            Color.rollBackground.opacity(0.72)
                .contentShape(Rectangle())
                .onTapGesture {}
            VStack(alignment: .leading, spacing: 0) {
                Text(RecentlyDeletedTexts.removalTitle(status, from: place))
                    .font(.system(size: 22, weight: .bold))
                    .tracking(-0.5)
                    .foregroundStyle(Color.rollInk)
                    .padding(.bottom, 8)
                Text(RecentlyDeletedTexts.removalMessage)
                    .rollText()
                    .foregroundStyle(Color.rollMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 18)
                if let result {
                    line(RecentlyDeletedTexts.removalResult(result))
                    HStack {
                        Spacer()
                        Button("Done") { close(result) }
                            .buttonStyle(.roll(.primary))
                            .keyboardShortcut(.defaultAction)
                    }
                } else {
                    fields
                }
            }
            .padding(24)
            .frame(width: 420, alignment: .leading)
            .rollPanel()
        }
        .onDisappear {
            accessKey = ""
            secretKey = ""
        }
    }

    @ViewBuilder private var fields: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Access key", text: $accessKey)
                .rollField(onPanel: true)
                .accessibilityLabel("Access key")
            SecureField("Secret key", text: $secretKey)
                .rollField(onPanel: true)
                .accessibilityLabel("Secret key")
        }
        .disabled(running)
        .padding(.bottom, 18)
        if let failure { line(failure) }
        HStack(spacing: 8) {
            if running { ProgressView().controlSize(.small) }
            Spacer()
            Button("Cancel") { close(nil) }
                .buttonStyle(.roll(.plain, onPanel: true))
                .keyboardShortcut(.cancelAction)
                .disabled(running)
            Button("Remove") { remove() }
                .buttonStyle(.roll(.primary))
                .keyboardShortcut(.defaultAction)
                .disabled(running || accessKey.trimmingCharacters(in: .whitespaces).isEmpty || secretKey.isEmpty)
        }
    }

    private func line(_ text: String) -> some View {
        Text(text)
            .rollText()
            .foregroundStyle(Color.rollInk)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 18)
    }

    private func remove() {
        let key = accessKey
        let secret = secretKey
        let engine = engine
        running = true
        failure = nil
        Task {
            do {
                result = try await engine.removeFromOVH(accessKeyID: key, secret: secret)
            } catch {
                failure = error.localizedDescription
            }
            // The key is not kept after the call.
            accessKey = ""
            secretKey = ""
            running = false
        }
    }
}
