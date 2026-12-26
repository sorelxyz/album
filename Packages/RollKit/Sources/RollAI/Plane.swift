import Accelerate
import Foundation

/// One channel of a small picture as floats, rows from the top. All the measuring happens on planes; Accelerate keeps
/// that fast in Debug builds too.
struct Plane: Sendable {
    let width: Int
    let height: Int
    var values: [Float]

    init(width: Int, height: Int, value: Float = 0) {
        self.width = width
        self.height = height
        values = [Float](repeating: value, count: width * height)
    }

    subscript(x: Int, y: Int) -> Float {
        get { values[y * width + x] }
        set { values[y * width + x] = newValue }
    }

    /// The brightness of three channels.
    static func luma(_ rgb: [Plane]) -> Plane {
        rgb[0] * 0.299 + rgb[1] * 0.587 + rgb[2] * 0.114
    }

    // MARK: - Arithmetic, value by value

    private func with(_ values: [Float]) -> Plane {
        var copy = Plane(width: width, height: height, empty: ())
        copy.values = values
        return copy
    }

    private init(width: Int, height: Int, empty: Void) {
        self.width = width
        self.height = height
        values = []
    }

    static func + (a: Plane, b: Plane) -> Plane { a.with(vDSP.add(a.values, b.values)) }
    static func - (a: Plane, b: Plane) -> Plane { a.with(vDSP.subtract(a.values, b.values)) }
    static func * (a: Plane, b: Plane) -> Plane { a.with(vDSP.multiply(a.values, b.values)) }
    static func / (a: Plane, b: Plane) -> Plane { a.with(vDSP.divide(a.values, b.values)) }
    static func * (a: Plane, b: Float) -> Plane { a.with(vDSP.multiply(b, a.values)) }
    static func + (a: Plane, b: Float) -> Plane { a.with(vDSP.add(b, a.values)) }

    var squared: Plane { with(vDSP.square(values)) }
    var magnitude: Plane { with(vDSP.absolute(values)) }
    var squareRoot: Plane { with(vForce.sqrt(values)) }

    func clipped(_ range: ClosedRange<Float>) -> Plane { with(vDSP.clip(values, to: range)) }
    static func maximum(_ a: Plane, _ b: Plane) -> Plane { a.with(vDSP.maximum(a.values, b.values)) }
    static func minimum(_ a: Plane, _ b: Plane) -> Plane { a.with(vDSP.minimum(a.values, b.values)) }

    /// 0 at `low` and below, 1 at `high` and above, smooth between them. `low` above `high` turns it around.
    func smoothstep(_ low: Float, _ high: Float) -> Plane {
        let t = ((self + -low) * (1 / (high - low))).clipped(0...1)
        // t² (3 − 2t)
        return t.squared * (t * -2 + 3)
    }

    /// Between 0 and 1, and exactly 0 where it is nearly 0: what must not change does not change at all.
    var ended: Plane { with(vDSP.threshold(clipped(0...1).values, to: 0.004, with: .zeroFill)) }

    var sum: Float { vDSP.sum(values) }
    var mean: Float { vDSP.mean(values) }

    // MARK: - Neighbourhoods

    /// A Gaussian blur; the edge pixels repeat beyond the edges.
    func blurred(_ sigma: Double) -> Plane {
        guard sigma > 0.05 else { return self }
        let radius = max(1, Int((sigma * 3).rounded(.up)))
        var kernel = (-radius...radius).map { Float(exp(-Double($0 * $0) / (2 * sigma * sigma))) }
        kernel = vDSP.divide(kernel, vDSP.sum(kernel))
        return filtered { source, target in
            vImageSepConvolve_PlanarF(
                source, target, nil, 0, 0, kernel, UInt32(kernel.count), kernel, UInt32(kernel.count), 0, 0,
                vImage_Flags(kvImageEdgeExtend))
        }
    }

    /// The largest (or smallest) value within `radius` pixels to each side.
    func spread(_ radius: Int, smallest: Bool = false) -> Plane {
        guard radius > 0 else { return self }
        let side = vImagePixelCount(radius * 2 + 1)
        return filtered { source, target in
            smallest
                ? vImageMin_PlanarF(source, target, nil, 0, 0, side, side, vImage_Flags(kvImageNoFlags))
                : vImageMax_PlanarF(source, target, nil, 0, 0, side, side, vImage_Flags(kvImageNoFlags))
        }
    }

    /// The average of a square `radius` pixels to each side: unlike a Gaussian, it ends exactly there.
    func averaged(_ radius: Int) -> Plane {
        guard radius > 0 else { return self }
        let kernel = [Float](repeating: 1 / Float(radius * 2 + 1), count: radius * 2 + 1)
        return filtered { source, target in
            vImageSepConvolve_PlanarF(
                source, target, nil, 0, 0, kernel, UInt32(kernel.count), kernel, UInt32(kernel.count), 0, 0,
                vImage_Flags(kvImageEdgeExtend))
        }
    }

    /// The same picture on another grid.
    func scaled(width newWidth: Int, height newHeight: Int) -> Plane {
        guard newWidth != width || newHeight != height else { return self }
        return filtered(width: newWidth, height: newHeight) { source, target in
            vImageScale_PlanarF(source, target, nil, vImage_Flags(kvImageHighQualityResampling | kvImageEdgeExtend))
        }
    }

    private func filtered(
        width newWidth: Int? = nil, height newHeight: Int? = nil,
        _ filter: (UnsafePointer<vImage_Buffer>, UnsafePointer<vImage_Buffer>) -> vImage_Error
    ) -> Plane {
        var result = Plane(width: newWidth ?? width, height: newHeight ?? height)
        let targetWidth = result.width, targetHeight = result.height
        values.withUnsafeBufferPointer { from in
            result.values.withUnsafeMutableBufferPointer { to in
                var source = vImage_Buffer(
                    data: UnsafeMutableRawPointer(mutating: from.baseAddress!), height: vImagePixelCount(height),
                    width: vImagePixelCount(width), rowBytes: width * 4)
                var target = vImage_Buffer(
                    data: to.baseAddress!, height: vImagePixelCount(targetHeight), width: vImagePixelCount(targetWidth),
                    rowBytes: targetWidth * 4)
                let error = filter(&source, &target)
                assert(error == kvImageNoError, "vImage error \(error)")
            }
        }
        return result
    }

    /// The values at the places `x × scaleX + offsetX`, `y × scaleY + offsetY` (pixel centres are whole numbers), between
    /// the pixels by a straight line.
    func sampled(scaleX: Double, offsetX: Double, scaleY: Double, offsetY: Double) -> Plane {
        var result = Plane(width: width, height: height)
        let last = Double(width) - 1.001
        let columns = (0..<width).map { column in Float(min(max(Double(column) * scaleX + offsetX, 0), last)) }
        var row = [Float](repeating: 0, count: width)
        values.withUnsafeBufferPointer { from in
            result.values.withUnsafeMutableBufferPointer { to in
                for y in 0..<height {
                    Plane.interpolateRow(
                        from.baseAddress!, width: width, height: height, y: Double(y) * scaleY + offsetY, columns: columns,
                        scratch: &row, into: to.baseAddress! + y * width)
                }
            }
        }
        return result
    }

    /// The same picture on another grid, by straight lines between the values: 0 stays 0 next to a 0.
    func stretched(width newWidth: Int, height newHeight: Int) -> Plane {
        guard newWidth != width || newHeight != height else { return self }
        var result = Plane(width: newWidth, height: newHeight)
        let columns = Plane.columns(0..<newWidth, of: Double(newWidth), grid: width)
        var row = [Float](repeating: 0, count: width)
        values.withUnsafeBufferPointer { from in
            result.values.withUnsafeMutableBufferPointer { to in
                for y in 0..<newHeight {
                    Plane.interpolateRow(
                        from.baseAddress!, width: width, height: height,
                        y: (Double(y) + 0.5) * Double(height) / Double(newHeight) - 0.5, columns: columns,
                        scratch: &row, into: to.baseAddress! + y * newWidth)
                }
            }
        }
        return result
    }

    /// The places on a grid of `grid` columns of these columns of a picture that is `length` wide.
    static func columns(_ range: Range<Int>, of length: Double, grid: Int) -> [Float] {
        let step = Double(grid) / length, last = Double(grid) - 1.001
        return range.map { column in Float(min(max((Double(column) + 0.5) * step - 0.5, 0), last)) }
    }

    /// One row between the rows and columns of a grid: `columns` are places from 0 to `width` − 1.001.
    static func interpolateRow(
        _ grid: UnsafePointer<Float>, width: Int, height: Int, y: Double, columns: [Float],
        scratch: inout [Float], into target: UnsafeMutablePointer<Float>
    ) {
        let place = min(max(y, 0), Double(height - 1))
        let above = min(Int(place), max(0, height - 2))
        var part = Float(place - Double(above))
        let below = min(above + 1, height - 1)
        vDSP_vintb(
            grid + above * width, 1, grid + below * width, 1, &part, &scratch, 1, vDSP_Length(width))
        vDSP_vlint(scratch, columns, 1, target, 1, vDSP_Length(columns.count), vDSP_Length(width))
    }

    /// The values outside of `rect` are those of the nearest place inside.
    func extended(from rect: CGRect) -> Plane {
        let left = min(max(0, Int(rect.minX.rounded(.up))), width - 1), right = max(left, min(width, Int(rect.maxX.rounded(.down))) - 1)
        let top = min(max(0, Int(rect.minY.rounded(.up))), height - 1), bottom = max(top, min(height, Int(rect.maxY.rounded(.down))) - 1)
        guard left > 0 || top > 0 || right < width - 1 || bottom < height - 1 else { return self }
        var result = self
        for y in 0..<height {
            let from = min(max(y, top), bottom) * width
            let row = [Float](repeating: values[from + left], count: left) + values[(from + left)...(from + right)]
                + [Float](repeating: values[from + right], count: width - 1 - right)
            result.values.replaceSubrange((y * width)..<((y + 1) * width), with: row)
        }
        return result
    }
}
