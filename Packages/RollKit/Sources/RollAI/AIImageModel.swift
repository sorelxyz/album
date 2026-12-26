import CoreGraphics
import Foundation

/// One AI edit: a picture, the part to change and what to do there.
public struct AIEditRequest: Sendable {
    /// The start picture at full size, as the person sees it (with its edits and its crop).
    public var image: CGImage
    /// The painted part: a grey picture of any size that covers the whole photo. White = change here. Nil, or a
    /// picture without white, means that the whole photo may change.
    public var mask: CGImage?
    /// What the person wrote.
    public var instruction: String

    public init(image: CGImage, mask: CGImage? = nil, instruction: String) {
        self.image = image
        self.mask = mask
        self.instruction = instruction
    }
}

/// The size of the answer, as the image model names it.
public enum AIResolution: String, Sendable, CaseIterable {
    case oneK = "1K"
    case twoK = "2K"
    case fourK = "4K"

    /// The side of a square answer; other shapes have about the same number of pixels.
    var side: Double {
        switch self {
        case .oneK: 1024
        case .twoK: 2048
        case .fourK: 4096
        }
    }

    /// The long edge of an answer with this width divided by height.
    func longEdge(ratio: Double) -> Double { side * max(ratio, 1 / ratio).squareRoot() }
}

/// An image model that changes a picture. The first picture is the one to change; a second one, when there is one,
/// has the same framing and is white where the first may change.
public protocol AIImageModel: Sendable {
    /// Returns the file of the changed picture (PNG or JPEG). Throws `AIEditError`.
    func edit(prompt: String, images: [Data], aspectRatio: String, resolution: AIResolution) async throws -> Data
}

/// Why an AI edit did not work. No case carries text from the service, so no message can show the key, a header or
/// what was sent.
public enum AIEditError: Error, Sendable, Equatable, CaseIterable {
    case noKey
    case keyNotAccepted
    case noCredit
    case tooManyRequests
    /// The image model does not want to make this change.
    case refused
    case noPictureInAnswer
    case noInternet
    case serviceDown
    case timedOut
    case cancelled
    /// The service did not take the request for another reason.
    case requestNotAccepted
    /// The start picture cannot be read, or is too small.
    case unreadablePicture

    /// One short sentence for the person.
    public var message: String {
        switch self {
        case .noKey: "The AI needs your OpenRouter key."
        case .keyNotAccepted: "OpenRouter does not accept the key. Check it in Settings."
        case .noCredit: "There is no credit left at OpenRouter."
        case .tooManyRequests: "The AI is busy. Try again in a minute."
        case .refused: "The AI does not want to make this change. Try other words."
        case .noPictureInAnswer: "The AI sent no picture. Try again."
        case .noInternet: "There is no internet connection."
        case .serviceDown: "The AI does not work at the moment. Try again later."
        case .timedOut: "The AI took too long. Try again."
        case .cancelled: "Stopped."
        case .requestNotAccepted: "The AI could not do this. Try again."
        case .unreadablePicture: "This picture could not be read."
        }
    }
}

extension AIEditError: LocalizedError {
    public var errorDescription: String? { message }
}
