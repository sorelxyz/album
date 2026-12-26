import Foundation
import RollAI
import Synchronization
import XCTest
@testable import Roll

/// The OpenRouter key in the settings.
@MainActor
final class AISettingsTests: XCTestCase {
    private let good = "sk-or-v1-0123456789abcdef4f2a"

    private final class Calls: Sendable {
        let asked = Mutex<[String]>([])
    }

    private func model(
        _ keys: any OpenRouterKeyStoring, calls: Calls = Calls(), answer: Result<OpenRouterKeyInfo, AIEditError> = .success(OpenRouterKeyInfo())
    ) -> AIKeyModel {
        AIKeyModel(keys: keys) { text in
            calls.asked.withLock { $0.append(text) }
            return try answer.get()
        }
    }

    private struct BrokenStore: OpenRouterKeyStoring {
        struct Broken: Error {}
        func read(mayAsk: Bool) throws -> OpenRouterKey? { throw Broken() }
        func save(_ key: OpenRouterKey) throws { throw Broken() }
        func remove() throws { throw Broken() }
        func lastFour() throws -> String? { nil }
    }

    func testAKeyThatWorksIsSaved() async throws {
        let keys = InMemoryKeyStore(), model = model(keys)
        await model.load()
        XCTAssertNil(model.lastFour)
        XCTAssertFalse(model.canSave)
        model.typed = "  \(good)\n"
        XCTAssertTrue(model.canSave)
        await model.save()
        XCTAssertEqual(try keys.lastFour(), "4f2a")
        XCTAssertEqual(model.lastFour, "4f2a")
        XCTAssertEqual(model.typed, "", "the key does not stay on the screen")
        XCTAssertEqual(model.note, "The key works. It is only in the keychain of this Mac.")
        await model.remove()
        XCTAssertNil(model.lastFour)
        XCTAssertNil(try keys.lastFour())
        XCTAssertNil(model.note)
    }

    func testTextThatIsNoKeyIsNotSentAnywhere() async throws {
        let keys = InMemoryKeyStore(), calls = Calls(), model = model(keys, calls: calls)
        model.typed = "hello"
        await model.save()
        XCTAssertEqual(model.note, AIKeyModel.noKey)
        XCTAssertEqual(calls.asked.withLock { $0 }, [])
        XCTAssertNil(try keys.lastFour())
        model.typed = "hello2"
        XCTAssertNil(model.note, "the line goes when the user types on")
    }

    func testAKeyThatOpenRouterDoesNotKnowIsNotSaved() async throws {
        let keys = InMemoryKeyStore(), model = model(keys, answer: .failure(.keyNotAccepted))
        model.typed = good
        await model.save()
        XCTAssertEqual(model.note, AIKeyModel.notAccepted)
        XCTAssertEqual(model.typed, good)
        XCTAssertNil(model.lastFour)
        XCTAssertNil(try keys.lastFour())
    }

    func testWithoutInternetTheKeyIsSavedAndTheLineSaysSo() async throws {
        for error in [AIEditError.noInternet, .timedOut, .serviceDown] {
            let keys = InMemoryKeyStore(), model = model(keys, answer: .failure(error))
            model.typed = good
            await model.save()
            XCTAssertEqual(try keys.lastFour(), "4f2a")
            XCTAssertEqual(model.lastFour, "4f2a")
            XCTAssertEqual(model.note, "The key is saved, but it could not be checked. \(error.message)")
        }
    }

    func testAKeyWithoutMoneyIsSavedAndTheLineSaysSo() async throws {
        let keys = InMemoryKeyStore(), model = model(keys, answer: .success(OpenRouterKeyInfo(limitRemaining: 0, usage: 5)))
        model.typed = good
        await model.save()
        XCTAssertEqual(try keys.lastFour(), "4f2a")
        XCTAssertEqual(model.note, AIKeyModel.used)
    }

    func testAKeychainThatDoesNotWork() async {
        let model = model(BrokenStore())
        await model.load()
        XCTAssertTrue(model.isLoaded)
        model.typed = good
        await model.save()
        XCTAssertEqual(model.note, AIKeyModel.notSaved)
        XCTAssertEqual(model.typed, good)
        XCTAssertNil(model.lastFour)
    }

    /// A saved key shows its last four characters, and nobody is asked about it.
    func testASavedKeyIsOnlyItsLastFourCharacters() async {
        let calls = Calls(), model = model(InMemoryKeyStore(key: OpenRouterKey(good)), calls: calls)
        await model.load()
        XCTAssertEqual(model.lastFour, "4f2a")
        XCTAssertEqual(model.typed, "")
        XCTAssertEqual(calls.asked.withLock { $0 }, [])
    }
}
