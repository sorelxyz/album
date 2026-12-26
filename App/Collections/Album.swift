import Foundation
import RollCore

/// An album for the sidebar, the albums page and the add-to-album list. The catalog calls it a collection.
struct Album: Identifiable, Hashable, Sendable {
    var summary: CollectionSummary
    /// The content hashes of its newest photos (at most four), for the pictures.
    var coverHashes: [String]

    var id: Int64 { summary.id }
    var name: String { summary.name }
    var count: Int { summary.count }

    static func load(from catalog: Catalog) -> [Album] {
        let summaries = (try? catalog.collections()) ?? []
        return summaries.map { summary in
            Album(summary: summary, coverHashes: summary.coverAssetIDs.compactMap { try? catalog.asset(id: $0)?.contentHash })
        }
    }
}

/// The open add-to-album list: the photos to add. Without photos it asks for the name of a new album.
struct AlbumPrompt: Equatable {
    var assetIDs: [Int64]
}

/// The rows of the add-to-album list for a typed text. Pure, for tests.
enum AlbumChoice: Hashable, Identifiable {
    case existing(Album)
    case new(String)

    var id: String {
        switch self {
        case .existing(let album): "album \(album.id)"
        case .new: "new"
        }
    }

    /// The albums whose name holds the text, then "New album" with that name, unless an album has it already. With
    /// `onlyNew` the one album that has the name already is the row, so that the user sees why there is no new one.
    static func rows(_ albums: [Album], text: String, onlyNew: Bool = false) -> [AlbumChoice] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let taken = albums.filter { $0.name.caseInsensitiveCompare(text) == .orderedSame }
        let hits = onlyNew ? taken : albums.filter { text.isEmpty || $0.name.localizedCaseInsensitiveContains(text) }
        return hits.map(AlbumChoice.existing) + (text.isEmpty || !taken.isEmpty ? [] : [.new(text)])
    }
}
