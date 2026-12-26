import Accelerate
import CoreGraphics
import Foundation
import Vision

/// Whether two photos show the same scene, and how sharp a photo is. Both work on thumbnails.
public enum PhotoLikeness {
    /// What Vision says of a picture as a whole. Two of them have a distance.
    public struct Print: @unchecked Sendable {
        fileprivate let observation: VNFeaturePrintObservation
    }

    /// Up to this distance two photos are alike. Measured on a library of some hundred photos with at most ten seconds between two:
    /// 67 groups, the largest with 6 photos.
    public static let mostDistance: Float = 0.4
    /// `mostDistance` is a distance between prints of this version: another one has another scale.
    private static let revision = VNGenerateImageFeaturePrintRequestRevision2

    public static func print(_ image: CGImage) throws -> Print {
        let request = VNGenerateImageFeaturePrintRequest()
        request.revision = revision
        try VNImageRequestHandler(cgImage: image).perform([request])
        guard let observation = request.results?.first else { throw CocoaError(.featureUnsupported) }
        return Print(observation: observation)
    }

    public static func distance(_ a: Print, _ b: Print) throws -> Float {
        var distance: Float = 0
        try a.observation.computeDistance(&distance, to: b.observation)
        return distance
    }

    /// The variance of the edges (a Laplacian) in the grey picture: fine detail makes it large, blur makes it small. Only
    /// photos of the same scene and size can be compared.
    public static func sharpness(_ image: CGImage) -> Double {
        let width = image.width, height = image.height
        guard width > 2, height > 2 else { return 0 }
        var grey = [UInt8](repeating: 0, count: width * height)
        let isDrawn = grey.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard isDrawn else { return 0 }
        let edges = vDSP.convolve(
            vDSP.integerToFloatingPoint(grey, floatingPointType: Float.self), rowCount: height, columnCount: width,
            with3x3Kernel: [0, 1, 0, 1, -4, 1, 0, 1, 0])
        let mean = vDSP.mean(edges)
        return Double(vDSP.meanSquare(edges) - mean * mean)
    }
}
