import Foundation

/// A person and the number of assets they appear in. `name` is nil until the user names them.
public struct PersonSummary: Sendable, Hashable {
    public var id: Int64
    public var name: String?
    public var count: Int
    public var coverAssetID: Int64?
    /// The person's best face (highest capture quality), for a round face picture. Nil for a person
    /// that face recognition did not make.
    public var coverFaceID: Int64?

    public init(id: Int64, name: String?, count: Int, coverAssetID: Int64?, coverFaceID: Int64? = nil) {
        self.id = id
        self.name = name
        self.count = count
        self.coverAssetID = coverAssetID
        self.coverFaceID = coverFaceID
    }
}
