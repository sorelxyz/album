import Foundation
import RollEngine

/// What the circle in the sidebar shows, and the few words next to it on hover. Pure, for tests.
///
/// "Backed up" always means in both backup places: the counts come from the engine (`BackupProgress.filesSafe`).
struct BackupWords: Equatable {
    enum State: Equatable {
        /// The engine did not answer yet.
        case unknown
        /// Files are copied from a card or a drop.
        case copying
        case uploading
        case paused
        case safe
        /// Everything is in the one place that is saved. No error, and not safe.
        case onePlace
        /// The photos of a library come back to this Mac.
        case bringingBack
        case attention
    }

    enum Action: Equatable {
        case pause, goOn, tryAgain
    }

    var state: State
    /// "98 of 312 backed up".
    var title: String
    /// "Done by 9:20 PM".
    var detail: String?
    /// "24 MB/s": what goes to both places together, over all files that are sent now. Nil when nothing is sent.
    var speed: String?
    /// How much of the circle is drawn, 0 to 1.
    var fraction: Double
    var action: Action?

    /// Every photo is backed up, and none waits for its file.
    var isAllSafe: Bool { state == .safe && fraction >= 1 }

    static func make(
        status: EngineStatus?, progress: BackupProgress, importProgress: ImportProgress?, libraryCount: Int,
        recovery: RecoveryStatus = .idle, now: Date = .now, locale: Locale = .current, timeZone: TimeZone = .current
    ) -> BackupWords {
        if let copy = importProgress, !copy.finished, copy.total > 0 {
            return BackupWords(
                state: .copying, title: count(copy.copied, of: copy.total, "copied"),
                detail: status?.uploadsPaused == true ? "The backup is paused" : nil,
                fraction: part(copy.copied, copy.total), action: status?.uploadsPaused == true ? .goOn : nil)
        }
        guard let status else {
            return BackupWords(state: .unknown, title: "Album is getting ready", fraction: 0)
        }
        if let words = bringingBack(recovery, status: status) { return words }
        let total = progress.filesTotal, safe = min(progress.filesSafe, total)
        // With one place no file ever counts as backed up: "0 of 312" for ever would say that nothing happens.
        let onePlace = BackupRule.placesConfigured(status.destinations.map(\.id)) == 1
        let counted = total > 0 && !onePlace
        let title = counted ? count(safe, of: total, "backed up") : waiting(status.pendingUploads)
        // One of two places is half of the way.
        let fraction = max(0.02, total > 0 ? (share(progress) ?? part(safe, total)) * (onePlace ? 0.5 : 1) : 0)
        switch status.health {
        case .safe:
            // A photo that waits for its file is not backed up, as far as anybody knows.
            let waits = min(recovery.waiting.count, libraryCount)
            guard waits == 0 else {
                return BackupWords(
                    state: .safe, title: count(libraryCount - waits, of: libraryCount, "backed up"),
                    fraction: part(libraryCount - waits, libraryCount))
            }
            return BackupWords(state: .safe, title: allSafe(libraryCount), fraction: 1)
        case .onePlace:
            return BackupWords(
                state: .onePlace, title: BackupTexts.onePlace, detail: BackupTexts.addSecondPlace, fraction: 0.5)
        case .attention(let message):
            return BackupWords(
                state: .attention, title: counted ? title : "The backup needs you",
                detail: sentence(message), fraction: counted ? fraction : 0,
                action: status.uploadsPaused ? .goOn : .tryAgain)
        case .backingUp:
            if status.uploadsPaused {
                return BackupWords(state: .paused, title: title, detail: "Paused", fraction: fraction, action: .goOn)
            }
            if let pause = progress.pause, let detail = reason(pause) {
                return BackupWords(state: .uploading, title: title, detail: detail, fraction: fraction, action: .pause)
            }
            let end = secondsLeft(progress).map { doneBy(now.addingTimeInterval($0), now: now, locale: locale, timeZone: timeZone) }
            return BackupWords(
                state: .uploading, title: title, detail: end, speed: speed(progress, locale: locale), fraction: fraction,
                action: .pause)
        }
    }

    /// "Bringing back 124 of 410": before every other state, except a problem. Nil when no library comes back.
    private static func bringingBack(_ recovery: RecoveryStatus, status: EngineStatus) -> BackupWords? {
        let title: String, fraction: Double
        var detail = recovery.message.map(sentence)
        switch recovery.phase {
        case .idle: return nil
        case .loading: (title, fraction) = ("Bringing your library back", 0.02)
        case .fillingIn(let done, let total):
            // The last files are here, and the backup places are still looked through.
            let isLast = done >= total
            title = isLast ? "All \(total.formatted()) are back" : RecoveryTexts.fillTitle(done: done, total: total)
            fraction = max(0.02, part(done, total))
            detail = detail ?? (isLast ? "Album checks them against your backup." : "You can use Album now.")
        }
        if case .attention(let message) = status.health {
            return BackupWords(
                state: .attention, title: title, detail: sentence(message), fraction: fraction,
                action: status.uploadsPaused ? .goOn : .tryAgain)
        }
        // The pause of the user is for these photos too.
        if status.uploadsPaused, recovery.phase != .loading {
            return BackupWords(
                state: .paused, title: title, detail: "Paused. New photos are not backed up either.", fraction: fraction, action: .goOn)
        }
        return BackupWords(
            state: .bringingBack, title: title, detail: detail, fraction: fraction,
            action: recovery.phase == .loading ? nil : .pause)
    }

    /// The line under the headline of the Backup page: "Done by 9:20 PM, 24 MB/s". The words next to the circle leave out the speed.
    var line: String? {
        let parts = [detail, speed].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// The button of the backup page: uploads can stop at any time, also while a card is copied or a file has a
    /// problem. Nil when nothing is left to send, and while a library is put together. Photos that come back stop too.
    static func pauseButton(
        status: EngineStatus?, copying: Bool, recovery: RecoveryStatus = .idle
    ) -> (title: String, pauses: Bool)? {
        guard let status, recovery.phase != .loading else { return nil }
        if status.uploadsPaused { return ("Go on", false) }
        if case .fillingIn(let done, let total) = recovery.phase, done < total, !copying { return ("Pause", true) }
        // Next to "Cancel import" the word alone does not say what stops.
        if copying { return ("Pause backup", true) }
        return status.health == .safe || status.health == .onePlace ? nil : ("Pause", true)
    }

    // MARK: Words

    /// "98 of 312 backed up".
    static func count(_ done: Int, of total: Int, _ verb: String) -> String {
        "\(done.formatted()) of \(total.formatted()) \(verb)"
    }

    static func allSafe(_ count: Int) -> String {
        switch count {
        case 0: "Nothing to back up"
        case 1: "Your photo is backed up"
        default: "All \(count.formatted()) backed up"
        }
    }

    private static func waiting(_ uploads: Int) -> String {
        uploads > 0 ? "Backing up" : "Looking at the backup"
    }

    /// Why uploads wait, without a request to the user; nil when the time says more.
    static func reason(_ pause: PauseReason) -> String? {
        switch pause {
        case .noNetwork: "Waits for the internet"
        case .expensiveNetwork: "Waits for another network"
        case .lowBattery: "Waits for power"
        case .missingKeys: "Waits for your keys"
        case .destinationError: "One backup does not answer. Trying again."
        case .userPaused: "Paused"
        case .placeNotConnected(_, let name): BackupTexts.connect(name)
        }
    }

    /// "Done by 9:20 PM", "Done by Tuesday, 9:20 AM" on another day, "Done on 3 January" after a week.
    static func doneBy(_ date: Date, now: Date, locale: Locale = .current, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        // The next five minutes, so that the time does not change all the time.
        let end = Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / 300).rounded(.up) * 300)
        let days = calendar.dateComponents(
            [.day], from: calendar.startOfDay(for: now), to: calendar.startOfDay(for: end)).day ?? 0
        if days >= 7 {
            formatter.setLocalizedDateFormatFromTemplate("dMMMM")
            return "Done on \(formatter.string(from: end))"
        }
        formatter.setLocalizedDateFormatFromTemplate("jmm")
        let time = formatter.string(from: end)
        guard days > 0 else { return "Done by \(time)" }
        if days == 1 { return "Done by tomorrow, \(time)" }
        formatter.setLocalizedDateFormatFromTemplate("EEEE")
        return "Done by \(formatter.string(from: end)), \(time)"
    }

    private static func sentence(_ message: String) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last, !".!?)…".contains(last) else { return trimmed }
        return trimmed + "."
    }

    // MARK: Numbers

    /// Seconds until the slower place has everything, from its bytes left and its speed; nil without a speed.
    static func secondsLeft(_ progress: BackupProgress) -> Double? {
        var longest: Double?
        for stage in [progress.hot, progress.cold] where stage.bytesTotal > stage.bytesDone {
            // A place with work and no speed yet: no honest time.
            guard stage.bytesPerSecond > 0 else { return nil }
            longest = max(longest ?? 0, Double(stage.bytesTotal - stage.bytesDone) / stage.bytesPerSecond)
        }
        return longest
    }

    /// "24 MB/s", "1.4 MB/s". Rounded, so that it does not change all the time.
    static func speed(_ progress: BackupProgress, locale: Locale = .current) -> String? {
        let bytes = [progress.hot, progress.cold].filter { $0.bytesTotal > $0.bytesDone }.reduce(0) { $0 + $1.bytesPerSecond }
        guard bytes.isFinite, bytes >= 1_000 else { return nil }
        let mega = bytes / 1_000_000
        guard mega >= 0.1 else { return "\(Int((bytes / 1_000).rounded()).formatted(.number.locale(locale))) KB/s" }
        let digits = mega < 9.95 ? 1 : 0
        return "\(mega.formatted(.number.precision(.fractionLength(0...digits)).locale(locale))) MB/s"
    }

    /// The bytes sent to the places, as a share of all.
    static func share(_ progress: BackupProgress) -> Double? {
        let stages = [progress.hot, progress.cold].filter { $0.bytesTotal > 0 }
        guard !stages.isEmpty else { return nil }
        let sum = stages.reduce(0) { $0 + Double($1.bytesDone) / Double($1.bytesTotal) } / Double(stages.count)
        return min(1, max(0, sum))
    }

    private static func part(_ done: Int, _ total: Int) -> Double {
        total > 0 ? min(1, Double(done) / Double(total)) : 0
    }
}
