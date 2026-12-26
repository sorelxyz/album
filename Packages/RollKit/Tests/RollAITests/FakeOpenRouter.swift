import Foundation

@testable import RollAI

/// OpenRouter without network: every request of a session with `configuration` ends here.
final class FakeOpenRouter: @unchecked Sendable {
    struct Answer: Sendable {
        var status = 200
        var headers: [String: String] = [:]
        var body = Data()
        var error: URLError.Code?
        /// Never answers.
        var hangs = false

        static func json(_ status: Int, _ text: String, headers: [String: String] = [:]) -> Answer {
            Answer(status: status, headers: headers, body: Data(text.utf8))
        }

        static func picture(_ data: Data) -> Answer {
            json(200, #"{"created":1,"data":[{"b64_json":"\#(data.base64EncodedString())","media_type":"image/png"}],"usage":{"cost":0.05}}"#)
        }
    }

    struct Request: Sendable {
        var url: URL
        var method: String
        var headers: [String: String]
        var body: Data

        func json() throws -> [String: Any] { try JSONSerialization.jsonObject(with: body) as? [String: Any] ?? [:] }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var servers: [String: FakeOpenRouter] = [:]
    private static let name = "X-Fake-Server"

    private let id = UUID().uuidString
    private let lock = NSLock()
    private var answers: [Answer]
    private var received: [Request] = []
    var requests: [Request] { lock.withLock { received } }

    /// Gives these answers one after the other; the last one again and again.
    init(_ answers: Answer...) {
        self.answers = answers
        Self.lock.withLock { Self.servers[id] = self }
    }

    var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Wire.self]
        configuration.httpAdditionalHeaders = [Self.name: id]
        return configuration
    }

    private func answer(_ request: Request) -> Answer {
        lock.withLock {
            received.append(request)
            return answers.count > 1 ? answers.removeFirst() : answers[0]
        }
    }

    private final class Wire: URLProtocol, @unchecked Sendable {
        override static func canInit(with request: URLRequest) -> Bool { true }
        override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            var headers = request.allHTTPHeaderFields ?? [:]
            guard let id = headers.removeValue(forKey: FakeOpenRouter.name),
                  let server = FakeOpenRouter.lock.withLock({ FakeOpenRouter.servers[id] })
            else { return }
            var body = request.httpBody ?? Data()
            if let stream = request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 65536)
                while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[0..<count]) }
                stream.close()
            }
            let answer = server.answer(Request(url: request.url!, method: request.httpMethod ?? "", headers: headers, body: body))
            if answer.hangs { return }
            if let error = answer.error {
                client?.urlProtocol(self, didFailWithError: URLError(error, userInfo: [NSLocalizedDescriptionKey: "secret \(headers)"]))
                return
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: answer.headers)!
            if (300..<400).contains(answer.status), let place = answer.headers["Location"], let url = URL(string: place) {
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: url), redirectResponse: response)
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: answer.body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}
