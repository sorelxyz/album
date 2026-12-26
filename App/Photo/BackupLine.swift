import Foundation

/// One copy of an original: "On this Mac", "Cloud copy 1", "Drive copy 2".
struct BackupLine: Hashable, Sendable {
    enum State: Hashable, Sendable {
        /// The copy is verified.
        case done
        /// The copy is not made or not verified yet.
        case pending
        /// The last try failed; the engine tries again.
        case failed
        /// There is no copy here (for example, not on this Mac).
        case absent
    }

    enum Place: Hashable, Sendable {
        case mac
        /// The destination id: "hot" or "cold".
        case cloud(String)
    }

    var place: Place
    var title: String
    var detail: String
    var state: State
}

/// The backup of one photo in words: "Safe", "On this Mac and in two backups".
struct CloudWords: Equatable {
    var title: String
    var detail: String?
    var isSafe = false

    /// "Safe" is a promise: only when both backup places have a verified copy.
    init(_ lines: [BackupLine]) {
        let onMac = lines.contains { $0.place == .mac && $0.state != .absent }
        let clouds = lines.compactMap { line -> (id: String, state: BackupLine.State)? in
            if case .cloud(let id) = line.place { (id, line.state) } else { nil }
        }
        let done = Set(clouds.filter { $0.state == .done }.map(\.id))
        let both: Set = ["hot", "cold"]
        detail = Self.places(onMac: onMac, clouds: both.isSubset(of: done) ? 2 : min(done.count, 1))
        if both.isSubset(of: done) {
            title = "Safe"
            isSafe = true
        } else if clouds.contains(where: { $0.state == .failed }) {
            title = "Trying again"
        } else if done.isEmpty {
            title = "Not backed up yet"
        } else {
            title = "Not safe yet"
        }
    }

    private static func places(onMac: Bool, clouds: Int) -> String? {
        let cloud = clouds == 2 ? "in two backups" : clouds == 1 ? "in one backup" : nil
        switch (onMac, cloud) {
        case (true, let cloud?): return "On this Mac and \(cloud)"
        case (true, nil): return "Only on this Mac"
        case (false, let cloud?): return cloud.prefix(1).uppercased() + cloud.dropFirst()
        case (false, nil): return nil
        }
    }
}
