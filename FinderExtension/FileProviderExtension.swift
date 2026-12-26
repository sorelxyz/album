import FileProvider
import os
import RollXPCShared

/// The Finder folder: the read-only File Provider domain "Roll" (`app.roll.library`) with the library's
/// originals as `YYYY/MM/<originalName>`. The app adds the domain in helper mode.
///
/// The extension is sandboxed and reads nothing itself: it asks RollHelper over XPC (`FinderXPCProtocol` on
/// `<team>.app.roll.finder`, checked to be the helper of the same team) for listings and for a read-only file
/// handle of an original, and copies those bytes into its temporary folder for `fetchContents`. A delete of an
/// original moves it to Recently Deleted in Roll (the user can restore it there for 30 days); every other write
/// (create, modify, delete of a folder) is refused.
final class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension {
    private let domain: NSFileProviderDomain
    private let client = FinderClient()
    private static let log = Logger(subsystem: "app.roll.Roll.Finder", category: "extension")

    required init(domain: NSFileProviderDomain) {
        self.domain = domain
        super.init()
    }

    func invalidate() {
        client.invalidate()
    }

    // MARK: - Items

    func item(
        for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, (any Error)?) -> Void
    ) -> Progress {
        let completion = Unchecked(completionHandler)
        let client = self.client
        let task = Task.detached { await FileProviderExtension.lookUp(identifier, client: client, completion: completion) }
        let progress = Progress(totalUnitCount: 1)
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    private static func lookUp(
        _ identifier: NSFileProviderItemIdentifier, client: FinderClient,
        completion: Unchecked<(NSFileProviderItem?, (any Error)?) -> Void>
    ) async {
        do {
            completion.value(try await item(for: identifier, client: client), nil)
        } catch {
            completion.value(nil, error)
        }
    }

    static func item(for identifier: NSFileProviderItemIdentifier, client: FinderClient) async throws -> FileProviderItem {
        if identifier == .rootContainer { return .root }
        guard identifier != .trashContainer, identifier != .workingSet else {
            throw NSFileProviderError(.noSuchItem)
        }
        let parent = FileProviderItem.path(of: FileProviderItem.parent(ofPath: identifier.rawValue))
        let children = try await client.children(parent)
        // A file is found by its asset (`YYYY/MM/#<assetID>`), a folder by its path.
        let entry = FileProviderItem.assetID(of: identifier).map { id in children.first { !$0.isFolder && $0.assetID == id } }
            ?? children.first { $0.isFolder && $0.path == identifier.rawValue }
        guard let entry else { throw NSFileProviderError(.noSuchItem) }
        return FileProviderItem(entry: entry)
    }

    func fetchContents(
        for itemIdentifier: NSFileProviderItemIdentifier, version requestedVersion: NSFileProviderItemVersion?,
        request: NSFileProviderRequest, completionHandler: @escaping (URL?, NSFileProviderItem?, (any Error)?) -> Void
    ) -> Progress {
        let completion = Unchecked(completionHandler)
        let client = self.client
        let domain = Unchecked(domain)
        let progress = Progress(totalUnitCount: 100)
        let report = Unchecked(progress)
        let task = Task.detached {
            await FileProviderExtension.fetch(itemIdentifier, client: client, domain: domain, progress: report, completion: completion)
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    private static func fetch(
        _ itemIdentifier: NSFileProviderItemIdentifier, client: FinderClient, domain: Unchecked<NSFileProviderDomain>,
        progress: Unchecked<Progress>, completion: Unchecked<(URL?, NSFileProviderItem?, (any Error)?) -> Void>
    ) async {
        do {
            let item = try await item(for: itemIdentifier, client: client)
            guard let entry = item.entry, !entry.isFolder else { throw NSFileProviderError(.noSuchItem) }
            let handle = try await client.openOriginal(assetID: entry.assetID)
            defer { try? handle.close() }
            guard let manager = NSFileProviderManager(for: domain.value) else {
                throw NSFileProviderError(.providerNotFound)
            }
            let folder = try manager.temporaryDirectoryURL()
            let url = folder.appendingPathComponent(UUID().uuidString, isDirectory: false)
            try await copyOnQueue(from: handle, to: url, size: entry.size, progress: progress)
            completion.value(url, item, nil)
        } catch {
            log.error("fetchContents \(itemIdentifier.rawValue, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            completion.value(nil, nil, error)
        }
    }

    /// File copies run here, not on the shared task pool: a large video blocks its thread for a while.
    private static let copyQueue = DispatchQueue(label: "app.roll.Roll.Finder.copy", qos: .userInitiated, attributes: .concurrent)

    static func copyOnQueue(from handle: FileHandle, to url: URL, size: Int64, progress: Unchecked<Progress>) async throws {
        let handle = Unchecked(handle)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            copyQueue.async {
                do {
                    try copy(from: handle.value, to: url, size: size, progress: progress.value)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Copies the handle's bytes to `url` in 4 MiB blocks, and fails when the size is not the catalog's. Stops when
    /// `progress` is cancelled. Leaves no file behind when it fails.
    static func copy(from handle: FileHandle, to url: URL, size: Int64, progress: Progress) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        var copied: Int64 = 0
        do {
            let output = try FileHandle(forWritingTo: url)
            defer { try? output.close() }
            while let block = try handle.read(upToCount: 4 << 20), !block.isEmpty {
                if progress.isCancelled { throw CocoaError(.userCancelled) }
                try output.write(contentsOf: block)
                copied += Int64(block.count)
                if size > 0 { progress.completedUnitCount = min(100, copied * 100 / size) }
            }
            try output.synchronize()
            guard copied == size else { throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: url.path]) }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
        progress.completedUnitCount = 100
    }

    // MARK: - Read-only

    static var folderDeleteError: NSError {
        NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError, userInfo: [
            NSLocalizedDescriptionKey: "These folders cannot be deleted. Delete the photos in them, in Finder or in the app.",
        ])
    }

    static var readOnlyError: NSError {
        NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError, userInfo: [
            NSLocalizedDescriptionKey: "The Album folder is read-only. Add photos in the app.",
        ])
    }

    func createItem(
        basedOn itemTemplate: NSFileProviderItem, fields: NSFileProviderItemFields, contents url: URL?,
        options: NSFileProviderCreateItemOptions = [], request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, (any Error)?) -> Void
    ) -> Progress {
        completionHandler(nil, [], false, Self.readOnlyError)
        return Progress()
    }

    func modifyItem(
        _ item: NSFileProviderItem, baseVersion version: NSFileProviderItemVersion, changedFields: NSFileProviderItemFields,
        contents newContents: URL?, options: NSFileProviderModifyItemOptions = [], request: NSFileProviderRequest,
        completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, (any Error)?) -> Void
    ) -> Progress {
        completionHandler(nil, [], false, Self.readOnlyError)
        return Progress()
    }

    func deleteItem(
        identifier: NSFileProviderItemIdentifier, baseVersion version: NSFileProviderItemVersion,
        options: NSFileProviderDeleteItemOptions = [], request: NSFileProviderRequest,
        completionHandler: @escaping ((any Error)?) -> Void
    ) -> Progress {
        // Only an original can be deleted: Roll moves it to Recently Deleted. Folders stay.
        guard let assetID = FileProviderItem.assetID(of: identifier) else {
            completionHandler(Self.folderDeleteError)
            return Progress()
        }
        let completion = Unchecked(completionHandler)
        let client = self.client
        let task = Task.detached {
            do {
                try await client.moveToRecentlyDeleted(assetID: assetID)
                completion.value(nil)
            } catch {
                FileProviderExtension.log.error("deleteItem \(identifier.rawValue, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
                completion.value(error)
            }
        }
        let progress = Progress(totalUnitCount: 1)
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    // MARK: - Enumeration

    func enumerator(
        for containerItemIdentifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest
    ) throws -> any NSFileProviderEnumerator {
        guard containerItemIdentifier != .trashContainer else { throw NSFileProviderError(.noSuchItem) }
        return FileProviderEnumerator(container: containerItemIdentifier, client: client)
    }
}

/// The helper's Finder service, over one XPC connection that is made again after it breaks.
final class FinderClient: @unchecked Sendable {
    // @unchecked: `connection` is guarded by `lock`.
    private let lock = NSLock()
    private var connection: NSXPCConnection?
    private let serviceName: String?
    private let helperRequirement: String?
    private static let log = Logger(subsystem: "app.roll.Roll.Finder", category: "xpc")

    init() {
        // The helper's service carries the extension's own team: `<team>.app.roll.finder`.
        let team = RollXPC.ownTeamID()
        serviceName = team.flatMap(RollFinderXPC.serviceName(teamID:))
        helperRequirement = team.flatMap(RollXPC.helperRequirement(teamID:))
        if serviceName == nil {
            Self.log.fault("The Finder extension has no team id in its signature: it cannot reach RollHelper.")
        }
    }

    func invalidate() {
        lock.withLock {
            connection?.invalidate()
            connection = nil
        }
    }

    private func currentConnection() throws -> NSXPCConnection {
        try lock.withLock {
            if let connection { return connection }
            guard let serviceName, let helperRequirement else { throw NSFileProviderError(.serverUnreachable) }
            let made = NSXPCConnection(machServiceName: serviceName, options: [])
            made.remoteObjectInterface = RollFinderXPC.interface()
            // Only RollHelper of the same team may answer.
            made.setCodeSigningRequirement(helperRequirement)
            made.invalidationHandler = { [weak self] in self?.drop(made) }
            made.interruptionHandler = { [weak self] in self?.drop(made) }
            made.resume()
            connection = made
            return made
        }
    }

    private func drop(_ old: NSXPCConnection) {
        lock.withLock {
            if connection === old { connection = nil }
        }
    }

    /// Listings and the change token give up after this; an original's download has no limit (it can be a large
    /// video from a cloud copy) but stops when the system cancels it.
    static let listingTimeout: Duration = .seconds(60)

    /// Calls the service. An XPC failure (no helper, refused) or no answer within `timeout` becomes
    /// `serverUnreachable`; a cancelled task ends at once with `NSUserCancelledError` (a late reply is dropped).
    private func call<T: Sendable>(
        timeout: Duration?,
        _ body: @escaping (FinderXPCProtocol, @escaping @Sendable (Result<T, any Error>) -> Bool) -> Void
    ) async throws -> T {
        let connection = Unchecked(try currentConnection())
        let once = Once<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                once.set(continuation)
                if let timeout {
                    once.setTimer(Task {
                        try? await Task.sleep(for: timeout)
                        guard !Task.isCancelled else { return }
                        if once.resume(.failure(NSFileProviderError(.serverUnreachable))) {
                            Self.log.error("RollHelper's Finder service did not answer within \(timeout, privacy: .public).")
                        }
                    })
                }
                let proxy = connection.value.remoteObjectProxyWithErrorHandler { error in
                    Self.log.error("RollHelper's Finder service failed: \(error.localizedDescription, privacy: .public)")
                    once.resume(.failure(NSFileProviderError(.serverUnreachable)))
                }
                guard let finder = proxy as? FinderXPCProtocol else {
                    once.resume(.failure(NSFileProviderError(.serverUnreachable)))
                    return
                }
                body(finder) { once.resume($0) }
            }
        } onCancel: {
            once.resume(.failure(CocoaError(.userCancelled)))
        }
    }

    func children(_ path: String) async throws -> [FinderEntry] {
        try await call(timeout: Self.listingTimeout) { finder, done in
            finder.children(ofFolder: path) { _ = done(.success($0)) }
        }
    }

    /// Every folder and original (the working set).
    func tree() async throws -> [FinderEntry] {
        var all: [FinderEntry] = []
        for year in try await children("") {
            all.append(year)
            for month in try await children(year.path) {
                all.append(month)
                all.append(contentsOf: try await children(month.path))
            }
        }
        return all
    }

    func openOriginal(assetID: Int64) async throws -> FileHandle {
        let box: Unchecked<FileHandle> = try await call(timeout: nil) { finder, done in
            finder.openOriginal(assetID: assetID) { handle, message in
                if let handle {
                    // A reply after a cancel is dropped: close its descriptor.
                    if !done(.success(Unchecked(handle))) { try? handle.close() }
                } else {
                    _ = done(.failure(NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError, userInfo: [
                        NSLocalizedDescriptionKey: message ?? "Album could not open this file.",
                    ])))
                }
            }
        }
        return box.value
    }

    /// Moves an original to Recently Deleted. Waits up to `listingTimeout` (the delete is a catalog write).
    func moveToRecentlyDeleted(assetID: Int64) async throws {
        let _: Bool = try await call(timeout: Self.listingTimeout) { finder, done in
            finder.moveToRecentlyDeleted(assetID: assetID) { message in
                if let message {
                    _ = done(.failure(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError, userInfo: [
                        NSLocalizedDescriptionKey: message,
                    ])))
                } else {
                    _ = done(.success(true))
                }
            }
        }
    }

    func changeToken() async throws -> Int64 {
        try await call(timeout: Self.listingTimeout) { finder, done in
            finder.changeToken { _ = done(.success($0)) }
        }
    }
}

/// Ends a call once: with the reply, the XPC error, the timeout or the cancel, whichever comes first. The result
/// may come before the continuation is set (a task cancelled at once); it is kept and used then.
private final class Once<T: Sendable>: @unchecked Sendable {
    // @unchecked: every field is guarded by `lock`.
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?
    private var early: Result<T, any Error>?
    private var finished = false
    private var timer: Task<Void, Never>?

    func set(_ continuation: CheckedContinuation<T, any Error>) {
        let result: Result<T, any Error>? = lock.withLock {
            if let early { return early }
            self.continuation = continuation
            return nil
        }
        if let result { continuation.resume(with: result) }
    }

    func setTimer(_ task: Task<Void, Never>) {
        let cancel = lock.withLock {
            if finished { return true }
            timer = task
            return false
        }
        if cancel { task.cancel() }
    }

    /// False when the call had already ended (the result is dropped).
    @discardableResult
    func resume(_ result: Result<T, any Error>) -> Bool {
        let taken: (CheckedContinuation<T, any Error>?, Task<Void, Never>?)? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            defer { continuation = nil; timer = nil }
            if continuation == nil { early = result }
            return (continuation, timer)
        }
        guard let taken else { return false }
        taken.1?.cancel()
        taken.0?.resume(with: result)
        return true
    }
}

/// Carries a non-Sendable File Provider value (an observer, a completion handler) into a task. The system
/// allows calling them from any thread.
struct Unchecked<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}
