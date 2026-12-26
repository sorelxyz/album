import Foundation

/// Resume state of an SFTP upload into `<key>.partial`.
///
/// `offset` is the acknowledged contiguous offset: the server confirmed every write below it. Writes are
/// pipelined, so bytes above it can include holes.
public struct SFTPResumeState: Codable, Sendable, Hashable {
    public var offset: Int64

    public init(offset: Int64) {
        self.offset = offset
    }

    public func encoded() throws -> Data {
        try JSONEncoder().encode(self)
    }

    public static func decode(_ data: Data) throws -> SFTPResumeState {
        try JSONDecoder().decode(SFTPResumeState.self, from: data)
    }

    /// Resume offsets are rounded down to this alignment.
    static let alignment: Int64 = 64 << 10

    /// The largest window of writes in flight that any build of the app used. The first one had 16 × 32,000 bytes. A
    /// `.partial` can come from an older build, so this never gets smaller when `maxWritesInFlight` does.
    static let largestWindow = Int64(max(16, SFTPDestination.maxWritesInFlight) * SFTPDestination.writeSize)

    /// Where to continue writing `<key>.partial`.
    ///
    /// - `partialSize`: the `stat` size of the remote `.partial`, or `nil` when it does not exist.
    /// - `saved`: the last saved state; it is an acknowledged offset, so it does not depend on the window of the
    ///   build that saved it. Without one, the remote size is used, less `largestWindow`, because the last writes
    ///   may have left holes. The SHA-256 check of the `.partial` finds a wrong guess, and the upload starts again.
    static func resumeOffset(partialSize: Int64?, saved: SFTPResumeState?, byteCount: Int64) -> Int64 {
        guard let partialSize, partialSize > 0 else { return 0 }
        let known = min(partialSize, byteCount)
        let candidate: Int64
        if let saved {
            candidate = min(max(0, saved.offset), known)
        } else {
            candidate = max(0, known - largestWindow)
        }
        return candidate / alignment * alignment
    }
}
