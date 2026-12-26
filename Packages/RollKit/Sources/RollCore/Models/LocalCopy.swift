import Foundation
import GRDB

/// What this Mac has to show a photo or a video without its original: the editing copy of a photo, the small video of a
/// video. The file is found by the content hash; this row says whether it is there, or why it is not.
public struct LocalCopy: Codable, Sendable, Hashable {
    public enum State: String, Codable, Sendable {
        case ready
        /// No faithful copy can be made (an HDR picture, a transparent one, a copy that is larger than its original): the
        /// original always stays.
        case impossible
        /// It did not work this time. `nextAttemptAt` nil: only a new version of Album or the user tries again.
        case failed
        /// It is being made. After a start of Album: the Mac or Album stopped in the middle of it. `nextAttemptAt` is the one
        /// more try that it gets.
        case interrupted
    }

    public var assetID: Int64
    public var state: State
    /// `EditingCopy.version` or `VideoCopy.version` of the file, or of the try.
    public var version: Int
    public var reason: String?
    /// The build of Album that could not make it.
    public var build: String?
    public var attempts: Int
    public var nextAttemptAt: Date?
    public var updatedAt: Date
    /// The thumbnails of this photo were made from the copy and look a little different from those of the original
    /// (`Thumbnailer.CopyThumbnails`). They are made again when the original comes back.
    public var hasOwnLook: Bool
    /// How often this Mac or Album stopped while it made this copy, with the try that runs now.
    public var interruptions: Int
    /// The size of the ready copy.
    public var byteCount: Int64?

    public init(
        assetID: Int64, state: State, version: Int, reason: String? = nil, build: String? = nil, attempts: Int = 0,
        nextAttemptAt: Date? = nil, updatedAt: Date, hasOwnLook: Bool = false, interruptions: Int = 0, byteCount: Int64? = nil
    ) {
        self.assetID = assetID
        self.state = state
        self.version = version
        self.reason = reason
        self.build = build
        self.attempts = attempts
        self.nextAttemptAt = nextAttemptAt
        self.updatedAt = updatedAt
        self.hasOwnLook = hasOwnLook
        self.interruptions = interruptions
        self.byteCount = byteCount
    }
}

extension LocalCopy: FetchableRecord, PersistableRecord {
    public static let databaseTableName = "localCopy"
}
