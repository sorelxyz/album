import FileProvider
import RollXPCShared
import Synchronization

/// Lists one folder of the Finder folder, or (for the working set) the whole tree.
///
/// Changes: the sync anchor is the helper's change token. When it moved, `enumerateChanges` answers
/// `syncAnchorExpired` and the system lists the items again (the app signals the working set after each
/// library change). The tree is small next to a re-listing's cost: one entry per original.
///
/// The token is read before the listing, and `currentSyncAnchor` gives that token: a change during the listing
/// then makes the next `enumerateChanges` list again, instead of hiding behind a newer anchor.
final class FileProviderEnumerator: NSObject, NSFileProviderEnumerator {
    private let container: NSFileProviderItemIdentifier
    private let client: FinderClient
    /// The change token read just before the last listing.
    private let listedToken = TokenBox()

    init(container: NSFileProviderItemIdentifier, client: FinderClient) {
        self.container = container
        self.client = client
    }

    func invalidate() {}

    func enumerateItems(for observer: any NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let observer = Unchecked(observer)
        let (container, client, listedToken) = (container, client, listedToken)
        Task.detached {
            await FileProviderEnumerator.list(container: container, client: client, observer: observer, listedToken: listedToken)
        }
    }

    private static func list(
        container: NSFileProviderItemIdentifier, client: FinderClient, observer: Unchecked<any NSFileProviderEnumerationObserver>,
        listedToken: TokenBox
    ) async {
        do {
            let token = try await client.changeToken()
            let entries = container == .workingSet
                ? try await client.tree()
                : try await client.children(FileProviderItem.path(of: container))
            let items = entries.map(FileProviderItem.init(entry:))
            let pageSize = max(observer.value.suggestedPageSize ?? 200, 1)
            for start in stride(from: 0, to: items.count, by: pageSize) {
                observer.value.didEnumerate(Array(items[start..<min(start + pageSize, items.count)]))
            }
            listedToken.set(token)
            observer.value.finishEnumerating(upTo: nil)
        } catch {
            observer.value.finishEnumeratingWithError(error)
        }
    }

    func enumerateChanges(for observer: any NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        let observer = Unchecked(observer)
        let anchor = Unchecked(anchor)
        let client = self.client
        Task.detached { await FileProviderEnumerator.changes(client: client, observer: observer, anchor: anchor) }
    }

    private static func changes(
        client: FinderClient, observer: Unchecked<any NSFileProviderChangeObserver>, anchor: Unchecked<NSFileProviderSyncAnchor>
    ) async {
        do {
            let current = Self.anchor(try await client.changeToken())
            if current == anchor.value {
                observer.value.finishEnumeratingChanges(upTo: anchor.value, moreComing: false)
            } else {
                observer.value.finishEnumeratingWithError(NSFileProviderError(.syncAnchorExpired))
            }
        } catch {
            observer.value.finishEnumeratingWithError(error)
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        let completion = Unchecked(completionHandler)
        let (client, listedToken) = (client, listedToken)
        Task.detached { await FileProviderEnumerator.currentAnchor(client: client, listedToken: listedToken, completion: completion) }
    }

    /// The token of the last listing when there is one (never newer than what was listed), else the current one.
    private static func currentAnchor(
        client: FinderClient, listedToken: TokenBox, completion: Unchecked<(NSFileProviderSyncAnchor?) -> Void>
    ) async {
        if let token = listedToken.value {
            completion.value(anchor(token))
            return
        }
        completion.value((try? await client.changeToken()).map(Self.anchor))
    }

    static func anchor(_ token: Int64) -> NSFileProviderSyncAnchor {
        NSFileProviderSyncAnchor(Data(String(token).utf8))
    }
}

/// The token of the last listing, shared with its tasks.
final class TokenBox: Sendable {
    private let token = Mutex<Int64?>(nil)
    var value: Int64? { token.withLock { $0 } }
    func set(_ value: Int64) { token.withLock { $0 = value } }
}
