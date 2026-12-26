import CoreGraphics
import Foundation
@testable import RollCore
@testable import RollIngest
import XCTest

/// "Auto": synthetic pictures with a known tilt, and pictures without lines.
final class LineDetectorTests: XCTestCase {
    private let size = CGSize(width: 960, height: 640)

    /// The same numbers in every run.
    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private func picture(_ size: CGSize? = nil, noise: Int = 0, draw: (CGContext) -> Void) -> CGImage {
        let size = size ?? self.size
        let width = Int(size.width), height = Int(size.height)
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        context.setFillColor(gray: 0.6, alpha: 1)
        context.fill(CGRect(origin: .zero, size: size))
        // Top left, y down, as the crop geometry.
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        draw(context)
        if noise > 0, let bytes = context.data?.assumingMemoryBound(to: UInt8.self) {
            var dice = Dice(state: 7)
            for index in 0..<width * height {
                bytes[index] = UInt8(clamping: Int(bytes[index]) + Int.random(in: -noise...noise, using: &dice))
            }
        }
        return context.makeImage()!
    }

    /// A wall with windows that is straight once the photo has `tilt`.
    private func house(_ tilt: CropTilt, size: CGSize? = nil, noise: Int = 6, extra: (CGContext) -> Void = { _ in }) -> CGImage {
        let size = size ?? self.size
        let geometry = CropGeometry(frame: size, angle: tilt.angle, vertical: tilt.vertical, horizontal: tilt.horizontal)
        return picture(size, noise: noise) { context in
            func fill(_ rect: CGRect, grey: Double) {
                context.setFillColor(gray: grey, alpha: 1)
                context.addLines(between: [
                    CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                    CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY),
                ].map(geometry.photoPoint(ofFrame:)))
                context.closePath()
                context.fillPath()
            }
            let u = size.width / 12, v = size.height / 8
            fill(CGRect(x: u * 1.5, y: v * 1.2, width: u * 9, height: v * 5.8), grey: 0.85)
            for column in 0..<4 {
                for row in 0..<3 {
                    fill(CGRect(x: u * (2.2 + Double(column) * 2.1), y: v * (1.8 + Double(row) * 1.7), width: u * 1.3, height: v * 1.1), grey: 0.25)
                }
            }
            extra(context)
        }
    }

    private func check(
        _ image: CGImage, _ expected: CropTilt, angle: Double = 0.4, perspective: Double = 6,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let found = try XCTUnwrap(LineDetector.tilt(in: image), "no lines", file: file, line: line)
        XCTAssertEqual(found.angle, expected.angle, accuracy: angle, "angle", file: file, line: line)
        XCTAssertEqual(found.vertical, expected.vertical, accuracy: perspective, "up and down", file: file, line: line)
        XCTAssertEqual(found.horizontal, expected.horizontal, accuracy: perspective, "left and right", file: file, line: line)
    }

    func testAHouseWithAKnownTilt() throws {
        for tilt in [
            CropTilt.zero, CropTilt(angle: 4), CropTilt(angle: -7), CropTilt(vertical: -50), CropTilt(vertical: 35),
            CropTilt(angle: -3, vertical: -40), CropTilt(horizontal: 25), CropTilt(angle: 2.5, vertical: -60, horizontal: 20),
        ] {
            try check(house(tilt), tilt)
        }
    }

    func testATallPictureAndALargeOne() throws {
        let tilt = CropTilt(angle: 3, vertical: -45)
        try check(house(tilt, size: CGSize(width: 640, height: 960)), tilt)
        try check(house(tilt, size: CGSize(width: 2400, height: 1600)), tilt)
    }

    func testOtherLinesDoNotWin() throws {
        // A roof, a road and wires that go anywhere.
        let tilt = CropTilt(angle: -4, vertical: -30)
        let image = house(tilt) { context in
            var dice = Dice(state: 3)
            context.setStrokeColor(gray: 0.05, alpha: 1)
            context.setLineWidth(3)
            for _ in 0..<14 {
                context.move(to: CGPoint(x: Double.random(in: 0...960, using: &dice), y: Double.random(in: 0...640, using: &dice)))
                context.addLine(to: CGPoint(x: Double.random(in: 0...960, using: &dice), y: Double.random(in: 0...640, using: &dice)))
                context.strokePath()
            }
        }
        try check(image, tilt, angle: 0.6, perspective: 9)
    }

    func testAHorizonOnlyLevelsThePhoto() throws {
        let geometry = CropGeometry(frame: size, angle: 2.5)
        let sea = picture(noise: 6) { context in
            context.setFillColor(gray: 0.3, alpha: 1)
            context.addLines(between: [CGPoint(x: -200, y: 330), CGPoint(x: 1200, y: 330), CGPoint(x: 1200, y: 1200), CGPoint(x: -200, y: 1200)]
                .map(geometry.photoPoint(ofFrame:)))
            context.fillPath()
        }
        let found = try XCTUnwrap(LineDetector.tilt(in: sea))
        XCTAssertEqual(found.angle, 2.5, accuracy: 0.2)
        XCTAssertEqual(found.vertical, 0)
        XCTAssertEqual(found.horizontal, 0)
    }

    func testPicturesWithoutLines() {
        XCTAssertNil(LineDetector.tilt(in: picture { _ in }), "an empty picture")
        XCTAssertNil(LineDetector.tilt(in: picture(noise: 60) { _ in }), "noise")
        XCTAssertNil(LineDetector.tilt(in: picture(CGSize(width: 3, height: 2)) { _ in }), "a tiny picture")

        let balls = picture(noise: 4) { context in
            var dice = Dice(state: 11)
            for _ in 0..<40 {
                context.setFillColor(gray: Double.random(in: 0...1, using: &dice), alpha: 1)
                let side = Double.random(in: 40...260, using: &dice)
                context.fillEllipse(in: CGRect(
                    x: Double.random(in: -50...900, using: &dice), y: Double.random(in: -50...600, using: &dice), width: side, height: side))
            }
        }
        XCTAssertNil(LineDetector.tilt(in: balls), "round things")

        let sticks = picture(noise: 4) { context in
            var dice = Dice(state: 5)
            context.setStrokeColor(gray: 0.1, alpha: 1)
            context.setLineWidth(3)
            for index in 0..<36 {
                // Sticks in every direction.
                let way = Double(index) * 5 * .pi / 180
                let from = CGPoint(x: Double.random(in: 150...800, using: &dice), y: Double.random(in: 150...500, using: &dice))
                context.move(to: from)
                context.addLine(to: CGPoint(x: from.x + 120 * cos(way), y: from.y + 120 * sin(way)))
                context.strokePath()
            }
        }
        XCTAssertNil(LineDetector.tilt(in: sticks), "sticks in every direction")
    }
}
