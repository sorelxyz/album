import CoreGraphics
import Foundation
import ImageIO
import RollCore
import RollIngest
import XCTest
@testable import Roll

/// Finds two things: one in the left third of the photo, one in the right third.
actor FakeThings: ThingFinder {
    nonisolated let findsAnything: Bool
    private let isEmpty: Bool
    /// So many times `open` throws.
    private var failures: Int
    /// The answer to a question comes when the test lets it go.
    private var gates: [CheckedContinuation<Void, Never>] = []
    private(set) var opened: [CGSize] = []
    private(set) var asked: [CGPoint] = []
    private(set) var waits: Bool

    static let left = picture(CGRect(x: 0, y: 0, width: 100, height: 200))
    static let right = picture(CGRect(x: 200, y: 0, width: 100, height: 200))

    init(findsAnything: Bool = false, isEmpty: Bool = false, waits: Bool = false, failures: Int = 0) {
        self.findsAnything = findsAnything
        self.isEmpty = isEmpty
        self.failures = failures
        self.waits = waits
    }

    func open(_ photo: CGImage) async throws -> Bool {
        opened.append(CGSize(width: photo.width, height: photo.height))
        if failures > 0 {
            failures -= 1
            throw CocoaError(.featureUnsupported)
        }
        return !isEmpty
    }

    func thing(at place: CGPoint) async throws -> MaskPicture? {
        asked.append(place)
        if waits { await withCheckedContinuation { gates.append($0) } }
        return place.x < 1.0 / 3 ? Self.left : place.x > 2.0 / 3 ? Self.right : nil
    }

    var waiting: Int { gates.count }

    func answer() {
        let open = gates
        gates = []
        for gate in open { gate.resume() }
    }

    /// Grey, 300 × 200, white in `rect` (from the top left).
    static func grey(_ rect: CGRect, width: Int = 300, height: Int = 200) -> CGImage {
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: rect.minX, y: Double(height) - rect.maxY, width: rect.width, height: rect.height))
        return context.makeImage()!
    }

    static func picture(_ rect: CGRect) -> MaskPicture {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, grey(rect), nil)
        CGImageDestinationFinalize(destination)
        return MaskPicture(png: data as Data)
    }
}

/// The photo view's edit of a 6000 × 4000 photo, with an area that the test chooses.
@MainActor
enum MaskModels {
    static let size = CGSize(width: 6000, height: 4000)

    static func make(
        _ service: EditPanelModelTests.FakeEdits = .init(),
        tell: @escaping @MainActor (EditPanelModel, EditNotice) -> Void = { _, _ in },
        area: @escaping @MainActor (EditMask) -> CGImage? = { _ in nil }
    ) async -> EditPanelModel {
        let model = EditPanelModel(assetID: 9, service: service, debounce: .milliseconds(20), defaults: nil, tell: tell)
        model.maskArea = { mask, _, _ in area(mask) }
        model.picture = { _, _ in FakeThings.grey(.zero) }
        await model.load()
        model.sourceSize = size
        return model
    }

    static func fill(_ model: EditPanelModel, _ count: Int) {
        model.change { recipe in
            recipe.masks = (0..<count).map {
                EditMask(parts: [.init(.brush(BrushStroke(points: [CGPoint(x: Double($0) / 100, y: 0.5)], size: 0.1)))])
            }
        }
    }
}

@MainActor
func waitForMask(_ what: String, line: UInt = #line, _ condition: () async -> Bool) async throws {
    let end = ContinuousClock.now + .seconds(10)
    while !(await condition()) {
        guard ContinuousClock.now < end else { return XCTFail("timed out waiting for \(what)", line: line) }
        try await Task.sleep(for: .milliseconds(5))
    }
}

/// The 8-bit values of a picture at a place, 0…1 from the top left.
func pixel(_ image: CGImage, _ x: Double, _ y: Double) -> [UInt8] {
    guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return [] }
    let column = min(Int(x * Double(image.width)), image.width - 1), row = min(Int(y * Double(image.height)), image.height - 1)
    let size = image.bitsPerPixel / 8, start = row * image.bytesPerRow + column * size
    return (0..<size).map { bytes[start + $0] }
}
