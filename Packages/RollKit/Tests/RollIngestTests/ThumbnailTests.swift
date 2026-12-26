import Foundation
import ImageIO
import XCTest
@testable import RollIngest
import RollCore

final class ThumbnailTests: XCTestCase {
    private func decodedSize(_ data: Data) throws -> (width: Int, height: Int) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, "public.jpeg")
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        return (image.width, image.height)
    }

    func testRW2EmbeddedPreviewTiers() async throws {
        let url = try Fixtures.require(Fixtures.rw2)
        let start = ContinuousClock.now
        let thumbs = try await Thumbnailer.thumbnails(for: url, kind: .photo, tiers: ThumbTier.allCases)
        let elapsed = ContinuousClock.now - start
        XCTAssertLessThan(elapsed, .milliseconds(500))

        XCTAssertEqual(Set(thumbs.keys), Set(ThumbTier.allCases))
        for tier in ThumbTier.allCases {
            let size = try decodedSize(try XCTUnwrap(thumbs[tier]))
            XCTAssertLessThanOrEqual(max(size.width, size.height), tier.rawValue, "\(tier)")
            XCTAssertGreaterThan(min(size.width, size.height), 0)
        }
        XCTAssertEqual(try decodedSize(thumbs[.small]!).width, 256)
        XCTAssertEqual(try decodedSize(thumbs[.large]!).width, 1024)
    }

    func testVideoPosterFrame() async throws {
        let url = try Fixtures.require(Fixtures.hevcClip)
        let thumbs = try await Thumbnailer.thumbnails(for: url, kind: .video, tiers: [.small, .medium])
        XCTAssertEqual(Set(thumbs.keys), [.small, .medium])
        let small = try decodedSize(try XCTUnwrap(thumbs[.small]))
        XCTAssertLessThanOrEqual(max(small.width, small.height), 256)
        XCTAssertGreaterThan(small.width, 0)

        let h264 = try Fixtures.require(Fixtures.h264Clip)
        let more = try await Thumbnailer.thumbnails(for: h264, kind: .video, tiers: [.large])
        XCTAssertNotNil(more[.large])
    }

    func testEmptyTierListReturnsNothing() async throws {
        let url = try Fixtures.require(Fixtures.rw2)
        let thumbs = try await Thumbnailer.thumbnails(for: url, kind: .photo, tiers: [])
        XCTAssertTrue(thumbs.isEmpty)
    }
}
