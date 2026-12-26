import SwiftUI

/// What stands beside an icon of the sidebar while the pointer is on it: its word, or the words of the circle.
struct SidebarTip: Equatable, Identifiable {
    enum Words: Equatable {
        case name(String, count: Int = 0)
        /// They change while they are out.
        case backup
    }

    var words: Words
    /// The middle of the icon, from the top of the window.
    var y: CGFloat

    /// The icon that it is about.
    var id: String {
        switch words {
        case .name(let name, _): name
        case .backup: ""
        }
    }

    /// How long the pointer is on an icon before the first word comes. With one out already, the next comes at once.
    static let wait = Duration.milliseconds(300)
    /// A word stays for this long after the pointer leaves, for its way to the next icon; the words of the circle a little
    /// longer, so that the pointer can move onto them.
    var stays: Duration { .milliseconds(words == .backup ? 220 : 120) }
}

extension ShellState {
    /// The pointer is on the icon of this tip, or on the tip.
    func point(at next: SidebarTip) {
        pointed = next
        guard tip == nil else {
            tipTimer?.cancel()
            tip = next
            return
        }
        changeTip(to: next, after: SidebarTip.wait)
    }

    /// The pointer left the icon of this tip. It can be on the next one already.
    func leave(_ old: SidebarTip) {
        guard pointed?.id == old.id else { return }
        pointed = nil
        changeTip(to: nil, after: old.stays)
    }

    /// At once: the icons moved, or the sidebar went.
    func hideTip() {
        tipTimer?.cancel()
        (pointed, tip) = (nil, nil)
    }

    private func changeTip(to next: SidebarTip?, after wait: Duration) {
        tipTimer?.cancel()
        tipTimer = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled else { return }
            self?.tip = next
        }
    }
}

/// The one label beside the icons. It goes from icon to icon, and only its words change. For the circle it says how many of
/// how many, how long, and has one action.
struct SidebarTipView: View {
    var environment: AppEnvironment

    @Environment(\.accessibilityReduceMotion) private var reduced
    private static let bridge: CGFloat = 10

    var body: some View {
        let tip = environment.shell.tip
        ZStack(alignment: .topLeading) {
            if let tip {
                label(tip)
                    // Its middle is on the line of the icon.
                    .fixedSize()
                    .frame(height: 0)
                    .offset(x: SidebarLayout.tipLeading(open: environment.shell.showsOpenSidebar) - Self.bridge, y: tip.y)
                    // With less motion it does not go: a new one fades in at the next icon.
                    .id(reduced ? tip.id : "")
                    .transition(.asymmetric(
                        insertion: .opacity.animation(Motion.appear.animation),
                        removal: .opacity.animation(Motion.vanish.animation)))
            }
        }
        .animation(reduced ? nil : Motion.move.animation, value: tip?.id)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func label(_ tip: SidebarTip) -> some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous), shell = environment.shell
        return ZStack(alignment: .leading) {
            words(tip)
                .id(tip.id)
                .transition(.opacity.animation(Motion.touch.animation))
        }
        .foregroundStyle(Color.rollOnInk)
        .background(shape.fill(Color.rollInk))
        .clipShape(shape)
        // New words go with the label, and do not wait where it will be.
        .geometryGroup()
        // A bridge over the gap, so that the pointer can go from the circle to the words.
        .padding(.leading, Self.bridge)
        .contentShape(Rectangle())
        .onHover { $0 ? shell.point(at: tip) : shell.leave(tip) }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { shell.tipFrame = $0 }
        .allowsHitTesting(tip.words == .backup)
        // VoiceOver has the words at the icon.
        .accessibilityHidden(tip.words != .backup)
    }

    @ViewBuilder
    private func words(_ tip: SidebarTip) -> some View {
        switch tip.words {
        case .name(let name, let count):
            HStack(spacing: 6) {
                Text(name)
                if count > 0 { Text(count.formatted()).monospacedDigit().opacity(0.6) }
            }
            .modifier(TipLine())
        case .backup:
            CircleTip(environment: environment, words: environment.backupWords)
        }
    }
}

/// It lies over the whole window, and a hosting view takes every click in its bounds: here only the words of the circle do.
final class SidebarTipHost: NSHostingView<SidebarTipView> {
    override func hitTest(_ point: NSPoint) -> NSView? {
        let shell = rootView.environment.shell
        guard shell.tip?.words == .backup, shell.tipFrame.contains(convert(point, from: superview)) else { return nil }
        return super.hitTest(point)
    }
}

/// A label with one line.
private struct TipLine: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.system(size: 13.5, weight: .medium))
            .fixedSize()
            .padding(.horizontal, 13)
            .frame(height: 30)
    }
}

/// The words next to the circle: how many of how many, how long, and one action.
struct CircleTip: View {
    var environment: AppEnvironment
    var words: BackupWords
    @State private var busy = false

    var body: some View {
        if words.detail == nil, words.action == nil {
            Text(words.title).monospacedDigit().modifier(TipLine())
        } else {
            VStack(alignment: .leading, spacing: 1) {
                Text(words.title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .monospacedDigit()
                    .fixedSize()
                if let detail = words.detail {
                    Text(detail)
                        .font(.system(size: 13.5))
                        .opacity(0.6)
                        .monospacedDigit()
                        // A fixed width: with a largest one, the label has the height of one line.
                        .frame(width: detail.count < 46 ? nil : 300, alignment: .leading)
                        .fixedSize()
                }
                if let action = words.action {
                    Button { perform(action) } label: {
                        Text(Self.title(action)).font(.system(size: 13.5, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                    .padding(.top, 7)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    static func title(_ action: BackupWords.Action) -> String {
        switch action {
        case .pause: "Pause"
        case .goOn: "Go on"
        case .tryAgain: "Try again"
        }
    }

    private func perform(_ action: BackupWords.Action) {
        let engine = environment.engine, toasts = environment.toasts
        let ids = environment.status?.destinations.map(\.id) ?? []
        busy = true
        Task {
            do {
                switch action {
                case .pause: try await engine.setUploadsPaused(true)
                case .goOn: try await engine.setUploadsPaused(false)
                // The engine first reads again each password that the keychain refused.
                case .tryAgain: for id in ids { _ = try await engine.testDestination(id: id) }
                }
            } catch {
                toasts.show(error.localizedDescription)
            }
            busy = false
        }
    }
}
