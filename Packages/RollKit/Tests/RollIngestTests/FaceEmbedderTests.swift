import CoreGraphics
import Foundation
@testable import RollIngest
import XCTest

/// These tests need the AuraFace model, which is never in the repository. They look for it at
/// `$ROLL_FACE_MODEL`, then at `~/Library/Caches/RollDev/models/glintr100.onnx`, and skip without it.
final class FaceEmbedderTests: XCTestCase {
    static var modelURL: URL? {
        let candidates = [
            ProcessInfo.processInfo.environment["ROLL_FACE_MODEL"].map { URL(fileURLWithPath: $0) },
            FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Caches/RollDev/models/glintr100.onnx"),
        ].compactMap { $0 }
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// One embedder for the whole class: loading the 261 MB model takes a moment.
    nonisolated(unsafe) private static var shared: FaceEmbedder?

    private func embedder() throws -> FaceEmbedder {
        let url = try XCTUnwrap(Self.modelURL, "")
        if let shared = Self.shared { return shared }
        let made = try FaceEmbedder(modelURL: url)
        Self.shared = made
        return made
    }

    override func setUpWithError() throws {
        try XCTSkipIf(Self.modelURL == nil, "The AuraFace model is absent; see FaceEmbedderTests.modelURL")
    }

    private func crop(_ url: URL, maxPixel: Int = 2560) throws -> CGImage {
        let image = try Fixtures.image(url, maxPixel: maxPixel)
        let face = try XCTUnwrap(try FaceDetector.detect(cgImage: image).max { $0.rect.width < $1.rect.width })
        return FaceDetector.alignedCrop(cgImage: image, face: face)
    }

    private func cosine(_ a: [Float], _ b: [Float]) -> Float {
        zip(a, b).reduce(0) { $0 + $1.0 * $1.1 }
    }

    func testEmbeddingIsNormalised() throws {
        let vectors = try embedder().embed([try crop(Fixtures.faceOchoa)])
        XCTAssertEqual(vectors.count, 1)
        XCTAssertEqual(vectors[0].count, 512)
        let norm = sqrt(vectors[0].reduce(0) { $0 + $1 * $1 })
        XCTAssertEqual(norm, 1, accuracy: 1e-4)
    }

    /// The same input through ONNX Runtime 1.32 (CPU), L2-normalised, gave these values.
    func testMatchesOnnxRuntimeReference() throws {
        let count = 3 * 112 * 112
        let input = (0..<count).map { Float(sin(Double($0) * 0.001) * 0.9) }
        let output = try embedder().embed(tensor: input, batch: 1)[0]
        let expectedFirst8: [Float] = [-0.044358, 0.032269, 0.004009, -0.002394, -0.030195, -0.043091, 0.036813, 0.016905]
        let expected100: [Float] = [-0.077575, -0.027484, 0.045398, -0.014383]
        for (value, expected) in zip(output.prefix(8), expectedFirst8) { XCTAssertEqual(value, expected, accuracy: 2e-3) }
        for (value, expected) in zip(output[100..<104], expected100) { XCTAssertEqual(value, expected, accuracy: 2e-3) }
    }

    func testSamePersonIsCloseAndOtherPersonIsFar() throws {
        let embedder = try embedder()
        let vectors = try embedder.embed([
            try crop(Fixtures.faceOchoa),
            try crop(Fixtures.faceOchoa, maxPixel: 700),
            try crop(Fixtures.faceArmstrong),
        ])
        XCTAssertEqual(vectors.count, 3)
        XCTAssertGreaterThan(cosine(vectors[0], vectors[1]), 0.8, "the same photo at another size")
        XCTAssertLessThan(cosine(vectors[0], vectors[2]), 0.3, "two different people")
    }
}
