import RollCore
import SwiftUI

/// The Albums page: every album as an open book. The catalog calls an album a collection.
struct CollectionsView: View {
    var environment: AppEnvironment

    private struct Loaded: Sendable {
        var books: [Book] = []
        /// Photos that are in an album, each one once.
        var photoCount = 0
    }

    private struct Book: Identifiable, Sendable {
        var summary: CollectionSummary
        var pages: AlbumPages
        var id: Int64 { summary.id }
    }

    private struct TaskKey: Hashable {
        var revision: Int
        var catalog: ObjectIdentifier
    }

    @State private var shelf = Loaded()
    @State private var loaded = false
    @State private var failure: String?

    private static let narrowest: CGFloat = 360
    private static let gap: CGFloat = 26

    var body: some View {
        VStack(spacing: 0) {
            PageHeadline(title: "Albums", detail: AlbumWords.detail(photos: shelf.photoCount, albums: shelf.books.count))
            if let problem = environment.catalogError ?? failure {
                EmptyState(title: "The albums could not be read", message: problem)
            } else if environment.catalogWaits {
                EmptyState(title: LibraryWords.waiting, message: nil)
            } else if loaded, shelf.books.isEmpty {
                VStack(spacing: 16) {
                    Text("No albums yet.")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Color.rollInk)
                    Button("New album", action: makeAlbum).buttonStyle(.roll(.primary))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                GeometryReader { proxy in
                    books(width: proxy.size.width - Theme.pageLeading - Theme.pageTrailing)
                }
            }
        }
        .onAppear {
            environment.shell.pageActions = AnyView(IconButton(glyph: .plus, help: "New album", action: makeAlbum))
        }
        .task(id: TaskKey(revision: environment.libraryRevision, catalog: ObjectIdentifier(environment.catalog))) {
            await load()
        }
    }

    private func books(width: CGFloat) -> some View {
        let columns = max(1, Int((width + Self.gap) / (Self.narrowest + Self.gap)))
        let book = ((width - Self.gap * CGFloat(columns - 1)) / CGFloat(columns)).rounded(.down)
        return ScrollView {
            LazyVGrid(
                columns: Array(repeating: GridItem(.fixed(book), spacing: Self.gap, alignment: .top), count: columns),
                alignment: .leading, spacing: Self.gap
            ) {
                ForEach(shelf.books) { item in
                    AlbumBook(environment: environment, summary: item.summary, pages: item.pages, width: book) {
                        environment.route = .collection(item.summary.name)
                    }
                }
            }
            .padding(.leading, Theme.pageLeading)
            .padding(.trailing, Theme.pageTrailing)
            .padding(.bottom, 40)
        }
    }

    private func makeAlbum() {
        environment.albumPrompt = AlbumPrompt(assetIDs: [])
    }

    private func load() async {
        let catalog = environment.catalog
        let result = await Task.detached(priority: .userInitiated) { () -> Result<Loaded, Error> in
            Result {
                var seen = Set<String>()
                let books = try catalog.collections().map { summary in
                    let photos = try catalog.search(SearchQuery(tokens: [.collection(summary.name)])).map(\.contentHash)
                    seen.formUnion(photos)
                    return Book(summary: summary, pages: AlbumPages(photos: photos))
                }
                return Loaded(books: books, photoCount: seen.count)
            }
        }.value
        switch result {
        case .success(let result):
            shelf = result
            failure = nil
        case .failure(let error):
            failure = error.localizedDescription
        }
        loaded = true
    }
}
