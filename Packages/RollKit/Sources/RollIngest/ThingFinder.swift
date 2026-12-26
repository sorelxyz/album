import Accelerate
import CoreGraphics
import CoreVideo
import Foundation
import RollCore
import Vision

/// Finds the thing in a photo that the user points at, for a mask. One finder looks at one photo at a time.
public protocol ThingFinder: Sendable {
    /// Every place of the photo gives a mask, not only the things that stand out.
    var findsAnything: Bool { get }
    /// Looks at an upright photo without its edit and its crop. False: there is nothing to click on.
    func open(_ photo: CGImage) async throws -> Bool
    /// The thing at a place (0…1 from the top left); nil when nothing is there. Quick enough to follow the pointer.
    func thing(at place: CGPoint) async throws -> MaskPicture?
}

public enum ThingFinders {
    /// The best one that this system has. macOS 27 gets its own when Album is built with Xcode 27.
    public static func make() -> any ThingFinder { StandOutFinder() }
}

/// Apple's Vision finds the things that stand out: people, animals, large objects.
///
/// Only `VNGenerateForegroundInstanceMaskRequest`: the request for persons saw one in each of five pictures of animals.
public actor StandOutFinder: ThingFinder {
    public nonisolated let findsAnything = false

    /// The long edge of the picture that Vision looks at. Its masks have this size too.
    private static let longEdge = 2048

    private var photo: Photo?

    /// What Vision found in the open photo.
    private struct Photo {
        let handler: VNImageRequestHandler
        let found: VNInstanceMaskObservation
        let map: InstanceMap
        /// A mask that was asked for once is there at once.
        var masks: [Int: MaskPicture] = [:]
    }

    public init() {}

    public func open(_ photo: CGImage) async throws -> Bool {
        self.photo = nil
        try Task.checkCancellation()
        let handler = VNImageRequestHandler(cgImage: try Thumbnailer.scaled(photo, maxPixelSize: Self.longEdge), options: [:])
        let request = VNGenerateForegroundInstanceMaskRequest()
        try handler.perform([request])
        guard let found = request.results?.first, !found.allInstances.isEmpty, let map = InstanceMap(found.instanceMask)
        else { return false }
        self.photo = Photo(handler: handler, found: found, map: map)
        return true
    }

    public func thing(at place: CGPoint) async throws -> MaskPicture? {
        guard let photo, let instance = photo.map.instance(at: place) else { return nil }
        if let mask = photo.masks[instance] { return mask }
        let soft = try photo.found.generateScaledMaskForImage(forInstances: [instance], from: photo.handler)
        let mask = GreyBuffer.image(soft).flatMap(MaskPicture.init)
        self.photo?.masks[instance] = mask
        return mask
    }
}

/// Which thing is at which place: one number for each pixel of a small picture, 0 is the background.
private struct InstanceMap {
    private let width, height: Int
    private let numbers: [UInt8]
    /// A pointer beside the thin parts of a thing still means the thing.
    private static let reach = 6

    init?(_ buffer: CVPixelBuffer) {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent8,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess
        else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let row = CVPixelBufferGetBytesPerRow(buffer), width = CVPixelBufferGetWidth(buffer)
        (self.width, height) = (width, CVPixelBufferGetHeight(buffer))
        numbers = (0..<height).flatMap { UnsafeBufferPointer(start: base + $0 * row, count: width) }
    }

    /// The thing at the place, or the nearest one within `reach` pixels.
    func instance(at place: CGPoint) -> Int? {
        guard (0...1).contains(place.x), (0...1).contains(place.y) else { return nil }
        let x = min(Int(place.x * Double(width)), width - 1), y = min(Int(place.y * Double(height)), height - 1)
        var nearest: (distance: Int, number: UInt8)?
        for row in max(0, y - Self.reach)...min(height - 1, y + Self.reach) {
            for column in max(0, x - Self.reach)...min(width - 1, x + Self.reach) {
                let number = numbers[row * width + column]
                let distance = (row - y) * (row - y) + (column - x) * (column - x)
                guard number != 0, distance <= Self.reach * Self.reach, distance < nearest?.distance ?? .max else { continue }
                nearest = (distance, number)
            }
        }
        return (nearest?.number).map(Int.init)
    }
}

/// A mask from Vision, 0 to 1 as floats, as a grey picture.
private enum GreyBuffer {
    static func image(_ buffer: CVPixelBuffer) -> CGImage? {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent32Float,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess
        else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let context = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let bytes = context.data
        else { return nil }
        var from = vImage_Buffer(
            data: base, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: CVPixelBufferGetBytesPerRow(buffer))
        var to = vImage_Buffer(
            data: bytes, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: context.bytesPerRow)
        guard vImageConvert_PlanarFtoPlanar8(&from, &to, 1, 0, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return nil }
        return context.makeImage()
    }
}
