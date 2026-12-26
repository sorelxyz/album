import CoreGraphics
import ImageIO
import XCTest

@testable import RollAI

/// What is sent to the model, and how.
final class CropPlanTests: XCTestCase {
    func testACropHasRoomAndAShapeThatTheModelKnows() {
        for (width, height) in [(6000, 4000), (4000, 6000), (8688, 5792), (3000, 3000)] {
            for box in [
                CGRect(x: 10, y: 10, width: 120, height: 60), CGRect(x: width - 300, y: height - 500, width: 300, height: 500),
                CGRect(x: width / 3, y: height / 3, width: 700, height: 200), CGRect(x: width / 2, y: 100, width: 150, height: 1200),
            ] {
                let plan = CropPlan(width: width, height: height, painted: box)
                let photo = CGRect(x: 0, y: 0, width: width, height: height)
                XCTAssertTrue(photo.contains(plan.sent), "\(plan)")
                XCTAssertTrue(plan.sent.contains(box), "\(plan)")
                XCTAssertEqual(plan.sent.width / plan.sent.height, plan.ratio.value, accuracy: 0.01 * plan.ratio.value)
                XCTAssertEqual(plan.sent, plan.sent.integral)
                XCTAssertLessThan(plan.sent.width * plan.sent.height, photo.width * photo.height * 0.7)
                XCTAssertGreaterThanOrEqual(plan.sent.width, 1024)
                // Room on every side where the photo has some.
                let room = plan.sent.intersection(box.insetBy(dx: -100, dy: -100)), wanted = photo.intersection(box.insetBy(dx: -100, dy: -100))
                XCTAssertEqual(room, wanted)
            }
        }
    }

    func testALargePartSendsTheWholePhoto() {
        let plan = CropPlan(width: 6000, height: 4000, painted: CGRect(x: 500, y: 300, width: 4800, height: 3300))
        XCTAssertEqual(plan.sent, CGRect(x: 0, y: 0, width: 6000, height: 4000))
        XCTAssertEqual(plan.region, plan.sent)
        XCTAssertEqual(plan.ratio.name, "3:2")
        XCTAssertEqual(plan.resolution, .fourK)
    }

    func testTheSmallestResolutionThatKeepsTheDetail() {
        func resolution(_ side: Double) -> AIResolution {
            CropPlan(width: 9000, height: 9000, painted: CGRect(x: 3000, y: 3000, width: side, height: side)).resolution
        }
        XCTAssertEqual(resolution(200), .oneK)
        XCTAssertEqual(resolution(900), .twoK)
        XCTAssertEqual(resolution(1800), .fourK)
        XCTAssertEqual(resolution(3500), .fourK, "never more than 4K")
    }

    /// 5:7 is not a shape of the model: the photo is sent whole, with a mirrored edge that is cut off again.
    func testAnUnknownShapeIsFilledUp() {
        let plan = CropPlan(width: 2500, height: 3500, painted: nil)
        XCTAssertEqual(plan.region, CGRect(x: 0, y: 0, width: 2500, height: 3500))
        XCTAssertTrue(plan.sent.contains(plan.region))
        XCTAssertEqual(plan.sent.width / plan.sent.height, plan.ratio.value, accuracy: 0.001)
        XCTAssertEqual(plan.sent.midX, 1250, accuracy: 1)
    }

    func testTheSentPicturesShowTheCropAndNothingElse() throws {
        let photo = draw(3000, 2000, space: .p3) { context in
            context.setFillColor(CGColor(colorSpace: .p3, components: [0, 0, 0, 1])!)
            context.fill(CGRect(x: 0, y: 0, width: 3000, height: 2000))
            context.setFillColor(CGColor(colorSpace: .p3, components: [1, 0, 0, 1])!)
            context.fill(CGRect(x: 600, y: 300, width: 100, height: 50))
        }
        let mask = draw(300, 200) { context in
            context.setFillColor(colour(0, 0, 0))
            context.fill(CGRect(x: 0, y: 0, width: 300, height: 200))
            context.setFillColor(colour(1, 1, 1))
            context.fill(CGRect(x: 60, y: 30, width: 10, height: 5))
        }
        let painted = try XCTUnwrap(PaintedPart(mask, photoWidth: 3000, photoHeight: 2000))
        let plan = CropPlan(width: 3000, height: 2000, painted: painted.box)
        let files = try AIEditor.pictures(of: photo, painted: painted, plan: plan)
        XCTAssertEqual(files.count, 2)

        // The red place is where it belongs, in both pictures, and the numbers of Display P3 are not converted.
        for (index, file) in files.enumerated() {
            let picture = try ScriptedModel.picture(file)
            let raster = try Raster(picture, space: .srgb)
            let scale = Double(picture.width) / plan.sent.width
            func value(_ x: Double, _ y: Double) -> Int {
                let column = Int((x - plan.sent.minX) * scale), row = Int((y - plan.sent.minY) * scale)
                return Int(raster.bytes[(row * raster.width + column) * 4])
            }
            XCTAssertEqual(value(650, 325), index == 0 ? 254 : 255, accuracy: 3)
            for (x, y) in [(590.0, 325.0), (710, 325), (650, 290), (650, 362)] { XCTAssertLessThan(value(x, y), 12) }

            let source = try XCTUnwrap(CGImageSourceCreateWithData(file as CFData, nil))
            let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
            for part in [kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary, kCGImagePropertyMakerAppleDictionary] {
                XCTAssertNil(properties[part])
            }
            let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
            XCTAssertNil(exif[kCGImagePropertyExifDateTimeOriginal])
            XCTAssertNil((properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFModel])
        }
    }

    func testThePromptHasTheWordsOfThePerson() async throws {
        let photo = scenery(600, 400)
        let model = ScriptedModel { $0.images[0] }
        _ = try await AIEditor(model: model).run(AIEditRequest(image: photo, instruction: "  Take away the bin \n"))
        let call = try XCTUnwrap(model.calls.first)
        XCTAssertTrue(call.prompt.contains("\nTake away the bin\n"))
        XCTAssertEqual(call.aspectRatio, "3:2")
        XCTAssertEqual(call.resolution, .oneK)
    }
}
