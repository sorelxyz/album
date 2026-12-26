import SwiftUI

/// Play or pause, the elapsed time, the scrubber, the total time and mute: white on a black capsule.
struct VideoBar: View {
    static let height: CGFloat = 36
    static let maxWidth: CGFloat = 520
    static let padding: CGFloat = 8
    static let button: CGFloat = 28

    var playback: VideoPlayback

    var body: some View {
        HStack(spacing: 8) {
            button(
                playback.phase == .playing ? Icons.pauseVideo : Icons.play,
                help: playback.phase == .playing ? "Pause (Space)" : "Play (Space)") { playback.toggle() }
            Text(VideoTexts.elapsed(playback.time, of: playback.duration))
            VideoScrubber(playback: playback)
            Text(Formats.duration(playback.duration))
            button(
                playback.isMuted ? Icons.soundOff : Icons.soundOn,
                help: playback.isMuted ? "Turn sound on" : "Turn sound off") { playback.toggleMute() }
        }
        .font(.system(size: 12.5))
        .monospacedDigit()
        .lineLimit(1)
        .foregroundStyle(.white)
        .padding(.horizontal, Self.padding)
        .frame(height: Self.height)
        .frame(maxWidth: Self.maxWidth)
        .background(Capsule().fill(.black.opacity(0.6)))
        // A click between the controls is not a click on the video.
        .contentShape(Capsule())
        .onTapGesture {}
    }

    private func button(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 13))
                .frame(width: Self.button, height: Self.height)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// A line with a knob; a click or a drag moves the video there.
private struct VideoScrubber: View {
    static let knob: CGFloat = 11

    var playback: VideoPlayback

    var body: some View {
        GeometryReader { proxy in
            let travel = max(1, proxy.size.width - Self.knob)
            let share = playback.duration > 0 ? min(max(playback.time / playback.duration, 0), 1) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.3)).frame(height: 3)
                Capsule().fill(.white).frame(width: share * travel + Self.knob / 2, height: 3)
                Circle().fill(.white).frame(width: Self.knob, height: Self.knob).offset(x: share * travel)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        playback.bar.isHeld = true
                        playback.scrub(to: (drag.location.x - Self.knob / 2) / travel * playback.duration)
                    }
                    .onEnded { _ in
                        playback.bar.isHeld = false
                        playback.endScrub()
                    })
        }
        .accessibilityElement()
        .accessibilityLabel("Position")
        .accessibilityValue(VideoTexts.elapsed(playback.time, of: playback.duration))
        .accessibilityAdjustableAction { direction in
            playback.scrub(to: playback.time + (direction == .increment ? 5 : -5))
            playback.endScrub()
        }
    }
}

/// When the bar shows: while the pointer moves over the picture. It goes when the pointer rests on a playing video, and
/// stays while the scrubber is held.
struct VideoBarVisibility: Equatable {
    /// How long the pointer rests before the bar goes.
    static let rest: Duration = .seconds(2.5)

    private(set) var isOver = false
    private(set) var isResting = false
    /// Counts the moves; the wait for a rest starts again with each.
    private(set) var moves = 0
    var isHeld = false

    mutating func pointerMoved() {
        isOver = true
        isResting = false
        moves += 1
    }

    mutating func pointerLeft() { isOver = false }
    mutating func pointerRests() { isResting = true }

    /// - Parameter always: VoiceOver has no pointer.
    func isVisible(isPlaying: Bool, always: Bool = false) -> Bool {
        always || isHeld || (isOver && !(isResting && isPlaying))
    }
}
