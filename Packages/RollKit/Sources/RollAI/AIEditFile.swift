import CoreGraphics
import Foundation
import ImageIO

/// The file of an AI edit: JPEG in quality 0.98 with the colour profile of the picture, the date and camera of the
/// photo, and the note that a part of it was made with AI. It has no location and no serial numbers.
public enum AIEditFile {
    static let quality = 0.98
    /// The IPTC code for a photo with parts made by an AI model.
    static let sourceType = "http://cv.iptc.org/newscodes/digitalsourcetype/compositeWithTrainedAlgorithmicMedia"

    /// Writes `image` to `url` in one step: the file is complete or not there. A file that is there is replaced.
    /// `timeZoneOffsetSeconds` is the camera's time zone; without it the date is in the time zone of this Mac.
    public static func write(
        _ image: CGImage, to url: URL, captureDate: Date? = nil, timeZoneOffsetSeconds: Int? = nil, cameraModel: String? = nil
    ) throws {
        let data = try data(
            image, captureDate: captureDate, timeZoneOffsetSeconds: timeZoneOffsetSeconds, cameraModel: cameraModel)
        try data.write(to: url, options: .atomic)
    }

    static func data(
        _ image: CGImage, captureDate: Date?, timeZoneOffsetSeconds: Int?, cameraModel: String?
    ) throws -> Data {
        var exif: [CFString: Any] = [:]
        var tiff: [CFString: Any] = [:]
        if let captureDate {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = timeZoneOffsetSeconds.flatMap(TimeZone.init(secondsFromGMT:)) ?? .current
            formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
            let date = formatter.string(from: captureDate)
            exif[kCGImagePropertyExifDateTimeOriginal] = date
            exif[kCGImagePropertyExifDateTimeDigitized] = date
            tiff[kCGImagePropertyTIFFDateTime] = date
            if timeZoneOffsetSeconds != nil {
                formatter.dateFormat = "xxx"
                let offset = formatter.string(from: captureDate)
                exif[kCGImagePropertyExifOffsetTimeOriginal] = offset
                exif[kCGImagePropertyExifOffsetTimeDigitized] = offset
                exif[kCGImagePropertyExifOffsetTime] = offset
            }
            let fraction = captureDate.timeIntervalSince1970 - captureDate.timeIntervalSince1970.rounded(.down)
            if fraction >= 0.001 {
                exif[kCGImagePropertyExifSubsecTimeOriginal] = String(format: "%03d", Int(fraction * 1000))
            }
        }
        if let cameraModel { tiff[kCGImagePropertyTIFFModel] = cameraModel }
        let properties: [CFString: Any] = [
            kCGImagePropertyExifDictionary: exif,
            kCGImagePropertyTIFFDictionary: tiff,
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCExtDigitalSourceType: sourceType],
        ]
        return try AIEditor.file(image, type: .jpeg, quality: quality, properties: properties)
    }
}
