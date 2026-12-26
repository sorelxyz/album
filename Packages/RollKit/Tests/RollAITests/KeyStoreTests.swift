import Foundation
import Security
import XCTest

@testable import RollAI

/// The keychain, with a service name that only this test uses and that is empty again at the end.
final class KeyStoreTests: XCTestCase {
    private let store = OpenRouterKeyStore(service: "app.roll.openrouter.tests.\(UUID().uuidString)")

    override func tearDownWithError() throws {
        try store.remove()
        XCTAssertNil(try store.lastFour(), "test items must be removed")
    }

    func testSaveReadReplaceRemove() throws {
        let first = try XCTUnwrap(OpenRouterKey("sk-or-v1-first-0000001111")), second = try XCTUnwrap(OpenRouterKey("sk-or-v1-second-0000002222"))
        XCTAssertNil(try store.read(mayAsk: false))
        XCTAssertNil(try store.lastFour())

        try store.save(first)
        XCTAssertEqual(try store.read(mayAsk: false), first)
        XCTAssertEqual(try store.read(mayAsk: true), first)
        XCTAssertEqual(try store.lastFour(), "1111")

        try store.save(second)
        XCTAssertEqual(try store.read(mayAsk: false), second)
        XCTAssertEqual(try store.lastFour(), "2222")

        try store.remove()
        XCTAssertNil(try store.read(mayAsk: false))
        XCTAssertNoThrow(try store.remove(), "no key is not an error")
    }

    /// A silent read leaves macOS free to ask again later.
    func testASilentReadKeepsTheDialogsOfOthers() throws {
        _ = try store.read(mayAsk: false)
        var allowed: DarwinBoolean = false
        XCTAssertEqual(SecKeychainGetUserInteractionAllowed(&allowed), errSecSuccess)
        XCTAssertTrue(allowed.boolValue)
    }

    /// Tests are Debug builds: they can never reach the key of the installed app.
    func testDebugBuildsHaveTheirOwnKey() {
        XCTAssertEqual(OpenRouterKeyStore.defaultService, "app.roll.openrouter.dev")
    }

    func testInMemory() throws {
        let store = InMemoryKeyStore()
        XCTAssertNil(try store.read(mayAsk: true))
        try store.save(try XCTUnwrap(OpenRouterKey("sk-or-v1-memory-00003333")))
        XCTAssertEqual(try store.lastFour(), "3333")
        try store.remove()
        XCTAssertNil(try store.read(mayAsk: true))
    }
}
