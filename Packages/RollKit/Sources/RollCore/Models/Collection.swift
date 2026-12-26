import Foundation

/// A named collection with its size, cover assets (newest first) and date range.
/// An empty collection uses its creation date for `firstDate` and `lastDate`.
public struct CollectionSummary: Sendable, Hashable {
    public var id: Int64
    public var name: String
    public var count: Int
    public var coverAssetIDs: [Int64]
    public var firstDate: Date
    public var lastDate: Date

    public init(id: Int64, name: String, count: Int, coverAssetIDs: [Int64], firstDate: Date, lastDate: Date) {
        self.id = id
        self.name = name
        self.count = count
        self.coverAssetIDs = coverAssetIDs
        self.firstDate = firstDate
        self.lastDate = lastDate
    }
}
