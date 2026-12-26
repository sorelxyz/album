import CoreImage
import Foundation
import XCTest

@testable import RollCrypto

final class RecoverySheetTests: XCTestCase {
    func testTextContainsKeyRecipientAndDate() {
        let identity = AgeIdentity.generate()
        let created = Date(timeIntervalSince1970: 1_797_724_800)  // 2026-12-20T00:00:00Z
        let text = RecoverySheet.text(for: identity, created: created)

        XCTAssertTrue(text.contains(identity.bech32))
        XCTAssertTrue(text.contains(identity.recipient.bech32))
        XCTAssertTrue(text.contains("2026-12-20"))
        XCTAssertTrue(text.contains("age -d -i"))
    }

    func testQRCodeDecodesToSecretKey() throws {
        let identity = AgeIdentity.generate()
        let image = try XCTUnwrap(RecoverySheet.qrCode(for: identity))
        XCTAssertGreaterThanOrEqual(image.width, 200, "scaled up for printing")

        let detector = try XCTUnwrap(
            CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))
        let features = detector.features(in: CIImage(cgImage: image)).compactMap { $0 as? CIQRCodeFeature }
        XCTAssertEqual(features.first?.messageString, identity.bech32)
    }
}
