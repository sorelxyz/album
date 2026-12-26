import RollEngine
import SwiftUI

/// One value to copy: the link, or its password.
struct ShareLinkRow: View {
    var label: String
    var value: String
    var copy: () -> Void

    @State private var isCopied = false

    var body: some View {
        HStack(spacing: 8) {
            Text(value)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .rollField(onPanel: true)
                .accessibilityLabel("\(label), \(value)")
            Button {
                copy()
                isCopied = true
            } label: {
                // Both words, so the button keeps its width.
                ZStack {
                    Text("Copied").opacity(isCopied ? 1 : 0)
                    Text("Copy").opacity(isCopied ? 0 : 1)
                }
            }
            .buttonStyle(.roll(onPanel: true))
            .accessibilityLabel(isCopied ? "\(label) copied" : "Copy \(label.lowercased())")
        }
        .task(id: isCopied) {
            guard isCopied else { return }
            try? await Task.sleep(for: .seconds(2))
            isCopied = false
        }
    }
}

/// What the link does now, with a thin bar while files go up.
struct ShareStatusLine: View {
    var share: ShareSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if case .failed = share.state {
                WarningNote(text: words)
            } else {
                Text(words)
                    .rollText()
                    .monospacedDigit()
                    .foregroundStyle(Color.rollMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if case .preparing(let done, let total) = share.state { bar(Double(done) / Double(max(1, total))) }
        }
        .accessibilityElement(children: .combine)
    }

    private var words: String {
        ShareTexts.progress(share) ?? "Shared"
    }

    private func bar(_ part: Double) -> some View {
        GeometryReader { proxy in
            Capsule().fill(Color.rollFill2)
                .overlay(alignment: .leading) {
                    Capsule().fill(Color.rollInk).frame(width: max(4, proxy.size.width * part))
                }
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }
}

/// The small mark of an album that has a link.
struct ShareMark: View {
    var share: ShareSummary?
    var size: CGFloat = 14

    var body: some View {
        if let share {
            let mark = ShareTexts.mark(share)
            GlyphIcon(.link, size: size)
                .help(ShareTexts.status(share))
                .accessibilityElement()
                .accessibilityLabel(mark.prefix(1).uppercased() + mark.dropFirst())
        }
    }
}

/// The items of an album's context menu, in the sidebar and on the albums page.
struct AlbumMenu: View {
    var environment: AppEnvironment
    var album: String
    var open: () -> Void

    var body: some View {
        let sharing = environment.sharing
        Button("Open", action: open)
        Divider()
        if let share = sharing.share(album: album) {
            Button("Show link…") { sharing.open(album: album) }
            if share.state != .stopping {
                Button("Copy link") { sharing.copyLink(share) }
                Button("Stop sharing…") { sharing.open(album: album, asksToStop: true) }
            }
        } else {
            Button("Share…") { sharing.open(album: album) }
        }
    }
}

/// "Share" at the right of the top bar on an album's page. A shared album says so, and how many changes the link misses.
struct AlbumActions: View {
    var environment: AppEnvironment
    var album: String

    var body: some View {
        let share = environment.sharing.share(album: album)
        Button { environment.sharing.open(album: album) } label: {
            HStack(spacing: 6) {
                GlyphIcon(.link, size: 16)
                Text(Self.title(share))
            }
        }
        .buttonStyle(.roll(.plain))
        .help(share.map { ShareTexts.status($0) } ?? "Make a link to this album")
        .opacity(environment.albums.contains { $0.name == album } ? 1 : 0)
    }

    static func title(_ share: ShareSummary?) -> String {
        guard let share else { return "Share" }
        switch share.state {
        case .ready:
            // The list of the link waits for a backup place.
            guard share.waits == nil else { return "Shared, not up to date" }
            return share.changesSince > 0 ? "Shared, \(Formats.count(share.changesSince, "change"))" : "Shared"
        case .preparing(let done, let total): return "Sharing \(done.formatted()) of \(total.formatted())"
        case .stopping: return ShareTexts.stopWord(share)
        case .failed: return share.isOpen ? "Shared, not up to date" : share.mayBeOpen ? "Maybe shared" : "Not shared yet"
        }
    }
}
