import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import RollCore

/// What only a preset does to a photo. `apply` works on the whole photo, before its crop: dehaze, clarity, black and white,
/// curves, toning. `finish` works on the picture that is shown: a vignette in its corners, then grain.
struct LookStep {
    private let look: PhotoLook

    init(_ look: PhotoLook) { self.look = look }

    // MARK: Before the crop

    func apply(to image: CIImage) -> CIImage {
        let curves = curves
        let grey = look.blackAndWhite.flatMap { $0.strength > 0 ? $0 : nil }
        guard look.dehaze != 0 || look.clarity != 0 || grey != nil || curves != nil || !look.toning.isDefault,
              let kernels = EditKernels.shared, !image.extent.isEmpty, !image.extent.isInfinite
        else { return image }
        let extent = image.extent
        let around = look.clarity == 0 ? nil : Self.around(image)
        let mix = CIVector.halves((grey?.bands ?? [Double](repeating: 0, count: 8)).map { $0 / 100 })
        // The mockup's scale for dehaze.
        let first: [Any] = [image, around ?? image, look.dehaze / 100 * 0.8, look.clarity / 100, grey?.strength ?? 0] + mix
        guard var numbers = kernels.look.apply(extent: extent, arguments: first) else { return image }
        if let curves { numbers = numbers.mapped(through: curves) }
        let toning = look.toning
        return kernels.toning.apply(extent: extent, arguments: [
            numbers, Self.added(toning.shadows), Self.added(toning.midtones), Self.added(toning.highlights),
            Self.added(toning.all), toning.balance / 100,
        ]) ?? image
    }

    /// The long edge of the picture that clarity looks at: the same at every size.
    private static let aroundEdge = 1024.0
    /// How far it looks, as a part of the long edge.
    private static let reach = 0.006

    /// The colours around each place, in sRGB numbers.
    private static func around(_ image: CIImage) -> CIImage? {
        let extent = image.extent, longEdge = max(extent.width, extent.height), scale = min(1, aroundEdge / longEdge)
        let filter = CIFilter.linearToSRGBToneCurve()
        filter.inputImage = image
        guard let numbers = filter.outputImage else { return nil }
        let sigma = reach * longEdge * scale
        guard scale < 1 else { return numbers.clampedToExtent().applyingGaussianBlur(sigma: sigma) }
        return numbers.clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale), highQualityDownsample: true)
            .applyingGaussianBlur(sigma: sigma)
            .transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale))
    }

    /// What a tint adds to red, green and blue: its colour without light, and its light.
    private static func added(_ tint: PhotoLook.Tint) -> CIVector {
        let colour = [0.0, 8, 4].map { offset in
            let k = (offset + tint.hue / 30).truncatingRemainder(dividingBy: 12)
            return 0.5 - 0.5 * max(-1, min(k - 3, 9 - k, 1))
        }
        let brightness = colour[0] * 0.2126 + colour[1] * 0.7152 + colour[2] * 0.0722
        let values = colour.map { ($0 - brightness) * tint.saturation / 100 * 0.3 + tint.luminance / 100 * 0.2 }
        return CIVector(x: values[0], y: values[1], z: values[2])
    }

    // MARK: Curves

    /// The curve for all colours, then each colour's own; nil when every one is straight.
    private var curves: CurveTable? {
        let all = Self.function(look.curve), own = [look.redCurve, look.greenCurve, look.blueCurve].map(Self.function)
        guard all != nil || own.contains(where: { $0 != nil }) else { return nil }
        let count = 1024
        return CurveTable(channels: own.map { own in
            (0..<count).map { index in
                let x = Double(index) / Double(count - 1), y = all?(x) ?? x
                return Float(own?(y) ?? y)
            }
        })
    }

    /// A smooth line through the points that makes no waves between them, and stays level before the first and after the last
    /// one. Nil for a straight one, which changes nothing.
    private static func function(_ points: [PhotoLook.CurvePoint]) -> ((Double) -> Double)? {
        // Two points at one place would have no slope between them.
        let points = points.reduce(into: [PhotoLook.CurvePoint]()) { kept, point in
            if point.x > (kept.last?.x ?? -1) { kept.append(point) }
        }
        let last = points.count - 1
        guard last > 0, points.contains(where: { abs($0.x - $0.y) > 0.002 }) || points[0].x > 0.002 || points[last].x < 0.998
        else { return nil }
        let steps = (0..<last).map { (points[$0 + 1].y - points[$0].y) / (points[$0 + 1].x - points[$0].x) }
        let slopes = (0...last).map { index in
            if index == 0 { return steps[0] }
            if index == last { return steps[last - 1] }
            let before = steps[index - 1], after = steps[index]
            return before * after <= 0 ? 0 : 2 / (1 / before + 1 / after)
        }
        return { x in
            guard x > points[0].x else { return points[0].y }
            guard x < points[last].x else { return points[last].y }
            let index = points.lastIndex { $0.x <= x }!, from = points[index], to = points[index + 1]
            let width = to.x - from.x, t = (x - from.x) / width, t2 = t * t, t3 = t2 * t
            let y = (2 * t3 - 3 * t2 + 1) * from.y + (t3 - 2 * t2 + t) * width * slopes[index]
                + (3 * t2 - 2 * t3) * to.y + (t3 - t2) * width * slopes[index + 1]
            return min(max(y, 0), 1)
        }
    }

    // MARK: After the crop

    /// The grains along the photo's long edge.
    private static let grains = 1800.0

    /// `longEdge`: that of the whole photo, before its crop, at the size it is drawn. `isCropped` false: crop mode shows more
    /// than the picture, whose edge is not known here, so there is no vignette.
    func finish(_ image: CIImage, longEdge: Double, isCropped: Bool) -> CIImage {
        let extent = image.extent
        guard look.vignette != 0 || look.grain > 0, let kernels = EditKernels.shared, !extent.isEmpty, !extent.isInfinite
        else { return image }
        var result = image
        if look.vignette != 0, isCropped {
            result = kernels.vignette.apply(extent: extent, arguments: [
                result, CIVector(x: extent.midX, y: extent.midY), CIVector(x: extent.width / 2, y: extent.height / 2),
                look.vignette / 100,
            ]) ?? result
        }
        if look.grain > 0, longEdge > 0 {
            result = kernels.grainOn.apply(extent: extent, arguments: [
                result, Self.grain(over: extent, size: longEdge / Self.grains, kernels: kernels), look.grain / 100 * 0.32,
            ]) ?? result
        }
        return result
    }

    /// The grains over a picture, `size` pixels each: the same ones in every render, from its bottom left corner. A small
    /// picture gets the mean of the grains in each of its pixels, as if it was made of the large one.
    private static func grain(over extent: CGRect, size: Double, kernels: EditKernels) -> CIImage {
        let field = CGRect(x: 0, y: 0, width: extent.width / size, height: extent.height / size).insetBy(dx: -4, dy: -4).integral
        // Round grains, not squares.
        guard let round = kernels.grain.apply(extent: field, arguments: [7.0])?.clampedToExtent().applyingGaussianBlur(sigma: 0.6)
        else { return .empty() }
        let corner = CGAffineTransform(translationX: extent.minX, y: extent.minY)
        guard size < 1 else { return round.samplingLinear().transformed(by: CGAffineTransform(scaleX: size, y: size).concatenating(corner)) }
        let filter = CIFilter.lanczosScaleTransform()
        filter.inputImage = round
        filter.scale = Float(size)
        filter.aspectRatio = 1
        return (filter.outputImage ?? round).transformed(by: corner)
    }
}

extension CurveTable {
    /// One function for each of red, green and blue.
    init(channels: [[Float]]) {
        data = channels[0].indices.flatMap { [channels[0][$0], channels[1][$0], channels[2][$0]] }.withUnsafeBytes { Data($0) }
    }
}
