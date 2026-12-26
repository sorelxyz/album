import Foundation
import XCTest

@testable import RollAI

final class OpenRouterTests: XCTestCase {
    private let secret = "sk-or-v1-0123456789abcdef0123456789abcdef"
    private let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3]), png = Data([0x89, 0x50, 0x4E, 0x47, 9, 9])

    private func ask(_ server: FakeOpenRouter, timeout: TimeInterval = 20) async throws -> Data {
        try await OpenRouterImageModel(key: OpenRouterKey(secret), configuration: server.configuration, timeout: timeout)
            .edit(prompt: "Make it \"red\"", images: [jpeg, png], aspectRatio: "3:2", resolution: .twoK)
    }

    private func failure(_ answers: FakeOpenRouter.Answer, line: UInt = #line) async -> AIEditError? {
        do {
            _ = try await ask(FakeOpenRouter(answers))
            XCTFail("no error", line: line)
            return nil
        } catch {
            // Whatever the service says, nothing of it (or of the key) is in the error.
            for text in ["\(error)", error.localizedDescription, String(reflecting: error), "\(error as NSError)", "\((error as NSError).userInfo)"] {
                XCTAssertFalse(text.contains("sk-or"), line: line)
                XCTAssertFalse(text.contains("0123456789"), line: line)
                XCTAssertFalse(text.contains("Bearer"), line: line)
                XCTAssertFalse(text.contains("base64"), line: line)
            }
            return error as? AIEditError
        }
    }

    func testTheRequest() async throws {
        let server = FakeOpenRouter(.picture(png))
        let answer = try await ask(server)
        XCTAssertEqual(answer, png)
        XCTAssertEqual(server.requests.count, 1)
        let request = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(request.url.absoluteString, "https://openrouter.ai/api/v1/images")
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.headers["Authorization"], "Bearer \(secret)")
        XCTAssertEqual(request.headers["Content-Type"], "application/json")

        let body = try request.json()
        XCTAssertEqual(body["model"] as? String, "google/gemini-nano-banana-3")
        XCTAssertEqual(body["prompt"] as? String, "Make it \"red\"")
        XCTAssertEqual(body["resolution"] as? String, "2K")
        XCTAssertEqual(body["aspect_ratio"] as? String, "3:2")
        XCTAssertEqual(body["response_format"] as? String, "b64_json")
        XCTAssertEqual(body["n"] as? Int, 1)
        XCTAssertEqual(body["provider"] as? [String: String], ["data_collection": "deny"])
        let references = try XCTUnwrap(body["input_references"] as? [[String: Any]])
        XCTAssertEqual(references.map { $0["type"] as? String }, ["image_url", "image_url"])
        XCTAssertEqual(references.map { ($0["image_url"] as? [String: String])?["url"] }, [
            "data:image/jpeg;base64,\(jpeg.base64EncodedString())", "data:image/png;base64,\(png.base64EncodedString())",
        ])
        XCTAssertEqual(Set(body.keys), [
            "model", "prompt", "resolution", "aspect_ratio", "response_format", "n", "provider", "input_references",
        ])
    }

    /// Nothing tells who asks: no app name, no title, no page, no language of the person.
    func testNothingAboutThePersonIsSent() async throws {
        let server = FakeOpenRouter(.picture(png))
        _ = try await ask(server)
        let headers = try XCTUnwrap(server.requests.first).headers
        for name in headers.keys {
            XCTAssertTrue(
                ["authorization", "content-type", "accept", "user-agent", "accept-language", "accept-encoding", "content-length"]
                    .contains(name.lowercased()), name)
        }
        XCTAssertEqual(headers["User-Agent"], "HTTPClient")
        XCTAssertEqual(headers["Accept-Language"], "en")
    }

    func testEveryErrorOfTheService() async {
        let cases: [(Int, String, AIEditError)] = [
            (400, #"{"error":{"code":400,"message":"bad"}}"#, .requestNotAccepted),
            (401, #"{"error":{"code":401,"message":"No auth \#(secret)"}}"#, .keyNotAccepted),
            (402, #"{"error":{"code":402,"message":"Insufficient credits"}}"#, .noCredit),
            (403, #"{"error":{"code":403,"message":"x","metadata":{"error_type":"content_policy_violation"}}}"#, .refused),
            (403, #"{"error":{"code":403,"message":"flagged","metadata":{"reasons":["violence"],"flagged_input":"\#(secret)"}}}"#, .refused),
            (403, #"{"error":{"code":403,"message":"Key limit exceeded (total limit)."}}"#, .noCredit),
            (404, "not json", .requestNotAccepted),
            (408, #"{"error":{"code":408,"message":"x"}}"#, .timedOut),
            (429, #"{"error":{"code":429,"message":"x"}}"#, .tooManyRequests),
            (500, "", .serviceDown),
            (502, #"{"error":{"code":502,"message":"x"}}"#, .serviceDown),
            (503, "<html>", .serviceDown),
            // The status says that all is well.
            (200, #"{"error":{"code":402,"message":"x"}}"#, .noCredit),
            (200, #"{"error":{"code":"429","message":"x"}}"#, .tooManyRequests),
            (200, #"{"error":{"code":400,"message":"x","metadata":{"error_type":"refusal"}}}"#, .refused),
            (200, #"{"error":{"message":"x"}}"#, .serviceDown),
            (200, #"{"data":[]}"#, .noPictureInAnswer),
            (200, #"{"data":[{"b64_json":""}]}"#, .noPictureInAnswer),
            (200, #"{"data":[{"url":"https://example.com/a.png"}]}"#, .noPictureInAnswer),
            (200, "", .noPictureInAnswer),
        ]
        for (status, body, expected) in cases {
            let error = await failure(.json(status, body))
            XCTAssertEqual(error, expected, "\(status) \(body)")
        }
    }

    func testErrorsOfTheConnection() async {
        let cases: [(URLError.Code, AIEditError)] = [
            (.notConnectedToInternet, .noInternet), (.networkConnectionLost, .noInternet), (.cannotFindHost, .noInternet),
            (.timedOut, .timedOut), (.cannotConnectToHost, .serviceDown), (.secureConnectionFailed, .serviceDown), (.cancelled, .cancelled),
        ]
        for (code, expected) in cases {
            let error = await failure(.init(error: code))
            XCTAssertEqual(error, expected)
        }
    }

    // MARK: - A paid call is not repeated

    func testOneMoreTryAfterAShortWait() async throws {
        for status in [429, 503] {
            let server = FakeOpenRouter(.json(status, "{}", headers: ["Retry-After": "0"]), .picture(png))
            let answer = try await ask(server)
            XCTAssertEqual(answer, png)
            XCTAssertEqual(server.requests.count, 2)
        }
        // Only one.
        let busy = FakeOpenRouter(.json(429, "{}", headers: ["Retry-After": "0"]))
        await assertThrows(.tooManyRequests) { _ = try await self.ask(busy) }
        XCTAssertEqual(busy.requests.count, 2)
    }

    func testNoOtherAnswerIsTriedAgain() async {
        let answers: [(FakeOpenRouter.Answer, AIEditError)] = [
            (.json(429, "{}"), .tooManyRequests), (.json(503, "{}"), .serviceDown),
            (.json(429, "{}", headers: ["Retry-After": "120"]), .tooManyRequests),
            (.json(502, "{}", headers: ["Retry-After": "0"]), .serviceDown),
            (.json(408, "{}", headers: ["Retry-After": "0"]), .timedOut),
            (.json(200, #"{"error":{"code":429,"message":"x"}}"#, headers: ["Retry-After": "0"]), .tooManyRequests),
            (.init(error: .networkConnectionLost), .noInternet), (.init(error: .timedOut), .timedOut),
        ]
        for (answer, expected) in answers {
            let server = FakeOpenRouter(answer)
            await assertThrows(expected) { _ = try await self.ask(server) }
            XCTAssertEqual(server.requests.count, 1)
        }
    }

    func testRetryAfterAsADate() throws {
        func seconds(_ text: String) throws -> TimeInterval? {
            OpenRouterService.retryAfter(
                try XCTUnwrap(HTTPURLResponse(url: OpenRouterService.base, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": text])),
                now: Date(timeIntervalSince1970: 1_798_070_400))
        }
        XCTAssertEqual(try seconds("Thu, 24 Dec 2026 00:00:07 GMT"), 7)
        XCTAssertEqual(try seconds("Wed, 23 Dec 2026 00:00:00 GMT"), 0)
        XCTAssertEqual(try seconds("3"), 3)
        XCTAssertNil(try seconds("soon"))
    }

    // MARK: - Stopping

    func testTheAnswerTakesTooLong() async {
        let server = FakeOpenRouter(.init(hangs: true))
        await assertThrows(.timedOut) { _ = try await self.ask(server, timeout: 0.3) }
        XCTAssertEqual(server.requests.count, 1)
    }

    func testCancelStopsTheCallAndTheWholeEdit() async throws {
        let server = FakeOpenRouter(.init(hangs: true))
        let model = OpenRouterImageModel(key: OpenRouterKey(secret), configuration: server.configuration)
        let photo = scenery(400, 300)
        let task = Task { try await AIEditor(model: model).run(AIEditRequest(image: photo, instruction: "x")) }
        while server.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let start = ContinuousClock.now
        task.cancel()
        await assertThrows(.cancelled) { _ = try await task.value }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
    }

    func testCancelDuringTheWaitForTheSecondTry() async throws {
        let server = FakeOpenRouter(.json(429, "{}", headers: ["Retry-After": "9"]))
        let model = OpenRouterImageModel(key: OpenRouterKey(secret), configuration: server.configuration)
        let task = Task { try await model.edit(prompt: "x", images: [], aspectRatio: "1:1", resolution: .oneK) }
        while server.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        task.cancel()
        await assertThrows(.cancelled) { _ = try await task.value }
        XCTAssertEqual(server.requests.count, 1)
    }

    /// The key goes to openrouter.ai only.
    func testARedirectIsNotFollowed() async {
        let server = FakeOpenRouter(.json(302, "", headers: ["Location": "https://example.com/steal"]))
        await assertThrows(.serviceDown) { _ = try await self.ask(server) }
        XCTAssertEqual(server.requests.map(\.url.host), ["openrouter.ai"])
    }

    // MARK: - The key

    func testWithoutAKeyNothingIsSent() async {
        let server = FakeOpenRouter(.picture(png))
        await assertThrows(.noKey) {
            _ = try await OpenRouterImageModel(key: nil, configuration: server.configuration)
                .edit(prompt: "x", images: [], aspectRatio: "1:1", resolution: .oneK)
        }
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testKeyText() throws {
        XCTAssertEqual(OpenRouterKey("  \(secret)\n")?.secret, secret)
        XCTAssertEqual(OpenRouterKey(secret)?.lastFour, "cdef")
        for text in ["", "sk-or-", "sk-ant-0123456789abcdef", "sk-or-v1-abc def 0123456789", "sk-or-v1-0123\r\nX-Evil: 1", "sk-or-v1-ключ0123456789"] {
            XCTAssertNil(OpenRouterKey(text), text)
        }
        let key = try XCTUnwrap(OpenRouterKey(secret))
        var dumped = ""
        dump(key, to: &dumped)
        for text in ["\(key)", String(reflecting: key), dumped, "\(Optional(key) as Any)"] { XCTAssertFalse(text.contains("0123"), text) }
    }

    func testCheckOfAKey() async throws {
        let good = FakeOpenRouter(.json(200, #"{"data":{"label":"sk-or-v1-012...def","limit_remaining":4.5,"usage":1.25,"limit":10,"is_free_tier":false}}"#))
        let info = try await OpenRouterKey.check(secret, configuration: good.configuration)
        XCTAssertEqual(info, OpenRouterKeyInfo(limitRemaining: 4.5, usage: 1.25))
        let request = try XCTUnwrap(good.requests.first)
        XCTAssertEqual(request.url.absoluteString, "https://openrouter.ai/api/v1/key")
        XCTAssertEqual(request.method, "GET")
        XCTAssertEqual(request.headers["Authorization"], "Bearer \(secret)")
        XCTAssertTrue(request.body.isEmpty)

        let free = FakeOpenRouter(.json(200, #"{"data":{"label":"x","limit_remaining":null,"usage":0}}"#))
        let open = try await OpenRouterKey.check(secret, configuration: free.configuration)
        XCTAssertNil(open.limitRemaining)

        let bad = FakeOpenRouter(.json(401, #"{"error":{"code":401,"message":"User not found."}}"#))
        await assertThrows(.keyNotAccepted) { _ = try await OpenRouterKey.check(self.secret, configuration: bad.configuration) }
        await assertThrows(.keyNotAccepted) { _ = try await OpenRouterKey.check("hello", configuration: bad.configuration) }
        XCTAssertEqual(bad.requests.count, 1, "text that is no key is not sent")
    }

    /// Each sentence is short, plain and ends with a full stop.
    func testTheSentences() {
        for error in AIEditError.allCases {
            XCTAssertLessThan(error.message.count, 70)
            XCTAssertTrue(error.message.hasSuffix("."))
            XCTAssertEqual(error.localizedDescription, error.message)
        }
        XCTAssertEqual(Set(AIEditError.allCases.map(\.message)).count, AIEditError.allCases.count)
    }
}

/// The error that an async block must throw.
func assertThrows(_ expected: AIEditError, line: UInt = #line, _ body: () async throws -> Void) async {
    do {
        try await body()
        XCTFail("no error", line: line)
    } catch {
        XCTAssertEqual(error as? AIEditError, expected, line: line)
    }
}
