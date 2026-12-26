import RollCore
import RollEngine
import SwiftUI

/// The one bar of the backup page: how many photos are in both clouds, in one, and only on this Mac. While files are copied
/// from a card it is the copy. Pure, for tests.
///
/// The whole and the first part are the numbers of the headline and of the circle in the sidebar (`BackupWords`); the
/// catalog only splits the rest. So the bar never says something else than they do.
struct BackupBar: Equatable {
    enum Tone: Equatable {
        case ink, middle, pale

        /// How much of the ink is there.
        var opacity: Double {
            switch self {
            case .ink: 1
            case .middle: 0.42
            case .pale: 0.13
            }
        }
    }

    struct Part: Equatable {
        var count: Int
        var words: String
        var tone: Tone
    }

    /// Only parts with photos.
    var parts: [Part]
    var total: Int { parts.reduce(0) { $0 + $1.count } }

    /// Where photos are, as the catalog says it.
    struct Counts: Equatable, Sendable {
        var inBothClouds = 0
        var inOneCloud = 0
        var onlyOnThisMac = 0
    }

    /// Nil without anything to count.
    static func make(
        words: BackupWords, progress: BackupProgress, importProgress: ImportProgress?, library: Counts, libraryCount: Int,
        recovery: RecoveryStatus = .idle
    ) -> BackupBar? {
        let counts: [Part]
        switch words.state {
        case .unknown: return nil
        case .bringingBack, .attention where recovery.phase != .idle, .paused where recovery.phase != .idle:
            guard case .fillingIn(let done, let total) = recovery.phase else { return nil }
            counts = [
                Part(count: min(done, total), words: "on this Mac", tone: .ink),
                Part(count: max(0, total - done), words: "to come back", tone: .pale),
            ]
        case .copying:
            guard let importProgress else { return nil }
            let copied = min(importProgress.copied, importProgress.total)
            counts = [
                Part(count: copied, words: "on this Mac", tone: .ink),
                Part(count: importProgress.total - copied, words: "to copy", tone: .pale),
            ]
        case .safe:
            let waits = min(recovery.waiting.count, libraryCount)
            counts = clouds(libraryCount - waits, 0, 0) + [Part(count: waits, words: "without a file", tone: .pale)]
        case .uploading, .paused, .onePlace, .attention:
            guard progress.filesTotal > 0 else {
                // The catalog counts a photo without any backup as on this Mac; one that waits for its file is not.
                let waits = min(recovery.waiting.count, library.onlyOnThisMac + library.inOneCloud)
                let fromMac = min(waits, library.onlyOnThisMac)
                counts = clouds(library.inBothClouds, library.inOneCloud - (waits - fromMac), library.onlyOnThisMac - fromMac)
                    + [Part(count: waits, words: "without a file", tone: .pale)]
                break
            }
            let both = min(progress.filesSafe, progress.filesTotal)
            let one = min(library.inOneCloud, progress.filesTotal - both)
            counts = clouds(both, one, progress.filesTotal - both - one)
        }
        let parts = counts.filter { $0.count > 0 }
        return parts.isEmpty ? nil : BackupBar(parts: parts)
    }

    private static func clouds(_ both: Int, _ one: Int, _ mac: Int) -> [Part] {
        [
            Part(count: both, words: "in both backups", tone: .ink),
            Part(count: one, words: "in one backup", tone: .middle),
            Part(count: mac, words: "only on this Mac", tone: .pale),
        ]
    }

    /// "109", and "All 312" when every photo is in this part.
    func number(_ part: Part) -> String {
        parts.count == 1 && part.count > 1 ? "All \(part.count.formatted())" : part.count.formatted()
    }
}

/// The bar and its counts. Under the pointer the counts make room for the places and their bytes.
struct BackupBarView: View {
    var bar: BackupBar
    /// "Cloud copy 1", "1.2 GB of 11.5 GB".
    var places: [(name: String, line: String)]
    @State private var hovering = DevLaunchOptions.hoversBackupBar
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 14) {
            GeometryReader { proxy in
                let gap = 3.0
                let room = max(0, proxy.size.width - gap * Double(bar.parts.count - 1))
                HStack(spacing: gap) {
                    ForEach(bar.parts, id: \.words) { part in
                        Rectangle()
                            .fill(Color.rollInk.opacity(part.tone.opacity))
                            // A few photos of many are still a line that one can see.
                            .frame(width: max(3, room * Double(part.count) / Double(max(bar.total, 1))))
                    }
                }
                .frame(width: proxy.size.width, alignment: .leading)
                .clipShape(Capsule())
                .animation(reduceMotion ? nil : .easeOut(duration: 0.4), value: bar)
            }
            .frame(height: 12)
            legend
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(height: 18)
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(bar.parts.map { "\(bar.number($0)) \($0.words)" }.joined(separator: ", "))
        .accessibilityValue(places.map { "\($0.name): \($0.line)" }.joined(separator: ", "))
    }

    private var legend: some View {
        ViewThatFits(in: .horizontal) {
            legend(gap: 30, places)
            legend(gap: 14, places)
            // In the smallest window there is room for the two clouds.
            legend(gap: 14, places.suffix(2))
        }
    }

    private func legend(gap: CGFloat, _ places: [(name: String, line: String)]) -> some View {
        HStack(spacing: gap) {
            if hovering {
                ForEach(places, id: \.name) { place in
                    words(place.name, place.line)
                }
            } else {
                ForEach(bar.parts, id: \.words) { part in
                    HStack(spacing: 8) {
                        Circle().fill(Color.rollInk.opacity(part.tone.opacity)).frame(width: 10, height: 10)
                        words(bar.number(part), part.words)
                    }
                }
            }
        }
    }

    private func words(_ strong: String, _ muted: String) -> some View {
        HStack(spacing: 6) {
            Text(strong).fontWeight(.semibold).foregroundStyle(Color.rollInk)
            Text(muted).foregroundStyle(Color.rollMuted)
        }
        .rollText(14)
        .monospacedDigit()
    }
}
