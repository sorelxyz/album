import CoreImage
import Foundation
import ImageIO
import RollCore
import UniformTypeIdentifiers

public enum PhotoExporterError: Error, Sendable, Equatable {
    case encodingFailed
}

/// Makes a JPG of one photo with its edits ("Save as JPG"): sRGB, upright, quality 0.9. The original is only read.
///
/// It keeps the photo open, so the sizes of the panel are made one after the other without opening it again.
public actor PhotoExporter {
    public static let quality = 0.9

    /// The size of the photo before its crop.
    public nonisolated let sourceSize: CGSize
    private let url: URL
    /// Only used in the actor, after `init`.
    private nonisolated(unsafe) let source: EditRenderSource
    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// Throws `EditRendererError.unreadableImage` for a file that is no photo.
    public init(url: URL) throws {
        let source = try EditRenderSource(url: url)
        self.url = url
        self.source = source
        sourceSize = source.size
    }

    /// The pixels of `jpeg(recipe:longEdge:keepsLocation:)` for a photo of `sourceSize` (upright, before its crop).
    public static func pixelSize(sourceSize: CGSize, recipe: EditRecipe, longEdge: Int?) -> CGSize {
        let size = EditRenderSource.outputSize(sourceSize: sourceSize, recipe: recipe, maxPixel: longEdge)
        return CGSize(width: max(1, size.width.rounded()), height: max(1, size.height.rounded()))
    }

    /// `longEdge` nil is the full size; a photo is never made larger. Without the location the file has no serial
    /// numbers, no name of the camera's owner and no comments either. The artist and the copyright stay, and so do the
    /// camera, the lens and the exact time (`ExportMetadata`).
    public func jpeg(recipe: EditRecipe, longEdge: Int?, keepsLocation: Bool) throws -> Data {
        try Task.checkCancellation()
        let image = source.image(recipe: recipe, maxPixel: longEdge)
        guard !image.extent.isEmpty, !image.extent.isInfinite else { throw PhotoExporterError.encodingFailed }
        // Whole pixels: a RAW decoder can return fractional extents.
        let origin = CGPoint(x: image.extent.minX.rounded(.down), y: image.extent.minY.rounded(.down))
        let extent = CGRect(origin: origin, size: Self.pixelSize(
            sourceSize: sourceSize, recipe: recipe, longEdge: longEdge))
        guard let rendered = Self.context.createCGImage(
            image.clampedToExtent(), from: extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        else { throw PhotoExporterError.encodingFailed }
        try Task.checkCancellation()
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw PhotoExporterError.encodingFailed }
        var properties = ExportMetadata.properties(of: url, keepsLocation: keepsLocation)
        properties[kCGImageDestinationLossyCompressionQuality] = Self.quality
        CGImageDestinationAddImage(destination, rendered, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw PhotoExporterError.encodingFailed }
        return data as Data
    }

    // MARK: Files

    /// Writes a new file in `folder`, named as the original. A name that is there already gets a number: no file is ever
    /// overwritten, also not one that appears at the same moment.
    public static func write(_ data: Data, originalName: String, in folder: URL) throws -> URL {
        let base = baseName(originalName)
        var number = 1
        while true {
            let url = folder.appendingPathComponent(number == 1 ? "\(base).jpg" : "\(base) \(number).jpg", isDirectory: false)
            let file = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
            if file < 0 {
                let reason = errno
                guard reason == EEXIST, number < 100_000 else {
                    let code: CocoaError.Code = switch reason {
                    case ENOSPC, EDQUOT: .fileWriteOutOfSpace
                    case ENOENT, ENOTDIR: .fileNoSuchFile
                    case EROFS: .fileWriteVolumeReadOnly
                    default: .fileWriteNoPermission
                    }
                    throw CocoaError(code, userInfo: [NSFilePathErrorKey: url.path])
                }
                number += 1
                continue
            }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: false)
            let result = Result { try handle.write(contentsOf: data) }
            let closed = close(file) == 0
            guard case .success = result, closed else {
                // Half a photo helps nobody; this file is the one made above.
                unlink(url.path)
                try result.get()
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
            }
            return url
        }
    }

    /// The original's name without its extension, safe as a file name.
    static func baseName(_ originalName: String) -> String {
        var name = (originalName as NSString).lastPathComponent
        name = (name as NSString).deletingPathExtension
            .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .filter { !$0.unicodeScalars.contains { $0.value < 32 } }
        while name.hasPrefix(".") { name.removeFirst() }
        // 255 bytes at most, with room for a number and the extension.
        while name.utf8.count > 230 { name.removeLast() }
        name = name.trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "Photo" : name
    }
}

/// What an exported file says about its photo.
enum ExportMetadata {
    /// Everything that a file without the location may say: the date, the camera, the lens and the exposure, and who has the
    /// rights. A list of what is allowed, so that a field nobody thought of is never given away.
    private static let allowedTIFF = names([
        kCGImagePropertyTIFFMake, kCGImagePropertyTIFFModel, kCGImagePropertyTIFFDateTime, kCGImagePropertyTIFFArtist,
        kCGImagePropertyTIFFCopyright,
    ])
    private static let allowedExif = names([
        kCGImagePropertyExifExposureTime, kCGImagePropertyExifFNumber, kCGImagePropertyExifExposureProgram,
        kCGImagePropertyExifISOSpeedRatings, kCGImagePropertyExifSensitivityType,
        kCGImagePropertyExifRecommendedExposureIndex, kCGImagePropertyExifDateTimeOriginal,
        kCGImagePropertyExifDateTimeDigitized, kCGImagePropertyExifOffsetTime, kCGImagePropertyExifOffsetTimeOriginal,
        kCGImagePropertyExifOffsetTimeDigitized, kCGImagePropertyExifSubsecTime, kCGImagePropertyExifSubsecTimeOriginal,
        kCGImagePropertyExifSubsecTimeDigitized, kCGImagePropertyExifShutterSpeedValue, kCGImagePropertyExifApertureValue,
        kCGImagePropertyExifBrightnessValue, kCGImagePropertyExifExposureBiasValue, kCGImagePropertyExifMaxApertureValue,
        kCGImagePropertyExifMeteringMode, kCGImagePropertyExifLightSource, kCGImagePropertyExifFlash,
        kCGImagePropertyExifFocalLength, kCGImagePropertyExifFocalLenIn35mmFilm, kCGImagePropertyExifExposureMode,
        kCGImagePropertyExifWhiteBalance, kCGImagePropertyExifSceneCaptureType, kCGImagePropertyExifLensMake,
        kCGImagePropertyExifLensModel, kCGImagePropertyExifLensSpecification,
    ])
    /// What only the original's own pixels had.
    private static let ownExif = names([
        kCGImagePropertyExifMakerNote, kCGImagePropertyExifPixelXDimension, kCGImagePropertyExifPixelYDimension,
        kCGImagePropertyExifComponentsConfiguration, kCGImagePropertyExifCompressedBitsPerPixel,
        kCGImagePropertyExifSubjectArea, kCGImagePropertyExifSubjectLocation, kCGImagePropertyExifCFAPattern,
        kCGImagePropertyExifColorSpace, kCGImagePropertyExifGamma,
    ])

    private static func names(_ keys: [CFString]) -> Set<String> { Set(keys.map { $0 as String }) }

    static func properties(of url: URL, keepsLocation: Bool) -> [CFString: Any] {
        guard let header = ImageHeader(url: url) else { return [kCGImagePropertyOrientation: 1] }
        var exif = header.exif.filter { key, _ in keepsLocation ? !ownExif.contains(key) : allowedExif.contains(key) }
        // Some RAW files have the time zone only in their preview.
        if exif[kCGImagePropertyExifOffsetTimeOriginal as String] == nil,
           exif[kCGImagePropertyExifDateTimeOriginal as String] != nil,
           let offset = MetadataReader.embeddedJPEGOffsetTime(url: url, source: header.source) {
            exif[kCGImagePropertyExifOffsetTimeOriginal as String] = offset
        }
        exif[kCGImagePropertyExifColorSpace as String] = 1
        var tiff = header.tiff.filter { key, _ in allowedTIFF.contains(key) }
        tiff[kCGImagePropertyTIFFOrientation as String] = 1
        var result: [CFString: Any] = [
            kCGImagePropertyOrientation: 1, kCGImagePropertyTIFFDictionary: tiff, kCGImagePropertyExifDictionary: exif,
        ]
        guard keepsLocation else { return result }
        for key in [kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary, kCGImagePropertyExifAuxDictionary] {
            if let values = header.top[key as String] as? [String: Any], !values.isEmpty { result[key] = values }
        }
        return result
    }
}
