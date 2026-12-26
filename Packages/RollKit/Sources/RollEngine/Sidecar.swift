import Foundation
import RollCore

/// The metadata stored next to each original as `<remoteID>.json.age`. It lets a restore with only the
/// `age` CLI and `jq` rebuild `YYYY/MM/<originalName>` and the library facts without the catalog.
struct Sidecar: Codable, Hashable, Sendable {
    struct Camera: Codable, Hashable, Sendable {
        var model: String?
        var serial: String?
    }

    struct Settings: Codable, Hashable, Sendable {
        var focalLength: Double?
        var aperture: Double?
        var shutterSeconds: Double?
        var iso: Int?
        var pixelWidth: Int?
        var pixelHeight: Int?
        var durationSeconds: Double?
    }

    var schema: Int = 1
    var contentHash: String
    var originalName: String
    var kind: MediaKind
    var captureDate: Date
    var timeZoneOffsetSeconds: Int?
    var byteSize: Int64
    var camera: Camera
    var lens: String?
    var settings: Settings
    var collections: [String]
    var subjects: [String]
    // Fields of Album 2. A sidecar of an older version has none of them.
    /// The remote id of the original that this AI edit was made from.
    var aiSource: String?
    /// What the user asked for; only in the sidecar of an AI edit.
    var aiPrompt: String?
    /// True for a favourite (when the sidecar was written), else left out.
    var isFavourite: Bool?

    /// `aiSource`: the remote id of the original, for an AI edit.
    init(asset: Asset, collections: [String], subjects: [String], aiSource: String? = nil) {
        contentHash = asset.contentHash
        originalName = asset.originalName
        kind = asset.kind
        captureDate = asset.captureDate
        timeZoneOffsetSeconds = asset.timeZoneOffsetSeconds
        byteSize = asset.byteSize
        camera = Camera(model: asset.cameraModel, serial: asset.cameraSerial)
        lens = asset.lensModel
        settings = Settings(
            focalLength: asset.focalLength, aperture: asset.aperture, shutterSeconds: asset.shutterSeconds,
            iso: asset.iso, pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight,
            durationSeconds: asset.durationSeconds)
        self.collections = collections
        self.subjects = subjects
        self.aiSource = aiSource
        aiPrompt = asset.aiPrompt
        isFavourite = asset.isFavourite ? true : nil
    }

    /// Sorted keys, ISO 8601 dates.
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }
}
