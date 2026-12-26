import Foundation
import RollCore
@testable import RollEngine
import Synchronization
import XCTest

/// A helper that takes every message and never answers: short reads give up with a typed timeout, the reads that
/// cannot throw answer with their stand-ins, and calls that change data keep waiting.
final class XPCTimeoutTests: XCTestCase {
    private var server: SilentServer!
    private var client: XPCEngineClient!

    override func setUp() {
        server = SilentServer()
        client = XPCEngineClient(
            endpoint: server.endpoint, catalogPath: URL(fileURLWithPath: "/tmp/none.sqlite"),
            shortReadTimeout: .milliseconds(300))
    }

    override func tearDown() {
        client.invalidate()
        server.invalidate()
    }

    func testShortReadsTimeOutWithATypedError() async throws {
        let started = ContinuousClock.now
        do {
            _ = try await client.checkedSetupState()
            XCTFail("a helper that never answers must not count as an answer")
        } catch {
            XCTAssertEqual(error as? XPCEngineError, .timedOut("setupState"))
        }
        do {
            _ = try await client.checkedStatus()
            XCTFail("expected a timeout")
        } catch {
            XCTAssertEqual(error as? XPCEngineError, .timedOut("status"))
        }
        do {
            _ = try await client.checkedRecoveryStatus()
            XCTFail("\"nothing runs\" would end a page that waits for a library")
        } catch {
            XCTAssertEqual(error as? XPCEngineError, .timedOut("recoveryStatus"))
        }
        do {
            _ = try await client.checkedKeysStatus()
            XCTFail("\"this Mac is the active one\" and \"never tested\" would be guesses")
        } catch {
            XCTAssertEqual(error as? XPCEngineError, .timedOut("keysStatus"))
        }
        // The reads that cannot throw answer with their stand-ins after the time limit.
        let status = await client.status()
        guard case .attention = status.health else { return XCTFail("\(status.health)") }
        let setup = await client.setupState()
        XCTAssertEqual(setup, SetupState(hasKeys: false, destinations: []))
        let cards = await client.cards()
        XCTAssertEqual(cards, [])
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(10))
    }

    /// "No links" would mean that every link is gone, while people can still open them.
    func testSharesThrowWhenTheHelperDoesNotAnswer() async {
        do {
            _ = try await client.shares()
            XCTFail("expected a timeout")
        } catch {
            XCTAssertEqual(error as? XPCEngineError, .timedOut("shares"))
        }
        do {
            _ = try await client.shareStorage()
            XCTFail("expected a timeout")
        } catch {
            XCTAssertEqual(error as? XPCEngineError, .timedOut("shareStorage"))
        }
    }

    /// The edit panel must never show defaults for an edit it could not read (the next slider move would
    /// overwrite the saved edit).
    func testEditThrowsWhenTheHelperDoesNotAnswer() async {
        do {
            _ = try await client.edit(assetID: 1)
            XCTFail("expected a timeout")
        } catch {
            XCTAssertEqual(error as? XPCEngineError, .timedOut("edit"))
        }
    }

    /// The helper ends the test of a storage by itself. Only a helper that is gone lets the app run into its own limit.
    func testTheTestOfAStorageHasALimitAfterTheOneOfTheHelper() throws {
        let test = ShareStorageTest(
            settings: .init(endpoint: "https://s3.example.test", region: "r", bucket: "b", accessKeyID: "k"),
            store: MemoryShareStore(), read: { _ in throw URLError(.timedOut) })
        XCTAssertGreaterThan(try XCTUnwrap(XPCEngineClient.limits["testShareStorage"]), test.limit + .seconds(30))
    }

    func testCallsThatChangeDataHaveNoTimeLimit() async throws {
        let finished = Counter()
        let client = self.client!
        let save = Task { @Sendable in
            try? await client.saveEdit(assetID: 1, recipe: EditRecipe())
            finished.add()
        }
        let purge = Task { @Sendable in
            _ = try? await client.purgeDeleted(ids: [1])
            finished.add()
        }
        try await Task.sleep(for: .seconds(1.5))
        XCTAssertEqual(finished.value, 0, "a save or purge must wait for the helper, not give up")
        XCTAssertGreaterThanOrEqual(server.received, 2)
        client.invalidate()
        _ = await (save.value, purge.value)
    }

    func testShortReadsListMatchesTheRequests() {
        let methods = Set(XPCCodecTests.allRequests.map(\.method))
        XCTAssertTrue(XPCEngineClient.shortReads.isSubset(of: methods), "\(XPCEngineClient.shortReads.subtracting(methods))")
        for method in ["saveEdit", "revertEdit", "purgeDeleted", "removeFromOVH", "restoreKeys", "originalURL",
                       "testDestination", "startImport", "cleanCard", "setupKeys", "confirmRecoveryKey",
                       "saveDestination", "deleteAssets", "restoreAssets", "mergePeople", "renamePerson",
                       "saveReviewRecipe", "reviewEditSource", "renderReviewItem",
                       "findLibrary", "recoverLibrary", "testRecovery", "changePassphrase", "checkPaperKey",
                       "takeOverLibrary", "takeOverLibraryWithoutNewerWork", "backUpLibraryDataNow", "emptyCard"] {
            XCTAssertFalse(XPCEngineClient.shortReads.contains(method), method)
        }
    }
}

/// An anonymous XPC listener whose exported object keeps every reply and never calls it.
final class SilentServer: NSObject, NSXPCListenerDelegate, RollXPCProtocol, @unchecked Sendable {
    private let listener = NSXPCListener.anonymous()
    private let lock = NSLock()
    /// Kept so the messages stay unanswered (an XPC reply block that is released answers with an error).
    private var replies: [(Data?, String?) -> Void] = []

    override init() {
        super.init()
        listener.delegate = self
        listener.resume()
    }

    var endpoint: NSXPCListenerEndpoint { listener.endpoint }
    var received: Int { lock.withLock { replies.count } }

    func invalidate() { listener.invalidate() }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        connection.exportedInterface = RollXPC.serverInterface()
        connection.exportedObject = self
        connection.remoteObjectInterface = RollXPC.clientInterface()
        connection.resume()
        return true
    }

    func call(_ request: Data, reply: @escaping (Data?, String?) -> Void) {
        lock.withLock { replies.append(reply) }
    }

    func subscribe(_ client: RollXPCClientProtocol) {}
}

final class Counter: Sendable {
    private let count = Mutex(0)
    func add() { count.withLock { $0 += 1 } }
    var value: Int { count.withLock { $0 } }
}
