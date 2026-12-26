import Foundation

/// Google's image model, through OpenRouter.
public struct OpenRouterImageModel: AIImageModel {
    /// The one image model of the app.
    public static let modelID = "google/gemini-nano-banana-3"
    /// How long one answer may take. A large picture takes the model a minute or two.
    public static let timeout: TimeInterval = 180
    /// A longer wait than this is an error for the person, not a silent pause.
    static let longestRetryAfter: TimeInterval = 10

    private let key: OpenRouterKey?
    private let configuration: URLSessionConfiguration
    private let timeout: TimeInterval

    /// `key` nil: every edit throws `noKey`.
    public init(
        key: OpenRouterKey?, configuration: URLSessionConfiguration = .ephemeral, timeout: TimeInterval = OpenRouterImageModel.timeout
    ) {
        self.key = key
        self.configuration = configuration
        self.timeout = timeout
    }

    /// One paid call. It is sent a second time only after 429 or 503 with a short `Retry-After`: then OpenRouter
    /// made no picture. After a timeout or a lost connection the picture can be paid, so the person decides.
    @concurrent
    public func edit(prompt: String, images: [Data], aspectRatio: String, resolution: AIResolution) async throws -> Data {
        guard let key else { throw AIEditError.noKey }
        let body = try Self.body(prompt: prompt, images: images, aspectRatio: aspectRatio, resolution: resolution)
        let service = OpenRouterService(key: key, configuration: configuration, timeout: timeout)
        defer { service.close() }
        let request = service.request(path: "images", body: body)

        var (data, response) = try await service.send(request)
        if response.statusCode == 429 || response.statusCode == 503,
           let wait = OpenRouterService.retryAfter(response), wait <= Self.longestRetryAfter {
            do { try await Task.sleep(for: .seconds(wait)) } catch { throw AIEditError.cancelled }
            (data, response) = try await service.send(request)
        }
        if let error = OpenRouterService.error(status: response.statusCode, body: data) { throw error }
        return try Self.picture(in: data)
    }

    // MARK: - The request and the answer

    static func body(prompt: String, images: [Data], aspectRatio: String, resolution: AIResolution) throws -> Data {
        struct Body: Encodable {
            struct Reference: Encodable {
                struct Address: Encodable { var url: String }
                var type = "image_url"
                var image_url: Address
            }
            struct Provider: Encodable { var data_collection = "deny" }
            var model: String
            var prompt: String
            var input_references: [Reference]
            var resolution: String
            var aspect_ratio: String
            var response_format = "b64_json"
            var n = 1
            var provider = Provider()
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return try encoder.encode(Body(
            model: modelID, prompt: prompt,
            input_references: images.map {
                .init(image_url: .init(url: "data:\(mediaType(of: $0));base64,\($0.base64EncodedString())"))
            },
            resolution: resolution.rawValue, aspect_ratio: aspectRatio))
    }

    private static func mediaType(of data: Data) -> String {
        data.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "image/png" : "image/jpeg"
    }

    private static func picture(in data: Data) throws -> Data {
        struct Answer: Decodable {
            struct Picture: Decodable { var b64_json: String? }
            var data: [Picture]?
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data),
              let text = answer.data?.first?.b64_json,
              let picture = Data(base64Encoded: text, options: .ignoreUnknownCharacters), !picture.isEmpty
        else { throw AIEditError.noPictureInAnswer }
        return picture
    }
}
