import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import RollCore
import simd
import UniformTypeIdentifiers

extension MaskPicture {
    /// Nobody makes a larger one; such a file is not opened.
    private static let largest = 4 * longEdge

    /// The numbers of a grey picture, whatever colour space it says it has; at most `longEdge` pixels. Nil when it cannot be
    /// drawn or stored.
    public init?(_ image: CGImage) {
        guard image.width > 0, image.height > 0 else { return nil }
        let scale = min(1, Double(Self.longEdge) / Double(max(image.width, image.height)))
        let width = max(1, Int((Double(image.width) * scale).rounded())), height = max(1, Int((Double(image.height) * scale).rounded()))
        let data = NSMutableData()
        guard let grey = GreyRaster.drawn(image, width: width, height: height),
              let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(destination, grey, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        self.init(png: data as Data)
    }

    /// Grey, 8 bits. Nil when the data is no picture.
    public func image() -> CGImage? {
        guard let source = CGImageSourceCreateWithData(png as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...Self.largest).contains(width), (1...Self.largest).contains(height),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { return nil }
        return GreyRaster.drawn(image, width: width, height: height)
    }
}

/// Grey pictures as plain numbers: Core Graphics converts nothing between two of them.
private enum GreyRaster {
    static let space = CGColorSpaceCreateDeviceGray()

    static func context(width: Int, height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                  bitmapInfo: CGImageAlphaInfo.none.rawValue)
    }

    /// `image` as a grey picture of this size. A grey one keeps its numbers: its colour space is not looked at.
    static func drawn(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        guard let context = context(width: width, height: height) else { return nil }
        let plain = image.colorSpace?.model == .monochrome ? image.copy(colorSpace: space) ?? image : image
        context.interpolationQuality = .high
        context.draw(plain, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    /// The part that is not black, 0…1 from the bottom left; null for a black picture.
    static func bounds(of context: CGContext) -> CGRect {
        let width = context.width, height = context.height, bytesPerRow = context.bytesPerRow
        guard let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        var left = width, right = -1, top = height, bottom = -1
        for y in 0..<height {
            let row = bytes + y * bytesPerRow
            // All the same as the first one, which is black.
            if row[0] == 0, memcmp(row, row + 1, width - 1) == 0 { continue }
            (top, bottom) = (min(top, y), y)
            left = (0..<left).first { row[$0] != 0 } ?? left
            right = ((right + 1)..<width).last { row[$0] != 0 } ?? right
        }
        guard right >= 0 else { return .null }
        let w = Double(width), h = Double(height)
        return CGRect(x: Double(left) / w, y: Double(height - 1 - bottom) / h, width: Double(right + 1 - left) / w, height: Double(bottom + 1 - top) / h)
    }

    /// White becomes black. `image` is one that this type made.
    static func inverted(_ image: CGImage) -> CGImage? {
        guard let provider = image.dataProvider else { return nil }
        return CGImage(
            width: image.width, height: image.height, bitsPerComponent: image.bitsPerComponent, bitsPerPixel: image.bitsPerPixel,
            bytesPerRow: image.bytesPerRow, space: space, bitmapInfo: image.bitmapInfo, provider: provider, decode: [1, 0],
            shouldInterpolate: true, intent: .defaultIntent)
    }
}

/// The areas of the masks of one photo, as pictures. It keeps what it drew: a slider then draws no stroke again, and one more
/// stroke draws only itself.
///
/// Pictures and strokes are drawn at one size, `MaskPicture.longEdge`, and then made as large as the photo is drawn: the area
/// is the same in a thumbnail, on the screen and in the export. Linear and radial edges are numbers, exact at every size.
final class MaskAreas {
    /// The size that strokes and pictures are drawn at, in the shape of the photo.
    private let width, height: Int
    private var kept: [Layer] = []

    /// Pictures and strokes that follow each other, as one: an area before them becomes `max(area × keeps, adds)`. Every row
    /// of parts can be written like this, so a mask of a hundred strokes costs no more than one of two.
    private struct Layer {
        var parts: [EditMask.Part]
        var keeps, adds: CGImage
        /// Where `adds` is not black, 0…1 from the bottom left.
        var bounds: CGRect

        /// Their numbers for the filters, which convert nothing.
        var images: (keeps: CIImage, adds: CIImage) {
            (CIImage(cgImage: keeps, options: [.colorSpace: NSNull()]), CIImage(cgImage: adds, options: [.colorSpace: NSNull()]))
        }
    }

    /// Enough for every mask of a photo; one takes about 3 MB.
    private static let mostKept = 2 * EditMask.most

    /// `size`: the photo, upright.
    init(size: CGSize) {
        let scale = Double(MaskPicture.longEdge) / max(size.width, size.height, 1)
        (width, height) = (max(1, Int((size.width * scale).rounded())), max(1, Int((size.height * scale).rounded())))
    }

    /// The area of `mask` on an upright photo that is drawn at `size`: grey, opaque, white is in the mask. `border`: how far
    /// it goes on beside the photo.
    func image(of mask: EditMask, size: CGSize, border: Double = 0) -> CIImage {
        let frame = CGRect(origin: .zero, size: size).insetBy(dx: -border, dy: -border)
        var area = CIImage(color: CIColor(red: 0, green: 0, blue: 0, colorSpace: SceneSpace.working)!).cropped(to: frame)
        guard let kernels = EditKernels.shared else { return area }
        let longEdge = max(size.width, size.height)
        func place(_ point: CGPoint) -> CIVector { CIVector(x: point.x * size.width, y: (1 - point.y) * size.height) }
        for step in steps(of: mask) {
            switch step {
            case .drawn(let layer):
                area = kernels.areaPicture.apply(extent: frame, arguments: [
                    area, scaled(layer.images.keeps, to: size), scaled(layer.images.adds, to: size),
                ]) ?? area
            case .linear(let edge, let adds):
                let from = place(edge.from), to = place(edge.to)
                area = kernels.areaLinear.apply(extent: frame, arguments: [
                    area, from, CIVector(x: to.x - from.x, y: to.y - from.y), adds ? 1.0 : 0.0,
                ]) ?? area
            case .radial(let edge, let adds):
                let radiusX: Double = max(edge.radiusX * longEdge, 0.01), radiusY: Double = max(edge.radiusY * longEdge, 0.01)
                // Also a hard edge fades, over a pixel and a half: without steps.
                let hardest: Double = max(0, 1 - 1.5 / min(radiusX, radiusY)), softness: Double = min(max(edge.softness, 0), 1)
                let start = min(1 - softness, hardest), angle = edge.angle * .pi / 180
                area = kernels.areaRadial.apply(extent: frame, arguments: [
                    area, place(edge.centre), CIVector(x: radiusX, y: radiusY),
                    CIVector(x: cos(angle), y: sin(angle)), start, adds ? 1.0 : 0.0,
                ]) ?? area
            }
        }
        return mask.isInverted ? area.scaled(by: SIMD3(repeating: -1), bias: 1) : area
    }

    /// The part of the photo that has all of the area, on a photo that is drawn at `size`; empty for no area.
    func bounds(of mask: EditMask, size: CGSize) -> CGRect {
        let frame = CGRect(origin: .zero, size: size), longEdge = max(size.width, size.height)
        guard !mask.isInverted else { return frame }
        var bounds = CGRect.null
        for step in steps(of: mask) {
            switch step {
            case .drawn(let layer):
                bounds = bounds.union(layer.bounds.applying(CGAffineTransform(scaleX: size.width, y: size.height)))
            case .linear(_, true): return frame
            case .radial(let edge, true):
                let radius = max(edge.radiusX, edge.radiusY) * longEdge
                bounds = bounds.union(CGRect(
                    x: edge.centre.x * size.width - radius, y: (1 - edge.centre.y) * size.height - radius,
                    width: 2 * radius, height: 2 * radius))
            case .linear, .radial: break
            }
        }
        // What is made larger goes a little over its edge.
        let over = 2 + 3 * longEdge / Double(max(width, height))
        let whole = bounds.insetBy(dx: -over, dy: -over).integral.intersection(frame)
        return whole.isNull ? .zero : whole
    }

    /// The parts of a mask in their order; pictures and strokes that follow each other are one step.
    private enum Step {
        case drawn(Layer)
        case linear(LinearEdge, adds: Bool)
        case radial(RadialEdge, adds: Bool)
    }

    private func steps(of mask: EditMask) -> [Step] {
        var steps: [Step] = [], waiting: [EditMask.Part] = []
        func draw() {
            if !waiting.isEmpty, let layer = layer(waiting) { steps.append(.drawn(layer)) }
            waiting = []
        }
        for part in mask.parts {
            switch part.shape {
            case .picture, .brush: waiting.append(part)
            case .linear(let edge): draw(); steps.append(.linear(edge, adds: part.adds))
            case .radial(let edge): draw(); steps.append(.radial(edge, adds: part.adds))
            }
        }
        draw()
        return steps
    }

    // MARK: Pictures and strokes

    private func scaled(_ image: CIImage, to size: CGSize) -> CIImage {
        let x = size.width / Double(width), y = size.height / Double(height)
        guard y > 1 else {
            return image.clampedToExtent().transformed(by: CGAffineTransform(scaleX: x, y: y), highQualityDownsample: true)
        }
        let filter = CIFilter.bicubicScaleTransform()
        filter.inputImage = image.clampedToExtent()
        filter.scale = Float(y)
        filter.aspectRatio = Float(x / y)
        // Soft enough that no ring shows along an edge.
        filter.parameterB = 1.0 / 3
        filter.parameterC = 1.0 / 3
        return filter.outputImage ?? image
    }

    private func layer(_ parts: [EditMask.Part]) -> Layer? {
        if let layer = newest(where: { $0.parts == parts }) { return layer }
        // The same mask before its last strokes. It stays: an undo asks for it again.
        let longest = kept.filter { $0.parts.count < parts.count && parts.starts(with: $0.parts) }.map(\.parts.count).max()
        let start = longest.flatMap { count in newest { $0.parts.count == count && parts.starts(with: $0.parts) } }
        guard let layer = drawn(parts, on: start) else { return nil }
        // A stroke that the user still draws takes the place of its shorter self: no undo asks for that.
        kept.removeAll { Self.isGrown($0.parts, to: parts) }
        kept.append(layer)
        if kept.count > Self.mostKept { kept.removeFirst() }
        return layer
    }

    /// A kept layer; it becomes the newest one, which is last.
    private func newest(where holds: (Layer) -> Bool) -> Layer? {
        guard let index = kept.firstIndex(where: holds) else { return nil }
        let layer = kept.remove(at: index)
        kept.append(layer)
        return layer
    }

    private static func isGrown(_ before: [EditMask.Part], to now: [EditMask.Part]) -> Bool {
        guard before.count == now.count, before.dropLast() == now.dropLast(), let old = before.last, let new = now.last,
              old.adds == new.adds, case .brush(let short) = old.shape, case .brush(let long) = new.shape
        else { return false }
        return short.size == long.size && short.points.count < long.points.count && long.points.starts(with: short.points)
    }

    private func drawn(_ parts: [EditMask.Part], on start: Layer?) -> Layer? {
        let frame = CGRect(x: 0, y: 0, width: width, height: height)
        guard let keeps = GreyRaster.context(width: width, height: height),
              let adds = GreyRaster.context(width: width, height: height)
        else { return nil }
        // A wide stroke is a smaller picture.
        for context in [keeps, adds] { context.interpolationQuality = .high }
        keeps.setFillColor(gray: 1, alpha: 1)
        keeps.fill(frame)
        if let start {
            keeps.draw(start.keeps, in: frame)
            adds.draw(start.adds, in: frame)
        }
        for part in parts.dropFirst(start?.parts.count ?? 0) {
            // A picture that cannot be read is empty: it adds nothing and takes nothing away.
            guard let picture = picture(of: part.shape) else { continue }
            if part.adds {
                adds.setBlendMode(.lighten)
                adds.draw(picture, in: frame)
            } else if let rest = GreyRaster.inverted(picture) {
                for context in [keeps, adds] {
                    context.setBlendMode(.multiply)
                    context.draw(rest, in: frame)
                }
            }
        }
        guard let left = keeps.makeImage(), let added = adds.makeImage() else { return nil }
        return Layer(parts: parts, keeps: left, adds: added, bounds: GreyRaster.bounds(of: adds))
    }

    private func picture(of shape: EditMask.Shape) -> CGImage? {
        switch shape {
        case .picture(let picture): picture.image()
        case .brush(let stroke): drawn(stroke)
        case .linear, .radial: nil
        }
    }

    /// The part of the brush's radius that is full; it fades over the rest.
    private static let full = 0.65
    /// The largest radius that a stroke is drawn with, in pixels. A wider one has a softer edge: drawn smaller and then
    /// enlarged, it looks the same.
    private static let widest = 48.0

    /// The stroke from the distance of each pixel to its line: a pixel that the brush passes twice is no stronger for it.
    private func drawn(_ stroke: BrushStroke) -> CGImage? {
        let wanted = min(max(stroke.size, 0), 2) / 2 * Double(max(width, height)), scale = min(1, Self.widest / max(wanted, 1))
        let radius = wanted * scale
        let width = Int((Double(width) * scale).rounded(.up)), height = Int((Double(height) * scale).rounded(.up))
        guard let first = stroke.points.first, radius > 0, let context = GreyRaster.context(width: width, height: height),
              let bytes = context.data?.assumingMemoryBound(to: UInt8.self)
        else { return nil }
        /// In pixels from the top left. A place far away stays a number that a pixel can have.
        func place(_ point: CGPoint) -> SIMD2<Double> {
            (SIMD2(point.x, point.y) * SIMD2(Double(width), Double(height))).clamped(lowerBound: SIMD2(-1e6, -1e6), upperBound: SIMD2(1e6, 1e6))
        }
        // The squares of the distances; what is not nearer than the radius stays black.
        var nearest = [Float](repeating: Float(radius * radius), count: width * height)
        var low = place(first), high = low
        nearest.withUnsafeMutableBufferPointer { nearest in
            var last = low
            for (index, point) in stroke.points.enumerated() {
                let next = place(point)
                // Steps that nobody can see only cost time. The first one is the dot of a click.
                guard index == 0 || index == stroke.points.count - 1 || simd_distance(last, next) > 0.5 else { continue }
                Self.approach(&nearest, width: width, height: height, from: last, to: next, radius: radius)
                (last, low, high) = (next, simd_min(low, next), simd_max(high, next))
            }
        }
        // Only the pixels around the stroke.
        for y in stride(from: max(0, Int(low.y - radius)), through: min(height - 1, Int(high.y + radius)), by: 1) {
            for x in stride(from: max(0, Int(low.x - radius)), through: min(width - 1, Int(high.x + radius)), by: 1) {
                let t = min(max((Double(nearest[y * width + x]).squareRoot() / radius - Self.full) / (1 - Self.full), 0), 1)
                bytes[y * context.bytesPerRow + x] = UInt8(((1 - t * t * (3 - 2 * t)) * 255).rounded())
            }
        }
        return context.makeImage()
    }

    /// Lowers the squared distances around the line between two places. Plain loops: this is most of the time of a stroke.
    private static func approach(
        _ nearest: inout UnsafeMutableBufferPointer<Float>, width: Int, height: Int, from: SIMD2<Double>, to: SIMD2<Double>,
        radius: Double
    ) {
        let low = simd_min(from, to) - radius, high = simd_max(from, to) + radius
        let left = max(0, Int(low.x)), right = min(width - 1, Int(high.x)), bottom = min(height - 1, Int(high.y))
        var y = max(0, Int(low.y))
        guard left <= right else { return }
        let wayX = Float(to.x - from.x), wayY = Float(to.y - from.y), perLength = 1 / max(wayX * wayX + wayY * wayY, 1e-9)
        while y <= bottom {
            let awayY = Float(Double(y) + 0.5 - from.y), end = y * width + right
            var awayX = Float(Double(left) + 0.5 - from.x), index = y * width + left
            while index <= end {
                var along = (awayX * wayX + awayY * wayY) * perLength
                if along < 0 { along = 0 } else if along > 1 { along = 1 }
                let x = awayX - along * wayX, y = awayY - along * wayY, distance = x * x + y * y
                if distance < nearest[index] { nearest[index] = distance }
                awayX += 1
                index += 1
            }
            y += 1
        }
    }
}
