import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
@testable import RollIngest
import XCTest

extension Fixtures {
    /// Public-domain NASA portraits (see `scripts/fetch-fixtures.sh`).
    static var faceOchoa: URL { directory.appendingPathComponent("face-ochoa.jpg") }
    static var faceArmstrong: URL { directory.appendingPathComponent("face-armstrong.jpg") }

    /// The fixture decoded at most `maxPixel` on the long side, upright.
    static func image(_ url: URL, maxPixel: Int = 2560) throws -> CGImage {
        // Outside `XCTUnwrap`: it would turn the skip for an absent fixture into a failure.
        let fixture = try require(url)
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(fixture as CFURL, nil))
        return try XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ] as CFDictionary))
    }
}

final class FaceDetectorTests: XCTestCase {
    func testDetectsFacesInFixture() throws {
        let image = try Fixtures.image(Fixtures.faceOchoa)
        let faces = try FaceDetector.detect(cgImage: image)
        XCTAssertGreaterThanOrEqual(faces.count, 1)
        for face in faces {
            XCTAssertEqual(face.landmarks5.count, 5)
            XCTAssertTrue(CGRect(x: 0, y: 0, width: 1, height: 1).insetBy(dx: -0.01, dy: -0.01).contains(face.rect))
            XCTAssertGreaterThanOrEqual(min(face.rect.width * CGFloat(image.width), face.rect.height * CGFloat(image.height)), 80)
            XCTAssertTrue((0...1).contains(face.quality))
            // Landmarks are inside the face box, eyes above the mouth (origin bottom-left).
            for point in face.landmarks5 {
                XCTAssertTrue(face.rect.insetBy(dx: -0.05, dy: -0.05).contains(point), "\(point) not in \(face.rect)")
            }
            XCTAssertLessThan(face.landmarks5[0].x, face.landmarks5[1].x, "left eye is left of the right eye")
            XCTAssertGreaterThan(face.landmarks5[0].y, face.landmarks5[3].y, "eyes are above the mouth")
        }
    }

    func testAlignedCropIs112() throws {
        let image = try Fixtures.image(Fixtures.faceOchoa)
        let face = try XCTUnwrap(try FaceDetector.detect(cgImage: image).first)
        let crop = FaceDetector.alignedCrop(cgImage: image, face: face)
        XCTAssertEqual(crop.width, 112)
        XCTAssertEqual(crop.height, 112)
        // The face fills the crop: Vision finds it again, with the eyes near the ArcFace template.
        let again = try XCTUnwrap(try FaceDetector.detect(cgImage: crop, minimumFacePixels: 20).first)
        let leftEye = CGPoint(x: again.landmarks5[0].x * 112, y: (1 - again.landmarks5[0].y) * 112)
        XCTAssertEqual(leftEye.x, FaceDetector.arcFaceTemplate[0].x, accuracy: 8)
        XCTAssertEqual(leftEye.y, FaceDetector.arcFaceTemplate[0].y, accuracy: 8)
    }

    func testSmallFacesAreDropped() throws {
        // At 160 px the face is far below 80 px.
        let image = try Fixtures.image(Fixtures.faceOchoa, maxPixel: 160)
        XCTAssertEqual(try FaceDetector.detect(cgImage: image).count, 0)
    }

    func testSimilarityTransformMapsPointsExactly() {
        let template = FaceDetector.arcFaceTemplate
        // A rotated, scaled and moved copy of the template must map back onto it.
        let angle = 0.3, scale = 3.0
        let c = CGFloat(cos(angle) * scale), s = CGFloat(sin(angle) * scale)
        let source = template.map { p -> CGPoint in
            let x: CGFloat = c * p.x - s * p.y + 40
            let y: CGFloat = s * p.x + c * p.y - 7
            return CGPoint(x: x, y: y)
        }
        let t = FaceDetector.similarity(from: source, to: template)
        for (s, d) in zip(source, template) {
            let x: Double = t.p * Double(s.x) - t.q * Double(s.y) + t.tx
            let y: Double = t.q * Double(s.x) + t.p * Double(s.y) + t.ty
            XCTAssertEqual(x, Double(d.x), accuracy: 1e-6)
            XCTAssertEqual(y, Double(d.y), accuracy: 1e-6)
        }
    }
}

final class FaceModelStoreTests: XCTestCase {
    func testModelPathAndPinnedSource() {
        let appSupport = URL(fileURLWithPath: "/tmp/RollAppSupport", isDirectory: true)
        XCTAssertEqual(
            FaceModelStore.modelURL(appSupport: appSupport).path,
            "/tmp/RollAppSupport/models/auraface-v1-glintr100.onnx")
        XCTAssertEqual(
            FaceModelStore.sourceURL.absoluteString,
            "https://huggingface.co/fal/AuraFace-v1/resolve/\(FaceModelStore.commit)/glintr100.onnx")
        XCTAssertEqual(FaceModelStore.commit.count, 40)
        XCTAssertEqual(FaceModelStore.sha256.count, 64)
    }

    func testInstallChecksTheHashAndRenames() async throws {
        let dir = try makeTemporaryDirectory(self)
        let source = dir.appendingPathComponent("source.onnx")
        let bytes = Data("not a real model".utf8)
        try bytes.write(to: source)
        let target = dir.appendingPathComponent("models/model.onnx")
        let good = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()

        do {
            try await FaceModelStore.install(from: source, expectedSHA256: String(repeating: "0", count: 64), to: target)
            XCTFail("a wrong hash must throw")
        } catch FaceModelError.checksumMismatch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path + ".partial"))

        try await FaceModelStore.install(from: source, expectedSHA256: good, to: target)
        XCTAssertEqual(try Data(contentsOf: target), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path + ".partial"))
    }
}
