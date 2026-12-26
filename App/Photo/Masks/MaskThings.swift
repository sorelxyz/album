import CoreGraphics
import Foundation
import ImageIO
import RollCore
import RollIngest

/// The things in the open photo that the user can click on. The finder looks at the photo once, when somebody wants to click.
@MainActor
final class MaskThings {
    /// What the finder gets to see of the photo.
    static let longEdge = 2048

    let finder: any ThingFinder
    private let photo: @MainActor () async -> CGImage?
    private let onNothing: @MainActor () -> Void
    private var opening: Task<Bool?, Never>?
    private var newest: CGPoint?
    private var isAsking = false
    /// The last try had no picture of the photo to look at: the page has just opened, or the original is on its way.
    private(set) var waitsForPicture = false

    /// - Parameter onNothing: the finder looked, and nothing stands out in the photo.
    init(
        finder: any ThingFinder, photo: @escaping @MainActor () async -> CGImage?, onNothing: @escaping @MainActor () -> Void
    ) {
        self.finder = finder
        self.photo = photo
        self.onNothing = onNothing
    }

    /// False: nothing stands out in the photo. Nil: there is no picture of it now, or the finder failed. The next call
    /// tries again.
    @discardableResult
    func open() async -> Bool? {
        if let opening { return await opening.value }
        let task = Task { [finder, photo] () -> Bool? in
            let picture = await photo()
            waitsForPicture = picture == nil
            guard let picture else { return nil }
            return try? await finder.open(picture)
        }
        opening = task
        let found = await task.value
        if found == nil { opening = nil }
        if found == false { onNothing() }
        return found
    }

    /// Nil while the photo is not open. It does not try again: the pointer asks at every move.
    func thing(at place: CGPoint) async -> MaskPicture? {
        guard await opening?.value == true else { return nil }
        return try? await finder.thing(at: place)
    }

    /// The thing under the pointer. While an answer is on its way only the newest place waits, and an answer for a place
    /// that the pointer left is dropped. Nil: the pointer left the photo.
    func follow(_ place: CGPoint?, answer: @escaping @MainActor (MaskPicture?) -> Void) {
        newest = place
        guard place != nil, !isAsking else { return }
        isAsking = true
        Task {
            while let place = newest {
                let thing = await thing(at: place)
                guard newest == place else { continue }
                newest = nil
                answer(thing)
            }
            isAsking = false
        }
    }

    /// The masks that have this thing: true when the last part with it adds it, false when it takes it away.
    nonisolated static func masks(_ masks: [EditMask], with thing: MaskPicture) -> [EditMask.ID: Bool] {
        let look = MaskPictureLook(thing)
        var found: [EditMask.ID: Bool] = [:]
        for mask in masks {
            found[mask.id] = mask.parts.last {
                guard case .picture(let picture) = $0.shape else { return false }
                return picture == thing || look.isSame(as: MaskPictureLook(picture))
            }?.adds
        }
        return found
    }
}

/// A mask picture at a very small size. The small copy of a photo and another macOS give the same thing slightly other
/// edges, so equal files are not enough.
private struct MaskPictureLook {
    private static let side = 64
    private var pixels = [UInt8](repeating: 0, count: side * side)

    init(_ picture: MaskPicture) {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 2 * Self.side,
        ] as CFDictionary
        guard let source = CGImageSourceCreateWithData(picture.png as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options)
        else { return }
        pixels.withUnsafeMutableBytes { buffer in
            CGContext(
                data: buffer.baseAddress, width: Self.side, height: Self.side, bitsPerComponent: 8, bytesPerRow: Self.side,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            )?.draw(image, in: CGRect(x: 0, y: 0, width: Self.side, height: Self.side))
        }
    }

    func isSame(as other: MaskPictureLook) -> Bool {
        var both = 0, any = 0
        for (a, b) in zip(pixels, other.pixels) {
            both += Int(min(a, b))
            any += Int(max(a, b))
        }
        return any > 0 && Double(both) > 0.85 * Double(any)
    }
}
