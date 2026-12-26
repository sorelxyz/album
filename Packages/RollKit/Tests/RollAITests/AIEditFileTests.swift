import Accelerate
import CoreGraphics
import ImageIO
import RollCore
import RollIngest
import XCTest

@testable import RollAI

final class AIEditFileTests: XCTestCase {
    private func write(_ image: CGImage, date: Date?, offset: Int?, camera: String?) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("RollAITests-\(UUID().uuidString).jpg")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        try AIEditFile.write(image, to: url, captureDate: date, timeZoneOffsetSeconds: offset, cameraModel: camera)
        return url
    }

    /// The app reads the file like any other photo: the same moment, time zone and camera as the original.
    func testTheFileHasTheDateAndTheCameraOfTheOriginal() async throws {
        let date = Date(timeIntervalSince1970: 1_781_270_103)
        let url = try write(scenery(300, 200, space: .p3), date: date, offset: 3 * 3600, camera: "DC-S5M2X")
        let metadata = try await MetadataReader.read(url, kind: .photo)
        XCTAssertEqual(metadata.captureDate.timeIntervalSince1970, date.timeIntervalSince1970, accuracy: 0.01)
        XCTAssertEqual(metadata.timeZoneOffsetSeconds, 3 * 3600)
        XCTAssertEqual(metadata.cameraModel, "DC-S5M2X")
        XCTAssertEqual(metadata.pixelWidth, 300)
        XCTAssertNil(metadata.cameraSerial)
    }

    func testTheFileSaysThatItWasMadeWithAIAndHasNoLocation() throws {
        let url = try write(scenery(300, 200), date: Date(), offset: nil, camera: "DC-S5M2X")
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
        let metadata = try XCTUnwrap(CGImageSourceCopyMetadataAtIndex(source, 0, nil))
        let type = CGImageMetadataCopyStringValueWithPath(metadata, nil, "Iptc4xmpExt:DigitalSourceType" as CFString) as String?
        XCTAssertEqual(type, "http://cv.iptc.org/newscodes/digitalsourcetype/compositeWithTrainedAlgorithmicMedia")
    }

    func testTheColoursStay() throws {
        for space in [CGColorSpace.srgb, .p3] {
            let photo = scenery(300, 200, space: space)
            let back = try ScriptedModel.picture(Data(contentsOf: try write(photo, date: nil, offset: nil, camera: nil)))
            XCTAssertEqual(back.colorSpace?.name, space.name)
            // ImageIO stores the colour of a JPEG at this quality for four pixels together, so single pixels of colour
            // grain differ. The brightness of each pixel and the colour of each small area must stay.
            let before = try Raster(photo, space: space), after = try Raster(back, space: space)
            let a = (0..<3).map(before.plane), b = (0..<3).map(after.plane)
            XCTAssertLessThan((Plane.luma(a) - Plane.luma(b)).magnitude.mean, 1.2)
            for channel in 0..<3 {
                let small = (a[channel].scaled(width: 30, height: 20) - b[channel].scaled(width: 30, height: 20)).magnitude
                XCTAssertLessThan(vDSP.maximum(small.values), 3)
            }
        }
    }
}
