import AVFoundation
import Foundation
import ImageIO
import RollCore

/// Capture metadata of one photo or video.
public struct MediaMetadata: Sendable, Hashable {
    /// The instant of capture. When the time zone is unknown, the camera's local time is read
    /// in the Mac's current time zone.
    public var captureDate: Date
    /// Offset from UTC at capture (EXIF `OffsetTimeOriginal`), when known.
    public var timeZoneOffsetSeconds: Int?
    /// Displayed size (orientation applied).
    public var pixelWidth: Int?
    public var pixelHeight: Int?
    public var durationSeconds: Double?
    public var cameraModel: String?
    public var cameraSerial: String?
    public var lensModel: String?
    public var focalLength: Double?
    public var aperture: Double?
    public var shutterSeconds: Double?
    public var iso: Int?

    public init(
        captureDate: Date, timeZoneOffsetSeconds: Int? = nil, pixelWidth: Int? = nil, pixelHeight: Int? = nil,
        durationSeconds: Double? = nil, cameraModel: String? = nil, cameraSerial: String? = nil,
        lensModel: String? = nil, focalLength: Double? = nil, aperture: Double? = nil,
        shutterSeconds: Double? = nil, iso: Int? = nil
    ) {
        self.captureDate = captureDate
        self.timeZoneOffsetSeconds = timeZoneOffsetSeconds
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.durationSeconds = durationSeconds
        self.cameraModel = cameraModel
        self.cameraSerial = cameraSerial
        self.lensModel = lensModel
        self.focalLength = focalLength
        self.aperture = aperture
        self.shutterSeconds = shutterSeconds
        self.iso = iso
    }
}

/// Reads capture metadata. Photos use ImageIO (headers only, never a RAW decode);
/// videos use AVFoundation. The file modification date is the last fallback for the date.
public enum MetadataReader {
    public static func read(_ url: URL, kind: MediaKind) async throws -> MediaMetadata {
        switch kind {
        case .photo: return try readPhoto(url)
        case .video: return try await readVideo(url)
        }
    }

    // MARK: - Photos

    static func readPhoto(_ url: URL) throws -> MediaMetadata {
        guard let header = ImageHeader(url: url) else {
            return MediaMetadata(captureDate: try modificationDate(url))
        }
        var offset = header.offsetTimeOriginal.flatMap(parseOffset)
        if offset == nil {
            offset = embeddedJPEGOffsetTime(url: url, source: header.source).flatMap(parseOffset)
        }
        let date = try header.captureDate(offsetSeconds: offset) ?? modificationDate(url)

        var width = header.int(header.top, kCGImagePropertyPixelWidth)
        var height = header.int(header.top, kCGImagePropertyPixelHeight)
        if let orientation = header.int(header.top, kCGImagePropertyOrientation), (5...8).contains(orientation) {
            swap(&width, &height)
        }
        let exif = header.exif
        let isoValues = exif[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber]
        let iso = isoValues?.first?.intValue ?? header.int(exif, kCGImagePropertyExifRecommendedExposureIndex)
        return MediaMetadata(
            captureDate: date,
            timeZoneOffsetSeconds: offset,
            pixelWidth: width,
            pixelHeight: height,
            cameraModel: header.model,
            cameraSerial: header.serial,
            lensModel: header.string(header.exifAux, kCGImagePropertyExifAuxLensModel)
                ?? header.string(exif, kCGImagePropertyExifLensModel),
            focalLength: header.double(exif, kCGImagePropertyExifFocalLength),
            aperture: header.double(exif, kCGImagePropertyExifFNumber),
            shutterSeconds: header.double(exif, kCGImagePropertyExifExposureTime),
            iso: iso
        )
    }

    /// RW2 files carry `OffsetTimeOriginal` only in the embedded JPEG preview. Reads that JPEG's
    /// bytes (about 0.9 MB) through the `{raw}` thumbnail offsets and parses its EXIF.
    static func embeddedJPEGOffsetTime(url: URL, source: CGImageSource) -> String? {
        guard let data = embeddedJPEG(url: url, source: source),
              let jpeg = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(jpeg, 0, nil) as? [String: Any],
              let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any]
        else { return nil }
        return (exif[kCGImagePropertyExifOffsetTimeOriginal as String] as? String)
            ?? (exif[kCGImagePropertyExifOffsetTime as String] as? String)
    }

    /// The largest embedded JPEG listed in the container's `{raw}` thumbnails, if any.
    static func embeddedJPEG(url: URL, source: CGImageSource) -> Data? {
        guard let container = CGImageSourceCopyProperties(source, nil) as? [String: Any],
              let raw = container["{raw}"] as? [String: Any],
              let thumbs = raw["Thumbnails"] as? [[String: Any]]
        else { return nil }
        let best = thumbs.max { lhs, rhs in
            ((lhs["Width"] as? Int) ?? 0) < ((rhs["Width"] as? Int) ?? 0)
        }
        guard let best,
              let offset = (best["JPEGOffset"] as? NSNumber)?.uint64Value,
              let length = (best["JPEGLength"] as? NSNumber)?.intValue, length > 0,
              let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: offset)) != nil,
              let data = try? handle.read(upToCount: length), data.count == length,
              data.starts(with: [0xFF, 0xD8])
        else { return nil }
        return data
    }

    // MARK: - Videos

    static func readVideo(_ url: URL) async throws -> MediaMetadata {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        var width: Int?
        var height: Int?
        if let track = try await asset.loadTracks(withMediaType: .video).first {
            let (size, transform) = try await track.load(.naturalSize, .preferredTransform)
            let shown = size.applying(transform)
            width = Int(abs(shown.width).rounded())
            height = Int(abs(shown.height).rounded())
        }

        var date: Date?
        var offset: Int?
        if let item = try await asset.load(.creationDate) {
            let (dateValue, stringValue) = try await item.load(.dateValue, .stringValue)
            date = dateValue
            offset = stringValue.flatMap(trailingOffset)
        }
        var model: String?
        let common = try await asset.load(.commonMetadata)
        if let item = AVMetadataItem.metadataItems(from: common, filteredByIdentifier: .commonIdentifierModel).first {
            model = try await item.load(.stringValue)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        return MediaMetadata(
            captureDate: try date ?? modificationDate(url),
            timeZoneOffsetSeconds: offset,
            pixelWidth: width,
            pixelHeight: height,
            durationSeconds: duration.isNumeric ? duration.seconds : nil,
            cameraModel: model.flatMap { $0.isEmpty ? nil : $0 }
        )
    }

    // MARK: - Helpers

    static func modificationDate(_ url: URL) throws -> Date {
        let values = try url.resourceValues(forKeys: [.contentModificationDateKey])
        guard let date = values.contentModificationDate else { throw CocoaError(.fileReadUnknown) }
        return date
    }

    /// Parses an EXIF offset like `-08:00`, `+0530` or `Z` into seconds.
    static func parseOffset(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed == "Z" { return 0 }
        guard let sign = trimmed.first, sign == "+" || sign == "-" else { return nil }
        let digits = trimmed.dropFirst().filter { $0 != ":" }
        guard digits.count == 4, digits.allSatisfy(\.isASCII), let value = Int(digits) else { return nil }
        let hours = value / 100, minutes = value % 100
        guard hours <= 18, minutes < 60 else { return nil }
        let seconds = hours * 3600 + minutes * 60
        return sign == "-" ? -seconds : seconds
    }

    /// The offset at the end of an ISO 8601 date string, e.g. `2023-09-12T12:35:46-0800`.
    static func trailingOffset(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.hasSuffix("Z") { return 0 }
        for length in [6, 5] where trimmed.count > length + 10 {
            let tail = String(trimmed.suffix(length))
            if let offset = parseOffset(tail) { return offset }
        }
        return nil
    }
}

/// The ImageIO properties of a still image, read without decoding pixels.
struct ImageHeader {
    let source: CGImageSource
    let top: [String: Any]

    init?(url: URL) {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
              CGImageSourceGetCount(source) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [String: Any]
        else { return nil }
        self.source = source
        self.top = props
    }

    var exif: [String: Any] { top[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:] }
    var exifAux: [String: Any] { top[kCGImagePropertyExifAuxDictionary as String] as? [String: Any] ?? [:] }
    var tiff: [String: Any] { top[kCGImagePropertyTIFFDictionary as String] as? [String: Any] ?? [:] }

    var model: String? { string(tiff, kCGImagePropertyTIFFModel) }
    var serial: String? {
        string(exifAux, kCGImagePropertyExifAuxSerialNumber) ?? string(exif, kCGImagePropertyExifBodySerialNumber)
    }
    /// EXIF `DateTimeOriginal` (`yyyy:MM:dd HH:mm:ss`), falling back to the digitized and TIFF dates.
    var dateTimeOriginal: String? {
        string(exif, kCGImagePropertyExifDateTimeOriginal)
            ?? string(exif, kCGImagePropertyExifDateTimeDigitized)
            ?? string(tiff, kCGImagePropertyTIFFDateTime)
    }
    var subsecTimeOriginal: String? { string(exif, kCGImagePropertyExifSubsecTimeOriginal) }
    var offsetTimeOriginal: String? { string(exif, kCGImagePropertyExifOffsetTimeOriginal) }

    /// `DateTimeOriginal` as `yyyy-MM-ddTHH:mm:ss` (camera local time, no offset).
    var isoDateOriginal: String? {
        guard let raw = dateTimeOriginal, let parts = Self.components(raw) else { return nil }
        return String(format: "%04d-%02d-%02dT%02d:%02d:%02d",
                      parts.year!, parts.month!, parts.day!, parts.hour!, parts.minute!, parts.second!)
    }

    /// The capture instant. Uses `offsetSeconds` when known, otherwise the current time zone.
    func captureDate(offsetSeconds: Int?) -> Date? {
        guard let raw = dateTimeOriginal, var parts = Self.components(raw) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = offsetSeconds.flatMap(TimeZone.init(secondsFromGMT:)) ?? .current
        parts.timeZone = calendar.timeZone
        guard let whole = calendar.date(from: parts) else { return nil }
        guard let subsec = subsecTimeOriginal, !subsec.isEmpty, subsec.allSatisfy(\.isNumber),
              let fraction = Double("0.\(subsec)")
        else { return whole }
        return whole.addingTimeInterval(fraction)
    }

    static func components(_ raw: String) -> DateComponents? {
        let numbers = raw.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
        guard numbers.count >= 6, numbers[0] > 1900, (1...12).contains(numbers[1]), (1...31).contains(numbers[2])
        else { return nil }
        return DateComponents(year: numbers[0], month: numbers[1], day: numbers[2],
                              hour: numbers[3], minute: numbers[4], second: numbers[5])
    }

    func string(_ dict: [String: Any], _ key: CFString) -> String? {
        guard let value = dict[key as String] else { return nil }
        let text: String
        if let string = value as? String { text = string } else if let number = value as? NSNumber {
            text = number.stringValue
        } else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        return trimmed.isEmpty ? nil : trimmed
    }

    func double(_ dict: [String: Any], _ key: CFString) -> Double? {
        (dict[key as String] as? NSNumber)?.doubleValue ?? (dict[key as String] as? String).flatMap(Double.init)
    }

    func int(_ dict: [String: Any], _ key: CFString) -> Int? {
        (dict[key as String] as? NSNumber)?.intValue
    }
}
