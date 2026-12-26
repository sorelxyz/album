import SwiftUI

/// What the circle in the sidebar draws: the ring of the backup, or a disc with a tick when everything is safe. The disc is
/// black only for the moment in which that became true. Pure, for tests.
struct SafeCircle: Equatable {
    enum Look: Equatable {
        case ring, black, pale
    }

    private(set) var look = Look.ring
    /// The disc is pale after its black moment, and not at once.
    private(set) var fades = false
    /// Something was not safe since the app knows the state: only then "everything is safe" is news.
    private var wasNotSafe = false

    /// How long the disc is black.
    static let moment: TimeInterval = 2

    mutating func follow(_ words: BackupWords) {
        guard words.isAllSafe else {
            look = .ring
            // An engine that does not answer says nothing about the photos.
            if words.state != .unknown { wasNotSafe = true }
            return
        }
        guard look == .ring else { return }
        (look, fades) = (wasNotSafe ? .black : .pale, false)
        wasNotSafe = false
    }

    /// The moment is over.
    mutating func rest() {
        if look == .black { (look, fades) = (.pale, true) }
    }
}

extension ShellState {
    func followBackup(_ words: BackupWords) {
        var next = circle
        next.follow(words)
        guard next != circle else { return }
        circle = next
        safeTimer?.cancel()
        guard next.look == .black else { return }
        safeTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(SafeCircle.moment * Motion.slowness))
            guard !Task.isCancelled else { return }
            self?.circle.rest()
        }
    }
}

/// The backup state as a circle: the part that is done is ink. A short mark says that it waits or needs the user. When
/// everything is safe, the ring grows inwards to a disc with a tick (`SafeCircle`).
struct BackupCircle: View {
    var words: BackupWords?
    var safe = SafeCircle()
    var size: CGFloat = 26

    @Environment(\.accessibilityReduceMotion) private var reduced
    private var look: SafeCircle.Look { safe.look }

    var body: some View {
        ZStack {
            drawing
                // With less motion the disc does not grow: it fades in over the ring.
                .id(reduced && look != .ring)
                .transition(.opacity)
            mark
        }
        .animation(Motion.appear.animation, value: words?.state)
        .animation(reduced ? Motion.appear.animation : nil, value: look == .ring)
        .frame(width: size, height: size)
    }

    private var drawing: some View {
        let line = size * 2.7 / 24, width = size * 21.3 / 24
        // The disc has the colour of the ring, so the ink part of the ring must not show on it.
        let done = look == .pale ? 0 : words?.fraction ?? 0
        return ZStack {
            Circle()
                .strokeBorder(look == .black ? Color.rollInk : .rollFill2, lineWidth: look == .ring ? line : width / 2)
                .animation(change, value: look)
            Circle()
                .inset(by: line / 2)
                .trim(from: 0, to: done)
                .stroke(Color.rollInk, style: StrokeStyle(lineWidth: line, lineCap: .butt))
                .rotationEffect(.degrees(-90))
                .animation(reduced || look == .pale ? nil : Motion.move.animation, value: done)
            TickShape()
                .trim(from: 0, to: look == .ring ? 0 : 1)
                .stroke(
                    look == .black ? Color.rollOnInk : .rollMuted,
                    style: StrokeStyle(lineWidth: size * 2.2 / 26, lineCap: .round, lineJoin: .round))
                // No dot of the round ends before the first line.
                .opacity(look == .ring ? 0 : 1)
                .animation(tickChange, value: look)
        }
        .frame(width: width, height: width)
    }

    /// The disc grows, and its black ends slowly. Without a black moment it is there at once.
    private var change: Animation? {
        switch look {
        case .ring: reduced ? nil : Motion.move.animation
        case .black: reduced ? nil : Motion.open.animation
        case .pale: safe.fades ? (reduced ? Motion.appear : Motion.slow).animation : nil
        }
    }

    private var tickChange: Animation? {
        switch look {
        case .ring: reduced ? nil : Motion.vanish.animation
        // The disc is under it by then.
        case .black: change?.delay(Motion.touch.duration)
        case .pale: change
        }
    }

    @ViewBuilder
    private var mark: some View {
        Group {
            switch words?.state {
            case .attention:
                VStack(spacing: size * 0.06) {
                    Capsule().frame(width: size * 0.09, height: size * 0.22)
                    Circle().frame(width: size * 0.1, height: size * 0.1)
                }
            case .paused:
                HStack(spacing: size * 0.075) {
                    Capsule().frame(width: size * 0.08, height: size * 0.24)
                    Capsule().frame(width: size * 0.08, height: size * 0.24)
                }
            default: EmptyView()
            }
        }
        .foregroundStyle(Color.rollInk)
        .transition(.opacity)
    }
}

/// The tick of the disc, in the box of the circle.
private struct TickShape: Shape {
    nonisolated func path(in rect: CGRect) -> Path {
        // In the 26 pt box of the icon; the disc is 23.1 pt of it.
        let unit = rect.width / 23.1
        func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.midX + (x - 13) * unit, y: rect.midY + (y - 13) * unit)
        }
        return Path { path in
            path.move(to: point(8.5, 13.4))
            path.addLine(to: point(11.6, 16.5))
            path.addLine(to: point(17.5, 9.9))
        }
    }
}
