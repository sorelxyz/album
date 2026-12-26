import AppKit
import RollEngine
import SwiftUI

/// "Allow Roll in Login Items to start backups." with a button that opens System Settings →
/// General → Login Items. It checks the helper again when the app becomes active and every few
/// seconds, and goes away once the helper is enabled.
struct HelperApprovalBanner: View {
    var environment: AppEnvironment

    static let text = "Allow Album in Login Items to start backups."

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: Icons.warning)
                .font(.system(size: 12, weight: .semibold))
            Text(Self.text)
                .font(.system(size: 13))
            Button("Open Login Items") { EngineSelection.openLoginItems() }
                .buttonStyle(.roll(.primary, small: true))
        }
        .foregroundStyle(Color.rollInk)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .rollPanel()
        .task {
            // Approval happens in System Settings: look again until the helper is enabled, then wait for its
            // answer before the banner goes (the first run decides only on the helper's own setup).
            while !Task.isCancelled, environment.helperNeedsApproval {
                if EngineSelection.helperState() == .enabled {
                    if let client = environment.engine as? XPCEngineClient {
                        let repair = HelperRepair(agent: LiveHelperAgent(client: client))
                        await HelperLaunchCheck.approved(
                            environment: environment, waitForAnswer: { await repair.waitForAnswer() },
                            restartHelper: { await repair.agent.restart() })
                    } else {
                        environment.helperNeedsApproval = false
                        environment.refreshSetup()
                    }
                    break
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }
}

/// Why the engine could not start, at the bottom of the window. Nothing is imported, backed up or
/// deleted while it shows.
struct EngineFailureBanner: View {
    var reason: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: Icons.warning)
                .font(.system(size: 12, weight: .semibold))
            Text(reason)
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .foregroundStyle(Color.rollInk)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .rollPanel()
    }
}
