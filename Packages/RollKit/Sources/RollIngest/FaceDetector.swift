import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

/// A face that Vision found in an image.
public struct DetectedFace: Sendable, Hashable {
    /// The face box, normalized to the image, origin bottom-left (as Vision reports it).
    public var rect: CGRect
    /// Five points, normalized to the image, origin bottom-left: the eye on the image's left, the
    /// other eye, the nose, the mouth corner on the image's left, the other mouth corner.
    public var landmarks5: [CGPoint]
    /// Vision's face capture quality, 0 to 1 (0 when Vision gives none).
    public var quality: Float

    public init(rect: CGRect, landmarks5: [CGPoint], quality: Float) {
        self.rect = rect
        self.landmarks5 = landmarks5
        self.quality = quality
    }
}

/// Finds faces with Apple Vision and cuts the aligned 112 × 112 crops that the face embedder reads.
public enum FaceDetector {
    /// Faces smaller than this on their short side (in pixels of the image passed in) are dropped.
    public static let minimumFacePixels = 80
    /// The side of an aligned crop.
    public static let cropSize = 112
    /// The side of a face thumbnail (`faceThumbnailJPEG`).
    public static let thumbnailSize = 256

    /// The ArcFace five-point template in a 112 × 112 crop, origin top-left: left eye, right eye,
    /// nose, left mouth corner, right mouth corner.
    static let arcFaceTemplate: [CGPoint] = [
        CGPoint(x: 38.2946, y: 51.6963),
        CGPoint(x: 73.5318, y: 51.5014),
        CGPoint(x: 56.0252, y: 71.7366),
        CGPoint(x: 41.5493, y: 92.3655),
        CGPoint(x: 70.7299, y: 92.2041),
    ]

    // MARK: - Detection

    /// The faces in `cgImage` with five landmarks each, larger first. Faces under
    /// `minimumFacePixels` on the short side, and faces without landmarks, are dropped.
    public static func detect(cgImage: CGImage) throws -> [DetectedFace] {
        try detect(cgImage: cgImage, minimumFacePixels: minimumFacePixels)
    }

    static func detect(cgImage: CGImage, minimumFacePixels: Int) throws -> [DetectedFace] {
        let width = CGFloat(cgImage.width), height = CGFloat(cgImage.height)
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        let rectangles = VNDetectFaceRectanglesRequest()
        try handler.perform([rectangles])
        let boxes = (rectangles.results ?? []).filter { face in
            min(face.boundingBox.width * width, face.boundingBox.height * height) >= CGFloat(minimumFacePixels)
        }
        guard !boxes.isEmpty else { return [] }

        let landmarks = VNDetectFaceLandmarksRequest()
        landmarks.inputFaceObservations = boxes
        let quality = VNDetectFaceCaptureQualityRequest()
        quality.inputFaceObservations = boxes
        try handler.perform([landmarks, quality])
        let qualities = quality.results ?? []

        var faces: [DetectedFace] = []
        for observation in landmarks.results ?? [] {
            guard let points = fivePoints(observation) else { continue }
            let match = qualities.max { overlap($0.boundingBox, observation.boundingBox) < overlap($1.boundingBox, observation.boundingBox) }
            let score = match.flatMap { overlap($0.boundingBox, observation.boundingBox) > 0.5 ? $0.faceCaptureQuality : nil }
            faces.append(DetectedFace(rect: observation.boundingBox, landmarks5: points, quality: score ?? 0))
        }
        return faces.sorted { $0.rect.width * $0.rect.height > $1.rect.width * $1.rect.height }
    }

    /// Intersection over union of two boxes.
    private static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        guard !i.isNull, i.width > 0, i.height > 0 else { return 0 }
        let inter = i.width * i.height
        return inter / (a.width * a.height + b.width * b.height - inter)
    }

    /// Eye centres (pupils when Vision has them), the nose centre and the mouth corners, in image
    /// coordinates normalized with origin bottom-left. Nil when a region is missing.
    private static func fivePoints(_ face: VNFaceObservation) -> [CGPoint]? {
        guard let marks = face.landmarks else { return nil }
        let box = face.boundingBox
        func image(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint]? {
            guard let region, region.pointCount > 0 else { return nil }
            return region.normalizedPoints.map { p in
                CGPoint(x: box.minX + CGFloat(p.x) * box.width, y: box.minY + CGFloat(p.y) * box.height)
            }
        }
        func centre(_ points: [CGPoint]) -> CGPoint {
            CGPoint(x: points.map(\.x).reduce(0, +) / CGFloat(points.count),
                    y: points.map(\.y).reduce(0, +) / CGFloat(points.count))
        }
        guard let eyeA = (image(marks.leftPupil) ?? image(marks.leftEye)).map(centre),
              let eyeB = (image(marks.rightPupil) ?? image(marks.rightEye)).map(centre),
              let nose = image(marks.nose).map(centre),
              let lips = image(marks.outerLips), lips.count >= 2
        else { return nil }
        // Order by the image, not by Vision's naming: the eye with the smaller x comes first.
        let (left, right) = eyeA.x <= eyeB.x ? (eyeA, eyeB) : (eyeB, eyeA)
        // Mouth corners: the lip points farthest along the line from the left to the right eye.
        let axis = CGPoint(x: right.x - left.x, y: right.y - left.y)
        func along(_ p: CGPoint) -> CGFloat { p.x * axis.x + p.y * axis.y }
        guard let mouthLeft = lips.min(by: { along($0) < along($1) }),
              let mouthRight = lips.max(by: { along($0) < along($1) })
        else { return nil }
        return [left, right, nose, mouthLeft, mouthRight]
    }

    // MARK: - Alignment

    /// A similarity transform `x' = p·x − q·y + tx`, `y' = q·x + p·y + ty` (scale, rotation, move).
    struct Similarity: Equatable {
        var p: Double, q: Double, tx: Double, ty: Double
    }

    /// The least-squares similarity transform that maps `source` onto `target`.
    static func similarity(from source: [CGPoint], to target: [CGPoint]) -> Similarity {
        let n = Double(min(source.count, target.count))
        let sx = source.prefix(Int(n)).reduce(0) { $0 + Double($1.x) } / n
        let sy = source.prefix(Int(n)).reduce(0) { $0 + Double($1.y) } / n
        let dx = target.prefix(Int(n)).reduce(0) { $0 + Double($1.x) } / n
        let dy = target.prefix(Int(n)).reduce(0) { $0 + Double($1.y) } / n
        var dot = 0.0, cross = 0.0, norm = 0.0
        for (s, d) in zip(source, target) {
            let x = Double(s.x) - sx, y = Double(s.y) - sy
            let u = Double(d.x) - dx, v = Double(d.y) - dy
            dot += x * u + y * v
            cross += x * v - y * u
            norm += x * x + y * y
        }
        guard norm > 0 else { return Similarity(p: 1, q: 0, tx: dx - sx, ty: dy - sy) }
        let p = dot / norm, q = cross / norm
        return Similarity(p: p, q: q, tx: dx - (p * sx - q * sy), ty: dy - (q * sx + p * sy))
    }

    /// The face warped onto the ArcFace template: 112 × 112, RGB, black outside the image.
    public static func alignedCrop(cgImage: CGImage, face: DetectedFace) -> CGImage {
        let w = Double(cgImage.width), h = Double(cgImage.height)
        // Landmarks in pixels with origin top-left, the template's convention.
        let source = face.landmarks5.map { CGPoint(x: Double($0.x) * w, y: (1 - Double($0.y)) * h) }
        let t = similarity(from: source, to: arcFaceTemplate)
        // The same map between the bottom-left coordinates of the image and of the crop:
        // crop = (p·X + q·Y + tx − q·h,  −q·X + p·Y + size − ty − p·h).
        let size = Double(cropSize)
        let transform = CGAffineTransform(
            a: t.p, b: -t.q, c: t.q, d: t.p, tx: t.tx - t.q * h, ty: size - t.ty - t.p * h)
        guard let context = CGContext(
            data: nil, width: cropSize, height: cropSize, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { fatalError("A 112 × 112 sRGB bitmap context is always available") }
        context.interpolationQuality = .high
        context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: cropSize, height: cropSize))
        context.concatenate(transform)
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let crop = context.makeImage() else { fatalError("A bitmap context always makes an image") }
        return crop
    }

    // MARK: - Images

    /// An upright image of a photo file at most `maxPixelSize` on the long side. RAW files use their
    /// embedded preview (never a full RAW decode), as `Thumbnailer` does.
    public static func image(contentsOf url: URL, maxPixelSize: Int) throws -> CGImage {
        try Thumbnailer.photoImage(url, maxPixelSize: maxPixelSize)
    }

    /// A square JPEG of the face for the People tab: the face box grown 1.6 times, kept inside the
    /// image, scaled to `size` pixels.
    public static func faceThumbnailJPEG(cgImage: CGImage, rect: CGRect, size: Int = thumbnailSize) throws -> Data {
        let w = CGFloat(cgImage.width), h = CGFloat(cgImage.height)
        let side = min(max(rect.width * w, rect.height * h) * 1.6, w, h)
        // Top-left pixel coordinates for CGImage.cropping(to:).
        var x = rect.midX * w - side / 2
        var y = (1 - rect.midY) * h - side / 2
        x = min(max(0, x), w - side)
        y = min(max(0, y), h - side)
        guard let square = cgImage.cropping(to: CGRect(x: x, y: y, width: side, height: side).integral),
              let context = CGContext(
                  data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw ThumbnailerError.encodingFailed }
        // Small faces are scaled up too, so every face thumbnail has the same size.
        context.interpolationQuality = .high
        context.draw(square, in: CGRect(x: 0, y: 0, width: size, height: size))
        guard let image = context.makeImage() else { throw ThumbnailerError.encodingFailed }
        return try Thumbnailer.jpegData(image)
    }
}
