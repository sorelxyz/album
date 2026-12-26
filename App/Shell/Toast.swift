import SwiftUI

/// How much of a message's time is left. It can stand still, and goes on from there. Pure, for tests.
struct ToastClock: Equatable {
    /// The whole time of the message.
    let seconds: TimeInterval
    /// What was left when the clock started last.
    private var rest: TimeInterval
    /// Nil while the clock stands still.
    private var start: Date?

    init(seconds: TimeInterval, now: Date) {
        (self.seconds, rest, start) = (seconds, seconds, now)
    }

    var stands: Bool { start == nil }

    func left(at now: Date) -> TimeInterval {
        guard let start else { return rest }
        return min(rest, max(0, rest - now.timeIntervalSince(start)))
    }

    /// 1 when the message comes, 0 when it goes.
    func part(at now: Date) -> Double { left(at: now) / seconds }

    mutating func stop(at now: Date) {
        (rest, start) = (left(at: now), nil)
    }

    mutating func goOn(at now: Date) {
        if stands { start = now }
    }
}

/// One short message at the bottom of the window, with an optional Undo or another word to click. A new one takes the
/// place of the last.
@MainActor
@Observable
final class ToastCenter {
    struct Toast: Identifiable {
        let id = UUID()
        let shownAt = ContinuousClock.now
        var text: String
        var undo: (@MainActor () -> Void)?
        var action: Action?
        /// It is about the last step of the open photo's edit.
        var isAboutEdit = false
    }

    /// A word such as "Show in Finder"; ⌘Z does not press it.
    struct Action {
        var title: String
        var run: @MainActor () -> Void
    }

    private(set) var current: Toast?
    /// The time of `current`: the message goes when it is over, and the ring around the Undo arrow shows it.
    private(set) var clock: ToastClock?
    @ObservationIgnored private var timer: Task<Void, Never>?
    /// A message with an Undo comes: ⌘Z is about that now, and about nothing from before (`PasteHistory`).
    @ObservationIgnored var onUndo: (@MainActor () -> Void)?

    /// How long a message stays: longer when there is something to click.
    static func seconds(hasButton: Bool) -> TimeInterval { hasButton ? 7 : 4.2 }

    func show(_ text: String, action: Action? = nil, isAboutEdit: Bool = false, undo: (@MainActor () -> Void)? = nil) {
        let toast = Toast(text: text, undo: undo, action: action, isAboutEdit: isAboutEdit)
        current = toast
        clock = ToastClock(seconds: Self.seconds(hasButton: undo != nil || action != nil), now: .now)
        if undo != nil { onUndo?() }
        AccessibilityNotification.Announcement(undo == nil ? text : "\(text). Command Z takes it back.").post()
        waitForTheEnd()
    }

    func dismiss() {
        timer?.cancel()
        (current, clock) = (nil, nil)
    }

    /// The pointer is on the message: its time stands still, so nobody has to hurry with a click.
    func hover(_ inside: Bool) {
        if inside { clock?.stop(at: .now) } else { clock?.goOn(at: .now) }
        waitForTheEnd()
    }

    private func waitForTheEnd() {
        timer?.cancel()
        guard let clock, !clock.stands, let id = current?.id else { return }
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(clock.left(at: .now)))
            guard !Task.isCancelled, self?.current?.id == id else { return }
            self?.dismiss()
        }
    }

    /// The edit has a newer step, which ⌘Z takes back now. Other messages stay: they are the only way back for what they say.
    func dismissEdit() {
        if current?.isAboutEdit == true { dismiss() }
    }

    /// ⌘Z is about the message, unless the open photo changed after it came: then it is about that change. The arrow of the
    /// message works all the time. (A step of the photo ends a message about its edit, see `dismissEdit`.)
    func takesCommandZ(open edit: EditPanelModel?) -> Bool {
        guard let current, current.undo != nil else { return false }
        return current.isAboutEdit || edit?.changed(after: current.shownAt) != true
    }

    /// Runs the Undo of the message that is shown. False when there is none.
    @discardableResult
    func undo() -> Bool {
        guard let action = current?.undo else { return false }
        dismiss()
        action()
        return true
    }
}

struct ToastView: View {
    var center: ToastCenter

    static let height: CGFloat = 50

    var body: some View {
        ZStack {
            if let toast = center.current {
                capsule(toast)
                    .id(toast.id)
                    .transition(.asymmetric(
                        insertion: .opacity.animation(Motion.appear.animation),
                        removal: .opacity.animation(Motion.vanish.animation)))
            }
        }
    }

    private func capsule(_ toast: ToastCenter.Toast) -> some View {
        // The words of an error can be longer than the window: they get two lines, and all of them are in the tooltip.
        let isLong = toast.text.count > 60
        return HStack(spacing: 0) {
            Text(toast.text)
                .fontWeight(.semibold)
                .monospacedDigit()
                .lineLimit(isLong ? 2 : 1)
                .frame(width: isLong ? 440 : nil, alignment: .leading)
                .help(isLong ? toast.text : "")
                .padding(.trailing, toast.undo != nil ? 12 : toast.action != nil ? 18 : 24)
            if let action = toast.action {
                Button(action.title) { press(toast) { center.dismiss(); action.run() } }
                    .buttonStyle(ToastButtonStyle())
                    .padding(.trailing, 7)
            }
            if toast.undo != nil {
                ToastUndo(clock: center.clock) { press(toast) { center.undo() } }
            }
        }
        .font(.system(size: 13.5))
        .foregroundStyle(Color.rollOnInk)
        .padding(.leading, 24)
        .frame(height: Self.height)
        .fixedSize()
        .background(Capsule().fill(Color.rollInk))
        .onHover { inside in press(toast) { center.hover(inside) } }
        .accessibilityElement(children: .contain)
    }

    /// Not for a message that fades already: the next one can be there, with another Undo.
    private func press(_ toast: ToastCenter.Toast, _ action: () -> Void) {
        if center.current?.id == toast.id { action() }
    }
}

/// The round end of a message with Undo: the arrow, and a ring around it that runs out with the time of the message.
private struct ToastUndo: View {
    var clock: ToastClock?
    var action: () -> Void

    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduced

    var body: some View {
        Button(action: action) {
            GlyphIcon(.undo, size: 19)
                .frame(width: ToastView.height, height: ToastView.height)
                .background(Circle().inset(by: 9).fill(Color.rollOnInk.opacity(hovering ? 0.18 : 0)))
                .overlay { ring }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .animation(Motion.touch.animation, value: hovering)
        .help("Undo (⌘Z)")
        .accessibilityLabel("Undo")
    }

    /// With less motion it goes on once in a second.
    private var ring: some View {
        TimelineView(.animation(minimumInterval: reduced ? 1 : 1 / 30, paused: clock?.stands ?? true)) { context in
            let circle = Circle().inset(by: 5.5), left = clock?.part(at: context.date) ?? 0
            ZStack {
                circle.stroke(lineWidth: 2.6).opacity(0.24)
                circle.trim(from: 1 - left, to: 1).stroke(lineWidth: 2.6).rotationEffect(.degrees(-90))
            }
        }
        .accessibilityHidden(true)
    }
}

/// "Show in Finder" at the end of a message.
private struct ToastButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Label(configuration: configuration) }

    private struct Label: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .fontWeight(.semibold)
                .padding(.horizontal, 15)
                .frame(height: 36)
                .background(Capsule().fill(Color.rollOnInk.opacity(hovering || configuration.isPressed ? 0.27 : 0.17)))
                .contentShape(Capsule())
                .onHover { hovering = $0 }
                .animation(Motion.touch.animation, value: hovering)
        }
    }
}
