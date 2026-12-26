import Foundation

/// The HTTPS calls to OpenRouter: the headers, the errors, and nothing about the person or the app.
struct OpenRouterService: Sendable {
    static let base = URL(string: "https://openrouter.ai/api/v1/")!

    private let key: OpenRouterKey
    private let timeout: TimeInterval
    private let session: URLSession

    init(key: OpenRouterKey, configuration: URLSessionConfiguration, timeout: TimeInterval) {
        self.key = key
        self.timeout = timeout
        // The session gets a copy; the caller's configuration stays as it is.
        let own = configuration.copy() as? URLSessionConfiguration ?? .ephemeral
        own.timeoutIntervalForRequest = timeout
        own.timeoutIntervalForResource = timeout
        own.waitsForConnectivity = false
        own.urlCache = nil
        own.httpCookieStorage = nil
        own.urlCredentialStorage = nil
        session = URLSession(configuration: own)
    }

    func close() { session.finishTasksAndInvalidate() }

    /// A POST with `body`, or a GET without one.
    func request(path: String, body: Data?) -> URLRequest {
        var request = URLRequest(url: Self.base.appendingPathComponent(path), timeoutInterval: timeout)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.httpBody = body
        request.setValue("Bearer \(key.secret)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        // The system would fill these with the name of the app, the macOS version and the person's languages.
        request.setValue("HTTPClient", forHTTPHeaderField: "User-Agent")
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        return request
    }

    /// Sends the request once. Throws `AIEditError` only.
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request, delegate: NoRedirects())
            guard let response = response as? HTTPURLResponse else { throw AIEditError.serviceDown }
            return (data, response)
        } catch let error as AIEditError {
            throw error
        } catch {
            throw Self.error(for: error)
        }
    }

    // MARK: - Errors

    static func error(for error: any Error) -> AIEditError {
        if error is CancellationError { return .cancelled }
        guard let error = error as? URLError else { return .serviceDown }
        switch error.code {
        case .cancelled:
            return .cancelled
        case .timedOut:
            return .timedOut
        case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed, .internationalRoamingOff, .callIsActive,
             .cannotFindHost, .dnsLookupFailed:
            return .noInternet
        default:
            return .serviceDown
        }
    }

    /// The error of an answer, nil when it is a success. OpenRouter also puts errors into answers with status 200.
    static func error(status: Int, body: Data) -> AIEditError? {
        let details = try? JSONDecoder().decode(ErrorAnswer.self, from: body).error
        if (200..<300).contains(status), details == nil { return nil }
        // Inside a 200 the code of the error counts.
        let code = (200..<300).contains(status) ? details?.code ?? 0 : status
        let type = details?.metadata?.error_type?.lowercased() ?? ""
        if ["policy", "refusal", "moderation", "safety"].contains(where: type.contains) { return .refused }
        switch code {
        case 401: return .keyNotAccepted
        case 402: return .noCredit
        // OpenRouter also answers 403 when the key reached the limit that its owner gave it.
        case 403: return (details?.message ?? "").lowercased().contains("key limit") ? .noCredit : .refused
        case 408, 504: return .timedOut
        case 429: return .tooManyRequests
        case 400..<500: return .requestNotAccepted
        default: return .serviceDown
        }
    }

    private struct ErrorAnswer: Decodable {
        struct Details: Decodable {
            struct Metadata: Decodable {
                var error_type: String?

                init(from decoder: any Decoder) throws {
                    let container = try? decoder.container(keyedBy: Keys.self)
                    error_type = try? container?.decodeIfPresent(String.self, forKey: .error_type)
                }

                enum Keys: String, CodingKey { case error_type }
            }

            var code: Int?
            var message: String?
            var metadata: Metadata?

            enum Keys: String, CodingKey { case code, message, metadata }

            // Lenient: the code can be a number or text, and an unknown shape is still an error.
            init(from decoder: any Decoder) throws {
                guard let container = try? decoder.container(keyedBy: Keys.self) else { return }
                code = (try? container.decode(Int.self, forKey: .code))
                    ?? (try? container.decode(String.self, forKey: .code)).flatMap { Int($0) }
                message = try? container.decode(String.self, forKey: .message)
                metadata = try? container.decode(Metadata.self, forKey: .metadata)
            }
        }

        var error: Details
    }

    /// The seconds of a `Retry-After` header: a number, or a date.
    static func retryAfter(_ response: HTTPURLResponse, now: Date = Date()) -> TimeInterval? {
        guard let text = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) else { return nil }
        if let seconds = TimeInterval(text), seconds.isFinite { return max(0, seconds) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: text).map { max(0, $0.timeIntervalSince(now)) }
    }
}

/// The key goes to openrouter.ai and nowhere else: a redirect is not followed.
private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? { nil }
}
