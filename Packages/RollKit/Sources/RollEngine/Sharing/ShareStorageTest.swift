import Foundation
import RollShare
import RollSync

/// What a visitor gets from a public address.
struct SharePublicAnswer: Sendable {
    var status: Int
    var contentType: String?
    var body: Data
    /// The address sends visitors to another host.
    var leadsAway = false
}

/// Opens an address like a visitor: no key, no cookies, nothing from a cache.
typealias SharePublicRead = @Sendable (URL) async throws -> SharePublicAnswer

/// "Test sharing": what has to be true before the first link. Every failure is one sentence that says what to do, and only a
/// person who typed a public address reads about it.
struct ShareStorageTest: Sendable {
    let settings: ShareStorageSettings
    let store: any ShareStore
    let read: SharePublicRead
    var settle: Duration = .seconds(2)
    /// All of it takes some seconds. A storage that hangs must not hold the settings forever.
    var limit: Duration = .seconds(180)

    /// The first thing that is wrong.
    private struct Failure: Error { var message: String }

    private enum Step { case list, upload, delete }

    func run() async -> DestinationTestResult {
        // In the folder of the links, so the same rules of a key count for it.
        let folder = ShareLink.folder(ShareLink.newShareID())
        do {
            try await Watchdog.value(.standard, progressBased: false, limit: limit) { _ in try await check(folder) }
            return DestinationTestResult(ok: true, message: "Sharing works.")
        } catch {
            return DestinationTestResult(ok: false, message: (error as? Failure)?.message ?? "The test did not end. Test again.")
        }
    }

    private func check(_ folder: String) async throws {
        try await checkIsAlone()
        do {
            try await checkPage(folder)
            try await checkIsNotListed()
        } catch {
            // In its own task: this one can be cancelled. It is a nicety, so it does not hold the answer for long.
            try? await Watchdog.value(.standard, progressBased: false, limit: .seconds(15)) { _ in try await removeAll(folder) }
            throw error
        }
        try await checkDelete(folder)
    }

    /// Other files in the bucket could be a backup, or could be public by mistake.
    private func checkIsAlone() async throws {
        let hasOthers = try await step(.list) { try await store.hasObjects(outside: "s/") }
        if hasOthers { throw Failure(message: "This bucket has other files. Make a new bucket only for sharing.") }
    }

    private func checkPage(_ folder: String) async throws {
        // Random, so that no old answer passes for this one.
        let mark = Data("Test \(UUID().uuidString)".utf8)
        let page = Data("<!doctype html><title>Album</title><p>".utf8) + mark + Data("</p>".utf8)
        try await step(.upload) {
            try await store.put(ShareUpload(
                key: folder + "index.html", body: .data(page), contentType: "text/html; charset=utf-8", cacheControl: "no-cache"))
        }
        let answer = try await open(address + "/" + folder + "index.html")
        if answer.leadsAway, hasOwnAddress {
            throw Failure(message: "The public address leads to another address. Enter the last address of that chain.")
        }
        switch answer.status {
        case 200: break
        case 401, 403:
            // The files are public, and this address is about something else; or they are not public.
            if hasOwnAddress, let url = URL(string: bucketAddress + "/" + folder + "index.html"),
               let direct = try? await read(url), direct.status == 200, direct.body == page { throw wrongAddress }
            throw Failure(message: "The key may not upload public files. Import the policy file again.")
        case 429, 500...: throw Failure(message: Self.noAnswer)
        default: throw wrongAddress
        }
        guard answer.body.range(of: mark) != nil else { throw wrongAddress }
        guard answer.body == page, answer.contentType?.lowercased().hasPrefix("text/html") == true else { throw changed }
    }

    private func checkIsNotListed() async throws {
        let failure = Failure(message: "Everybody can list the files in this bucket. Make the bucket itself private.")
        let list = "/?list-type=2&max-keys=1"
        func check(_ answer: SharePublicAnswer) throws {
            if answer.status == 200, answer.body.range(of: Data("<ListBucketResult".utf8)) != nil { throw failure }
            // It said nothing about the list, so it is no pass.
            if answer.status == 429 || answer.status >= 500 { throw Failure(message: Self.noAnswer) }
        }
        try check(try await open(address + list))
        // The bucket has these addresses too, whatever public address the user chose. Not every storage has both, but one of them has
        // to answer.
        var answers = 0
        for address in [bucketAddress, settings.endpoint + "/" + settings.bucket] {
            guard let url = URL(string: address + list) else { continue }
            do {
                try check(try await read(url))
                answers += 1
            } catch let error as URLError {
                try Task.checkCancellation()
                guard Self.isNoAddress(error) else { throw Failure(message: Self.noAnswer) }
            }
        }
        guard answers > 0 else { throw Failure(message: Self.noAnswer) }
    }

    /// There is nothing at this address that could show a list: no host, or none with a certificate for this name.
    private static func isNoAddress(_ error: URLError) -> Bool {
        [.cannotFindHost, .dnsLookupFailed, .serverCertificateUntrusted].contains(error.code)
    }

    private func checkDelete(_ folder: String) async throws {
        try await step(.delete) { try await removeAll(folder) }
        var last = 0
        for attempt in 0..<5 {
            if attempt > 0 { try await Task.sleep(for: settle) }
            last = try await open(address + "/" + folder + "index.html").status
            // An error of the server says nothing about the file.
            if (300..<500).contains(last), last != 429 { return }
        }
        guard last == 200 else { throw Failure(message: Self.noAnswer) }
        throw Failure(message: "People can still open a file that Album deleted. "
            + (hasOwnAddress ? "Turn off the cache of the public address." : "Test again in some minutes."))
    }

    private func removeAll(_ folder: String) async throws {
        try await store.delete([ShareStoredItem(key: folder + "index.html")])
        for attempt in 0..<5 {
            if attempt > 0 { try await Task.sleep(for: settle) }
            let left = try await store.list(prefix: folder)
            if left.isEmpty { return }
            do {
                try await store.delete(left)
            } catch where Self.isRefusal(error) && left.contains(where: { $0.versionID != nil }) {
                // The key could delete the file by its name. The right for versions is in no policy of OVHcloud, so the
                // bucket is the mistake.
                throw ShareWorkError.filesRemain
            }
        }
        throw ShareWorkError.filesRemain
    }

    private static func isRefusal(_ error: any Error) -> Bool {
        switch error {
        case DestinationError.authenticationFailed, DestinationError.accessDenied: true
        default: false
        }
    }

    // MARK: What to do

    private static let noAnswer = "The storage does not answer now. Test again in some minutes."

    private var hasOwnAddress: Bool { settings.publicAddress != nil }
    private var address: String { SharePlace.publicAddress(settings) }
    private var bucketAddress: String {
        var plain = settings
        plain.publicAddress = nil
        return SharePlace.publicAddress(plain)
    }

    private var wrongAddress: Failure {
        Failure(message: "This address does not show the bucket. Check the bucket and the region"
            + (hasOwnAddress ? ", or empty “Public address”." : "."))
    }

    private var changed: Failure {
        Failure(message: "Something changes the files on the way. "
            + (hasOwnAddress ? "Empty “Public address”, then test again." : "Check the endpoint, then test again."))
    }

    private func step<T: Sendable>(_ step: Step, _ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch {
            try Task.checkCancellation()
            throw Failure(message: await words(error, step))
        }
    }

    private func words(_ error: any Error, _ step: Step) async -> String {
        switch error {
        case DestinationError.authenticationFailed, DestinationError.accessDenied:
            switch step {
            case .list: return "The storage refused the key. Check both keys, then import the policy file again."
            case .upload: return "The key may not upload public files. Import the policy file again."
            case .delete: return "The key may not delete files. Import the policy file again."
            }
        case DestinationError.locked, ShareWorkError.filesRemain:
            return "The storage keeps deleted files. Make a new bucket without Object Lock and versioning."
        case DestinationError.misconfigured where step == .list: return Self.noBucket
        case DestinationError.unreachable(let detail) where Self.isAboutTheRegion(detail): return Self.noBucket
        case DestinationError.verificationMismatch: return changed.message
        case DestinationError.unreachable:
            // The library of the storage says only that there is no connection. A look at the endpoint says why.
            guard let url = URL(string: settings.endpoint + "/") else { return Self.noAnswer }
            do { _ = try await read(url) } catch let error as URLError { return Self.words(error, isOwnAddress: false) } catch {}
            return Self.noAnswer
        default: return Self.noAnswer
        }
    }

    private static let noBucket = "There is no bucket with this name in this region. Check the bucket, the region and the endpoint."

    /// The storage has the bucket in another region, or signs with another one.
    private static func isAboutTheRegion(_ detail: String) -> Bool {
        ["AuthorizationHeaderMalformed", "PermanentRedirect", "TemporaryRedirect", "IllegalLocationConstraintException"]
            .contains { detail.hasPrefix($0) }
    }

    private static func words(_ error: URLError, isOwnAddress: Bool) -> String {
        switch error.code {
        case .notConnectedToInternet, .networkConnectionLost:
            "This Mac is not connected to the internet. Connect it, then test again."
        case .cannotFindHost, .dnsLookupFailed:
            "This address does not exist. Check the endpoint" + (isOwnAddress ? ", or empty “Public address”." : ".")
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .appTransportSecurityRequiresSecureConnection:
            "This address has no valid certificate. "
                + (isOwnAddress ? "Empty “Public address” to use the address of the bucket." : "Check the endpoint.")
        default: noAnswer
        }
    }

    private func open(_ address: String) async throws -> SharePublicAnswer {
        guard let url = URL(string: address) else { throw wrongAddress }
        do {
            return try await read(url)
        } catch let error as URLError {
            try Task.checkCancellation()
            throw Failure(message: Self.words(error, isOwnAddress: hasOwnAddress))
        }
    }

    // MARK: The network

    static let network: SharePublicRead = { url in
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let redirects = Redirects()
        let session = URLSession(configuration: configuration, delegate: redirects, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let (body, response) = try await session.data(from: url)
        guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return SharePublicAnswer(
            status: response.statusCode, contentType: response.value(forHTTPHeaderField: "Content-Type"), body: body,
            leadsAway: (300..<400).contains(response.statusCode))
    }

    /// Follows a redirect only on the same host: the page of a link loads its parts from nowhere else.
    private final class Redirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? {
            let from = task.originalRequest?.url, to = request.url
            return from?.host == to?.host && from?.scheme == to?.scheme && from?.port == to?.port ? request : nil
        }
    }
}
