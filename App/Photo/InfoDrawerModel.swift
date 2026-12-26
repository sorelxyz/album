import Foundation
import RollCore
import RollEngine
import RollIngest

/// Everything the details show. The photo view fills it from the catalog (`PhotoDetails`), the importer from a file on
/// the card (`card`), where nobody knows a place, the people or the backup yet.
struct InfoDrawerModel {
    /// Nil for a file on a card.
    var assetID: Int64?
    var kind: MediaKind
    /// Nil when the file has no date.
    var captureDate: Date?
    /// The time zone of the camera; nil: this Mac's.
    var offsetSeconds: Int?
    var place: String?
    var fileName: String
    var byteSize: Int64

    // MARK: Camera

    /// The name on the camera ("LUMIX S5IIX").
    var camera: String?
    var lens: String?
    var focalLength: Double?
    var aperture: Double?
    var shutterSeconds: Double?
    var iso: Int?
    /// Videos only.
    var durationSeconds: Double?
    /// The long edge in pixels.
    var longEdge: Int?

    // MARK: What is in it

    var people: [PersonSummary] = []
    var subjects: [String] = []
    /// The albums. For a file on a card, the ones chosen in the review.
    var collections: [CollectionSummary] = []
    /// Content hashes for the faces and the album pictures, by id.
    var personCoverHashes: [Int64: String] = [:]
    var collectionCoverHashes: [Int64: String] = [:]

    // MARK: Backup

    /// Nil for a file on a card.
    var backup: [BackupLine]?
    /// Where the copies are in the clouds: "2026 / 12 / P1055415.RW2".
    var backupPath: String?
    /// Why its file is not here and does not come now; nil for every other photo.
    var waits: String?
    var isOnThisMac = false
    /// Its file is not here, and a backup place can have it.
    var canDownload = false

    // MARK: AI

    /// What was asked for this AI edit; nil for every other photo.
    var aiPrompt: String?
    /// The photo that it was made from.
    var originalID: Int64?
}

extension InfoDrawerModel {
    /// What the card and the preview image of a file tell.
    static func card(
        item: ReviewItem, card: CardSummary?, properties: ReviewThumbnails.Properties?, timeZone: TimeZone
    ) -> InfoDrawerModel {
        InfoDrawerModel(
            kind: item.kind, captureDate: item.captureDate,
            offsetSeconds: item.captureDate.map { timeZone.secondsFromGMT(for: $0) },
            fileName: item.fileName, byteSize: item.byteSize,
            camera: CardTexts.cameraName(properties?.cameraModel ?? card?.cameraModel), lens: properties?.lensModel,
            focalLength: properties?.focalLength, aperture: properties?.aperture,
            shutterSeconds: properties?.shutterSeconds, iso: properties?.iso,
            longEdge: [properties?.pixelWidth, properties?.pixelHeight].compactMap { $0 }.max())
    }

    /// An AI edit says what was asked. Who, where and when are in the rows, and in the sentence of its original.
    func sentence(now: Date = Date()) -> PhotoSentence {
        if let aiPrompt { return PhotoSentence(aiPrompt: aiPrompt) }
        return PhotoSentence(
            people: people.map { (id: $0.id, name: $0.name) }, subjects: subjects, kind: kind, place: place,
            date: captureDate, timeZone: Formats.timeZone(offsetSeconds: offsetSeconds), now: now)
    }

    /// Bold words, and quieter ones under them.
    struct Row: Equatable {
        var glyph: Glyph
        var title: String
        var detail: String?

        /// Nil without words; the first words move up when the title has none.
        init?(_ glyph: Glyph, _ title: String?, _ detail: String?) {
            let lines = [title, detail].compactMap { $0 }.filter { !$0.isEmpty }
            guard let first = lines.first else { return nil }
            self.glyph = glyph
            self.title = first
            self.detail = lines.count > 1 ? lines[1] : nil
        }
    }

    var dateRow: Row? {
        guard let captureDate else { return nil }
        return Row(
            .calendar, Formats.date(captureDate, pattern: "d MMMM yyyy", offsetSeconds: offsetSeconds),
            Formats.date(captureDate, pattern: "H:mm", offsetSeconds: offsetSeconds))
    }

    /// "35 mm, f/1.4" over "1/250 s, ISO 800"; for a video "4K, 0:42".
    var exposureRow: Row? {
        let iso = iso.map { "ISO \($0)" }
        if kind == .video {
            return Row(.camera, Self.list([Self.resolution(longEdge), durationSeconds.map(Formats.duration)]), iso)
        }
        return Row(
            .camera,
            Self.list([focalLength.map { String(format: "%.0f mm", $0) }, aperture.map { "f/" + Self.number($0) }]),
            Self.list([shutterSeconds.flatMap(Self.shutter), iso]))
    }

    var lensRow: Row? { Row(.lens, lens, camera) }

    /// The name, then the size and what kind of file it is.
    var fileRow: Row? { Row(.file, fileName, Self.list([Formats.bytes(byteSize), Self.format(fileName)])) }

    var cloudRow: Row? {
        guard let backup else { return nil }
        if let waits { return Row(.cloud, "Not on this Mac", waits) }
        let words = CloudWords(backup)
        // Safe, and its original left this Mac or did not come back yet.
        return Row(.cloud, words.isSafe && !isOnThisMac ? "Only in the backup" : words.title, words.detail)
    }

    /// Every copy and where it is, for the tooltip of the cloud row.
    var copies: String {
        ((backup ?? []).map { "\($0.title), \($0.detail)" } + [backupPath].compactMap { $0 }).joined(separator: "\n")
    }

    // MARK: Words

    private static func list(_ parts: [String?]) -> String? {
        let known = parts.compactMap { $0 }
        return known.isEmpty ? nil : known.joined(separator: ", ")
    }

    static func shutter(_ seconds: Double) -> String? {
        guard seconds > 0 else { return nil }
        // Cameras write 1/3 s as 0.33 and 0.4 s as 0.4.
        return seconds > 0.35 ? "\(number(seconds)) s" : "1/\(Int((1 / seconds).rounded())) s"
    }

    static func resolution(_ longEdge: Int?) -> String? {
        guard let longEdge, longEdge > 0 else { return nil }
        return switch longEdge {
        case 7600...: "8K"
        case 5700..<7600: "6K"
        case 3800..<5700: "4K"
        case 1900..<3800: "HD"
        default: "\(longEdge) pixels"
        }
    }

    /// "RAW" for the raw files of every camera, else the usual name of the format.
    static func format(_ fileName: String) -> String? {
        let suffix = URL(filePath: fileName).pathExtension.uppercased()
        switch suffix {
        case "": return nil
        case let raw where MediaTypes.rawExtensions.contains(raw): return "RAW"
        case "JPG": return "JPEG"
        case "HIF", "HEIF": return "HEIC"
        case "TIF": return "TIFF"
        default: return suffix
        }
    }

    private static func number(_ value: Double) -> String {
        value.rounded() == value ? String(format: "%.0f", value) : String(format: "%.1f", value)
    }
}
