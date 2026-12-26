import Foundation
import RollCore
import RollSync

/// Asks the places for the original and the details file of one photo, now. The removal of an original and Fill in, which
/// does not keep every original that it downloads, use the same question.
struct PlaceConfirmation: Sendable {
    struct Place: Sendable {
        var id: String
        var name: String
        var destination: any Destination
    }

    enum Answer: Equatable, Sendable {
        case has, hasNot, noAnswer
    }

    let timings: WatchdogTimings
    /// How long an answer counts, for an original of this size.
    var counts: @Sendable (Int64) -> Duration = SpaceRule.confirmed

    enum Outcome: Sendable {
        /// Every place has both files, with the right checksum. The oldest answer is from this time.
        case confirmed(ContinuousClock.Instant)
        case not(StayReason)
    }

    /// The catalog gives only the names and the checksums.
    /// - `jobs`: the verified rows of the photo.
    /// - `known`: rows that their place confirmed a moment ago; they are not asked for again.
    /// - `lacks` gets each file that a place says it does not have.
    func confirm(
        jobs: [UploadJob], places: [Place], known: Set<Int64> = [], lacks: @escaping @Sendable (UploadJob) async -> Void
    ) async -> Outcome {
        var pairs: [(place: Place, files: [UploadJob])] = []
        for place in places {
            guard let pair = StagingStore.completePair(jobs, destination: place.id) else { return .not(.notInBothPlaces) }
            pairs.append((place, pair.filter { job in job.id.map { !known.contains($0) } ?? true }))
        }
        var answers: [String: ContinuousClock.Instant] = [:]
        var times: [String: Duration] = [:]
        let size = jobs.filter { $0.role == .original }.map(\.byteCount).max() ?? 0
        let quick = counts(0) / 2, long = counts(size) / 2
        // A place that reads a long video back can need minutes. A place that answered long before it is asked once more: at
        // once when it is quick, and else only when its answer would be too old. Two slow places would wait for each other
        // for ever.
        for _ in 0..<2 {
            let old = pairs.filter { pair in
                guard let at = answers[pair.place.id], let time = times[pair.place.id] else { return true }
                return .now - at > (time < quick ? quick : long)
            }
            guard !old.isEmpty else { break }
            let start = ContinuousClock.now
            let reason = await withTaskGroup(of: (String, StayReason?).self) { group in
                for (place, files) in old {
                    group.addTask { (place.id, await reasonAgainst(files, at: place, lacks: lacks)) }
                }
                var reason: StayReason?
                // Every answer is waited for: one of them can say that a photo must be uploaded again.
                for await (id, answer) in group {
                    answers[id] = .now
                    times[id] = .now - start
                    reason = reason ?? answer
                }
                return reason
            }
            if let reason { return .not(reason) }
        }
        guard answers.count == places.count, let oldest = answers.values.min() else { return .not(.notInBothPlaces) }
        return .confirmed(oldest)
    }

    private func reasonAgainst(
        _ files: [UploadJob], at place: Place, lacks: @Sendable (UploadJob) async -> Void
    ) async -> StayReason? {
        for job in files {
            switch await ask(place.destination, for: job) {
            case .has: continue
            case .noAnswer: return .notConfirmed(place: place.name)
            case .hasNot:
                await lacks(job)
                return .missing(place: place.name)
            }
        }
        return nil
    }

    /// "No" counts only from a place that is there and answers.
    func ask(_ destination: any Destination, for job: UploadJob) async -> Answer {
        let request = UploadRequest(
            localFile: URL(fileURLWithPath: job.localFile), key: job.remoteKey, byteCount: job.byteCount,
            sha256Hex: job.sha256Hex, crc64: job.crc64Unsigned)
        do {
            // A place that reads the file back reports how far it is.
            let isRight = try await Watchdog.value(
                timings, progressBased: false, limit: timings.overall(forBytes: job.byteCount)
            ) { mark in try await destination.verify(request, progress: { _ in mark.touch() }) }
            if isRight { return .has }
            let isThere = try await Watchdog.value(timings, progressBased: false) { _ in
                if let checking = destination as? any RootChecking { return try await checking.rootExists() }
                try await destination.checkConnection()
                return true
            }
            return isThere ? .hasNot : .noAnswer
        } catch {
            return .noAnswer
        }
    }
}
