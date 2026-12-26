import Foundation
import RollEngine

/// Texts of delete, Recently Deleted and the removal from a place with a delete lock. Pure, for tests.
enum RecentlyDeletedTexts {
    /// Days an item stays in Recently Deleted. The engine decides it.
    static let keepDays = Engine.recentlyDeletedDays

    /// Whole days left before the daily purge takes an item: rounded up, never below 0.
    static func daysLeft(deletedAt: Date, now: Date) -> Int {
        let end = deletedAt.addingTimeInterval(TimeInterval(keepDays) * 86_400)
        let seconds = end.timeIntervalSince(now)
        guard seconds > 0 else { return 0 }
        return Int((seconds / 86_400).rounded(.up))
    }

    /// "29 days left", "1 day left", "Deleted today".
    static func daysLeftText(deletedAt: Date, now: Date) -> String {
        switch daysLeft(deletedAt: deletedAt, now: now) {
        case 0: "Deleted today"
        case 1: "1 day left"
        case let days: "\(days) days left"
        }
    }

    static let emptyMessage = "Deleted photos stay here for \(keepDays) days."

    /// "Move 3 items to Recently Deleted?"
    static func moveTitle(count: Int) -> String {
        "Move \(count == 1 ? "1 item" : "\(count.formatted()) items") to Recently Deleted?"
    }

    static let moveMessage = "You can restore them for \(keepDays) days."

    /// "Delete 3 items now?"
    static func deleteNowTitle(count: Int) -> String {
        "Delete \(count == 1 ? "1 item" : "\(count.formatted()) items") now?"
    }

    /// "They go to the Trash of this Mac, and Cloud copy 1 deletes them. Cloud copy 2 keeps them until its lock ends."
    /// An original that is only in the backup cannot go to the Trash: `away` of the `count` chosen ones.
    static func deleteNowMessage(_ places: [DestinationSettings], count: Int = 1, onlyInBackup away: Int = 0) -> String {
        let locked = places.filter(\.needsDeleteKey)
        let unlocked = places.filter { !$0.needsDeleteKey }
        let all = away == 1 && count == 1 ? "it" : "them"
        let lock = locked.first.map { first in
            locked.count == 1
                ? "\(first.placeName) keeps \(all) until its lock ends." : "The backups keep \(all) until their lock ends."
        }
        var parts: [String?] = []
        if away > 0 {
            parts.append(away == 1
                ? "1 original is only in your backup and is deleted for good."
                : "\(away.formatted()) originals are only in your backup and are deleted for good.")
        }
        if away < count {
            let isOne = away > 0 && count - away == 1
            let trash = (isOne ? "The other one goes" : away > 0 ? "The others go" : "They go") + " to the Trash of this Mac"
            parts.append(
                locked.isEmpty ? "\(trash), and \(isOne ? "its" : "their") backups are deleted."
                    : unlocked.first.map { "\(trash), and \($0.placeName) deletes \(isOne ? "it" : "them")." } ?? "\(trash).")
        }
        return (parts + [lock]).compactMap(\.self).joined(separator: " ")
    }

    /// The place whose files wait for a pasted key: "Cloud copy 2", or "your backups" when both have some. That is a place
    /// with a delete lock, and one whose stored key may not delete (`refusing`).
    static func pastedKeyPlace(_ places: [DestinationSettings], refusing: [String] = []) -> String {
        let waiting = places.filter { $0.needsDeleteKey || refusing.contains($0.id) }
        return waiting.count == 1 ? waiting[0].placeName : "your backups"
    }

    /// "3 files ready to remove from Cloud copy 2"; nil when none is ready (the line is hidden).
    static func removalLine(_ status: OVHRemovalStatus, from place: String) -> String? {
        guard status.ready > 0 else { return nil }
        return "\(status.ready == 1 ? "1 file" : "\(status.ready.formatted()) files") ready to remove from \(place)"
    }

    /// "Remove 3 files from Cloud copy 2".
    static func removalTitle(_ status: OVHRemovalStatus, from place: String) -> String {
        "Remove \(status.ready == 1 ? "1 file" : "\(status.ready.formatted()) files") from \(place)"
    }

    static let removalMessage =
        "Paste the access key and the secret key of a user that may delete there. \(AppName.full) uses them once and does not save them."

    /// The result of a removal in one line.
    static func removalResult(_ result: OVHRemovalResult) -> String {
        var parts = ["Removed \(result.removed == 1 ? "1 file" : "\(result.removed.formatted()) files")."]
        if result.stillLocked > 0 {
            parts.append("\(result.stillLocked.formatted()) still locked.")
        }
        if result.failed > 0 {
            parts.append("\(result.failed.formatted()) not removed.")
        }
        if let message = result.message { parts.append(message) }
        return parts.joined(separator: " ")
    }

    /// A problem of "Delete now" in one line; nil when everything went.
    static func purgeProblem(_ result: PurgeResult) -> String? {
        if let message = result.message, result.failed > 0 { return message }
        if result.skipped > 0 {
            return "\(result.skipped.formatted()) items are still stopping an upload. Try again in a minute."
        }
        return nil
    }
}
