import AppKit
import SwiftUI

/// The controls of a video in a one-up view: the play mark on the poster, the loading label, the bar while the pointer is
/// over the picture, and the sentence when it does not play. A click on the video plays and pauses.
///
/// Plain on purpose: white on one flat black fill.
struct VideoStage: View {
    var playback: VideoPlayback
    /// The size of the poster: the picture's shape, where clicks play and pause.
    var posterSize: CGSize?
    /// The distance of the bar from the bottom of the picture.
    var barInset: CGFloat

    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var showsBar: Bool {
        playback.showsVideo && playback.bar.isVisible(isPlaying: playback.phase == .playing, always: voiceOver)
    }

    var body: some View {
        ZStack {
            clickArea
                .overlay(alignment: .bottom) {
                    VideoBar(playback: playback)
                        .padding(.horizontal, 12)
                        .padding(.bottom, barInset)
                        .opacity(showsBar ? 1 : 0)
                        .allowsHitTesting(showsBar)
                        .accessibilityHidden(!showsBar)
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: showsBar)
                }
                .onContinuousHover { phase in
                    if case .active = phase { playback.bar.pointerMoved() } else { playback.bar.pointerLeft() }
                }
                .task(id: playback.bar.moves) {
                    try? await Task.sleep(for: VideoBarVisibility.rest)
                    if !Task.isCancelled { playback.bar.pointerRests() }
                }
            switch playback.phase {
            case .poster:
                GlyphIcon(.play, size: 26)
                    .foregroundStyle(Color(white: 0.067))
                    .frame(width: 64, height: 64)
                    .background(Circle().fill(.white))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            case .gettingFile, .opening:
                VideoLoadingLabel(text: VideoTexts.loading(playback.phase, origin: playback.item?.origin))
                    .allowsHitTesting(false)
            case .failed(let problem):
                VideoProblemView(problem: problem) { playback.toggle() }
            case .playing, .paused:
                EmptyView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: playback.item?.id) {
            guard DevLaunchOptions.videoPlays, playback.phase == .poster else { return }
            playback.toggle()
            playback.bar.isHeld = true
        }
    }

    private var clickArea: some View {
        Button {
            // The second click of a double-click would stop what the first one started.
            if let event = NSApp.currentEvent, event.type == .leftMouseUp, event.clickCount > 1 { return }
            playback.toggle()
        } label: {
            Color.clear.contentShape(Rectangle())
        }
        .buttonStyle(ClearButtonStyle())
        .focusable(false)
        .aspectRatio(aspect, contentMode: .fit)
        .accessibilityLabel(playback.phase == .playing ? "Pause video" : "Play video")
    }

    /// No look of its own, also while pressed.
    private struct ClearButtonStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View { configuration.label }
    }

    /// The part of a stage of `size` that the bar takes, from the top. The bar lies on the picture, which can be lower
    /// than the stage. Without a poster the picture is a square.
    static func barStrip(in size: CGSize, posterSize: CGSize?, barInset: CGFloat) -> ClosedRange<CGFloat> {
        let aspect = posterSize.flatMap { $0.width > 0 && $0.height > 0 ? $0.width / $0.height : nil } ?? 1
        let height = min(size.height, size.width / aspect)
        let bottom = (size.height + height) / 2 - barInset
        return (bottom - VideoBar.height)...bottom
    }

    private var aspect: CGFloat? {
        guard let posterSize, posterSize.width > 0, posterSize.height > 0 else { return nil }
        return posterSize.width / posterSize.height
    }
}

extension CGImage {
    var size: CGSize { CGSize(width: width, height: height) }
}

// MARK: - Loading and problems

/// "Opening the video", only when it takes a moment: a file on this Mac opens before it shows.
private struct VideoLoadingLabel: View {
    var text: String
    @State private var isVisible = false

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text).font(.system(size: 13.5))
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Capsule().fill(.black.opacity(0.6)))
        .opacity(isVisible ? 1 : 0)
        .task {
            try? await Task.sleep(for: .milliseconds(300))
            isVisible = true
        }
    }
}

/// One sentence about what happened and what to do, with the button that does it.
private struct VideoProblemView: View {
    var problem: VideoProblem
    var tryAgain: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Text(VideoTexts.message(problem))
                .font(.system(size: 13.5))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                switch problem {
                case .notPlayable(let url):
                    let app = OtherVideoApp.find(for: url)
                    button("Open in \(app.name)") { app.open(url) }
                case .notAllowed:
                    button("Open System Settings") { NSWorkspace.shared.open(OtherVideoApp.privacySettingsURL) }
                    button("Try again", action: tryAgain)
                default:
                    button("Try again", action: tryAgain)
                }
            }
        }
        .foregroundStyle(.white)
        .padding(20)
        .frame(maxWidth: 360)
        .background(RoundedRectangle(cornerRadius: Theme.radiusPanel, style: .continuous).fill(.black.opacity(0.75)))
        .contentShape(Rectangle())
        .onTapGesture {}
        .padding(12)
    }

    private func button(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.black)
                .padding(.horizontal, 15)
                .frame(height: 32)
                .background(Capsule().fill(.white))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .focusable(false)
    }
}
