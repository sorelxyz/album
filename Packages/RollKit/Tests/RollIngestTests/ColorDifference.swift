import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// How different two pictures look: CIEDE2000, where 1 is about the smallest difference a person can see side by side.
enum ColorDifference {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    struct Pixels {
        var width: Int
        var height: Int
        /// RGBA, sRGB numbers from 0 to 1, the top row first.
        var values: [Float]
    }

    static func pixels(_ image: CIImage) -> Pixels {
        let extent = image.extent.integral
        let width = Int(extent.width), height = Int(extent.height)
        var values = [Float](repeating: 0, count: width * height * 4)
        values.withUnsafeMutableBytes {
            context.render(
                image, toBitmap: $0.baseAddress!, rowBytes: width * 16, bounds: extent, format: .RGBAf,
                colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
        return Pixels(width: width, height: height, values: values)
    }

    /// The mean over every second pixel in both directions; nil when the sizes differ.
    static func mean(_ a: CIImage, _ b: CIImage) -> Double? {
        let a = pixels(a), b = pixels(b)
        guard a.width == b.width, a.height == b.height, a.width > 0 else { return nil }
        var sum = 0.0, count = 0
        for y in stride(from: 0, to: a.height, by: 2) {
            for x in stride(from: 0, to: a.width, by: 2) {
                let i = (y * a.width + x) * 4
                sum += deltaE2000(
                    lab(SIMD3(a.values[i], a.values[i + 1], a.values[i + 2])),
                    lab(SIMD3(b.values[i], b.values[i + 1], b.values[i + 2])))
                count += 1
            }
        }
        return sum / Double(count)
    }

    /// The picture at `long` pixels on its long edge, always with the same filter.
    static func reduced(_ image: CIImage, long: Double) -> CIImage {
        let extent = image.extent, scale = long / max(extent.width, extent.height)
        guard scale < 1 else { return image }
        let filter = CIFilter.lanczosScaleTransform()
        filter.inputImage = image.clampedToExtent()
        filter.scale = Float(scale)
        filter.aspectRatio = 1
        return filter.outputImage!.cropped(to: CGRect(
            x: 0, y: 0, width: (extent.width * scale).rounded(), height: (extent.height * scale).rounded()))
    }

    // MARK: CIEDE2000

    static func lab(_ colour: SIMD3<Float>) -> SIMD3<Double> {
        func light(_ value: Float) -> Double {
            let c = Double(min(max(value, 0), 1))
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        func root(_ t: Double) -> Double { t > 0.008856 ? cbrt(t) : 7.787 * t + 16 / 116 }
        let r = light(colour.x), g = light(colour.y), b = light(colour.z)
        let x = root((0.4124 * r + 0.3576 * g + 0.1805 * b) / 0.95047)
        let y = root(0.2126 * r + 0.7152 * g + 0.0722 * b)
        let z = root((0.0193 * r + 0.1192 * g + 0.9505 * b) / 1.08883)
        return SIMD3(116 * y - 16, 500 * (x - y), 200 * (y - z))
    }

    /// Sharma, Wu, Dalal (2005).
    static func deltaE2000(_ p: SIMD3<Double>, _ q: SIMD3<Double>) -> Double {
        let degree = Double.pi / 180
        func seventh(_ x: Double) -> Double { let x7 = pow(x, 7); return sqrt(x7 / (x7 + 6_103_515_625)) }
        let g = 0.5 * (1 - seventh((hypot(p.y, p.z) + hypot(q.y, q.z)) / 2))
        let a1 = p.y * (1 + g), a2 = q.y * (1 + g)
        let c1 = hypot(a1, p.z), c2 = hypot(a2, q.z)
        func hue(_ a: Double, _ b: Double) -> Double {
            guard a != 0 || b != 0 else { return 0 }
            let h = atan2(b, a) / degree
            return h < 0 ? h + 360 : h
        }
        let h1 = hue(a1, p.z), h2 = hue(a2, q.z)
        var step = 0.0, middle = h1 + h2
        if c1 * c2 != 0 {
            step = h2 - h1
            if step > 180 { step -= 360 } else if step < -180 { step += 360 }
            if abs(h1 - h2) <= 180 { middle /= 2 } else { middle = middle < 360 ? (middle + 360) / 2 : (middle - 360) / 2 }
        }
        let l = (p.x + q.x) / 2, c = (c1 + c2) / 2
        let t1 = 1 - 0.17 * cos((middle - 30) * degree) + 0.24 * cos(2 * middle * degree)
        let t = t1 + 0.32 * cos((3 * middle + 6) * degree) - 0.20 * cos((4 * middle - 63) * degree)
        let far = (l - 50) * (l - 50)
        let dl = (q.x - p.x) / (1 + 0.015 * far / sqrt(20 + far))
        let dc = (c2 - c1) / (1 + 0.045 * c)
        let dh = 2 * sqrt(c1 * c2) * sin(step / 2 * degree) / (1 + 0.015 * c * t)
        let turn = (middle - 275) / 25
        let mix = -sin(60 * exp(-turn * turn) * degree) * 2 * seventh(c)
        return sqrt(max(0, dl * dl + dc * dc + dh * dh + mix * dc * dh))
    }
}
