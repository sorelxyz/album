import RollCore

/// Where the main window is. The sidebar, search and photo view change it. The app calls collections "albums".
enum Route: Hashable, Sendable {
    case library(SearchQuery)
    case people
    case person(Int64)
    case collections
    case collection(String)
    case photo(Int64, context: SearchQuery)
    case importReview(cardID: String)
    case backup
    case settings
    // MARK: - Pause and delete
    case recentlyDeleted
}
