// Fills a development library for the app: a real catalog (RollCore `Catalog`) with about 80
// assets over three months, subjects, collections, two named people and one unnamed person,
// upload jobs, and thumbnails made with RollIngest `Thumbnailer` from the test fixtures.
//
// Usage: SeedDevLibrary <output-folder> <fixtures-folder>
// Writes <output-folder>/catalog.sqlite and <output-folder>/thumbs/. Content hashes are fake
// (SHA-256 of a counter) but unique. Run it through scripts/seed-dev-library.sh.

import CoreGraphics
import CryptoKit
import Foundation
import GRDB
import ImageIO
import RollCore
import RollIngest
import UniformTypeIdentifiers

struct SeedError: Error, CustomStringConvertible {
    var description: String
}

/// A small deterministic random generator, so every run makes the same library.
struct SeededRandom {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> Double {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return Double(state >> 11) / Double(1 << 53)
    }

    mutating func int(_ range: ClosedRange<Int>) -> Int {
        range.lowerBound + Int(next() * Double(range.count)) % range.count
    }

    mutating func pick<T>(_ values: [T]) -> T {
        values[int(0...(values.count - 1))]
    }
}

struct Day {
    var date: String
    var place: String?
    var count: Int
    var subjects: [String]
    var collection: String?
}

let days: [Day] = [
    Day(date: "2026-12-20", place: "Sinaia", count: 6, subjects: ["mountain", "snow", "dog", "forest"], collection: nil),
    Day(date: "2026-12-19", place: "Bucharest", count: 8, subjects: ["dog", "food", "people", "flower"], collection: nil),
    Day(date: "2026-12-18", place: "Bucharest", count: 6, subjects: ["city", "coffee", "food", "sunset"], collection: nil),
    Day(date: "2026-12-12", place: "Bucharest", count: 4, subjects: ["flower", "cat", "house"], collection: nil),
    Day(date: "2026-12-02", place: "Bucharest", count: 5, subjects: ["city", "street", "building"], collection: "City walks"),
    Day(date: "2026-11-28", place: "Bucharest", count: 4, subjects: ["food", "cake", "coffee"], collection: "Kitchen"),
    Day(date: "2026-11-15", place: "Brașov", count: 6, subjects: ["castle", "mountain", "forest"], collection: "Brașov weekend"),
    Day(date: "2026-11-14", place: "Brașov", count: 5, subjects: ["city", "street", "monument"], collection: "Brașov weekend"),
    Day(date: "2026-11-07", place: "Cluj-Napoca", count: 4, subjects: ["city", "people", "music"], collection: nil),
    Day(date: "2026-11-01", place: "Sinaia", count: 4, subjects: ["forest", "tree", "mountain"], collection: nil),
    Day(date: "2026-10-25", place: "Constanța", count: 6, subjects: ["beach", "water", "sunset"], collection: "Sea trip"),
    Day(date: "2026-10-24", place: "Constanța", count: 6, subjects: ["beach", "boat", "sky"], collection: "Sea trip"),
    Day(date: "2026-10-18", place: "Bucharest", count: 4, subjects: ["child", "flower", "park"], collection: nil),
    Day(date: "2026-10-10", place: "Bucharest", count: 5, subjects: ["animal", "bird", "park"], collection: "Zoo"),
    Day(date: "2026-10-04", place: "Bucharest", count: 4, subjects: ["dog", "park", "grass"], collection: nil),
    Day(date: "2026-10-03", place: nil, count: 3, subjects: ["sky", "cloudy"], collection: nil),
]

struct Lens {
    var name: String
    var focal: [Double]
    var apertures: [Double]
}

let lenses = [
    Lens(name: "LUMIX S 20-60mm F3.5-5.6", focal: [24, 35, 42, 60], apertures: [4, 5.6, 8]),
    Lens(name: "LUMIX S 50mm F1.8", focal: [50], apertures: [1.8, 2.8]),
    Lens(name: "LUMIX S 85mm F1.8", focal: [85], apertures: [1.8, 2]),
    Lens(name: "Sigma 28-70mm F2.8 DG DN", focal: [28, 35, 50, 70], apertures: [2.8, 4]),
]

// MARK: - Images

func cgImage(_ data: Data) throws -> CGImage {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
    else { throw SeedError(description: "cannot decode a thumbnail") }
    return image
}

/// A crop of `base` with the aspect ratio `aspect`, scaled so its long edge is `longEdge`.
func variant(of base: CGImage, aspect: Double, zoom: Double, x: Double, y: Double, flip: Bool, longEdge: Int) throws -> CGImage {
    let baseWidth = Double(base.width)
    let baseHeight = Double(base.height)
    var cropWidth = baseWidth * zoom
    var cropHeight = cropWidth / aspect
    if cropHeight > baseHeight * zoom {
        cropHeight = baseHeight * zoom
        cropWidth = cropHeight * aspect
    }
    let rect = CGRect(
        x: (baseWidth - cropWidth) * x, y: (baseHeight - cropHeight) * y,
        width: cropWidth, height: cropHeight
    ).integral
    guard let crop = base.cropping(to: rect) else { throw SeedError(description: "crop failed") }
    let width = aspect >= 1 ? longEdge : max(1, Int(Double(longEdge) * aspect))
    let height = aspect >= 1 ? max(1, Int(Double(longEdge) / aspect)) : longEdge
    guard let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { throw SeedError(description: "context failed") }
    context.interpolationQuality = .high
    if flip {
        context.translateBy(x: CGFloat(width), y: 0)
        context.scaleBy(x: -1, y: 1)
    }
    context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let image = context.makeImage() else { throw SeedError(description: "render failed") }
    return image
}

func writeJPEG(_ image: CGImage, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
    else { throw SeedError(description: "cannot write \(url.path)") }
    CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
    guard CGImageDestinationFinalize(destination) else { throw SeedError(description: "cannot write \(url.path)") }
}

// MARK: - Values

func sha256(_ text: String) -> String {
    SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
}

/// 26 lowercase Crockford base32 characters from the first 16 bytes of a hex hash.
func remoteID(_ hash: String) -> String {
    let alphabet = Array("0123456789abcdefghjkmnpqrstvwxyz")
    var bytes: [UInt8] = []
    var index = hash.startIndex
    while bytes.count < 16, index < hash.endIndex {
        let next = hash.index(index, offsetBy: 2)
        bytes.append(UInt8(hash[index..<next], radix: 16) ?? 0)
        index = next
    }
    var bits = 0
    var value = 0
    var result = ""
    for byte in bytes {
        value = (value << 8) | Int(byte)
        bits += 8
        while bits >= 5 {
            result.append(alphabet[(value >> (bits - 5)) & 31])
            bits -= 5
        }
    }
    if bits > 0 { result.append(alphabet[(value << (5 - bits)) & 31]) }
    return String(result.prefix(26))
}

// MARK: - Main

let arguments = CommandLine.arguments
guard arguments.count == 3 else {
    print("usage: SeedDevLibrary <output-folder> <fixtures-folder>")
    exit(2)
}
let output = URL(filePath: arguments[1], directoryHint: .isDirectory)
let fixtures = URL(filePath: arguments[2], directoryHint: .isDirectory)
let catalogURL = output.appending(path: "catalog.sqlite")
let thumbs = output.appending(path: "thumbs", directoryHint: .isDirectory)

let fileManager = FileManager.default
for suffix in ["", "-wal", "-shm"] {
    try? fileManager.removeItem(at: URL(filePath: catalogURL.path + suffix))
}
try? fileManager.removeItem(at: thumbs)
try fileManager.createDirectory(at: thumbs, withIntermediateDirectories: true)

print("Making base images with Thumbnailer…")
let rawBase = try cgImage(try await Thumbnailer.thumbnails(
    for: fixtures.appending(path: "P1055415.RW2"), kind: .photo, tiers: [.preview])[.preview]!)
let videoBases = [
    try cgImage(try await Thumbnailer.thumbnails(
        for: fixtures.appending(path: "clip_hevc.mov"), kind: .video, tiers: [.preview])[.preview]!),
    try cgImage(try await Thumbnailer.thumbnails(
        for: fixtures.appending(path: "clip_h264.mp4"), kind: .video, tiers: [.preview])[.preview]!),
]

let catalog = try Catalog(path: catalogURL)
var random = SeededRandom(seed: 20261220)
let dayFormatter = DateFormatter()
dayFormatter.locale = Locale(identifier: "en_US_POSIX")
dayFormatter.dateFormat = "yyyy-MM-dd HH:mm ZZZZZ"
// Romania: summer time (UTC+3) ends on 25 October 2026.
func offset(for day: String) -> Int { day < "2026-10-25" ? 10800 : 7200 }

var inserted: [(asset: Asset, day: Day)] = []
var number = 1
for day in days {
    var minutes = 9 * 60 + random.int(0...90)
    for index in 0..<day.count {
        let offsetSeconds = offset(for: day.date)
        let sign = offsetSeconds >= 0 ? "+" : "-"
        let zone = String(format: "%@%02d:%02d", sign, abs(offsetSeconds) / 3600, (abs(offsetSeconds) % 3600) / 60)
        let time = String(format: "%02d:%02d", minutes / 60, minutes % 60)
        guard let captureDate = dayFormatter.date(from: "\(day.date) \(time) \(zone)") else {
            throw SeedError(description: "bad date \(day.date) \(time)")
        }
        minutes += random.int(12...75)

        let isVideo = number % 7 == 0
        let lens = random.pick(lenses)
        let hash = sha256("roll-dev-asset-\(number)")
        let shape = random.next()
        let (width, height): (Int, Int) = isVideo
            ? (3840, 2160)
            : shape < 0.68 ? (6000, 4000) : shape < 0.9 ? (4000, 6000) : shape < 0.96 ? (4000, 5000) : (6000, 3375)
        let stem = String(format: "P105%04d", number)
        let monthPath = String(day.date.prefix(7)).replacingOccurrences(of: "-", with: "/")
        let onMac = day.date >= "2026-11-14" || index % 2 == 0 && day.date >= "2026-11-01"
        let name = stem + (isVideo ? ".MP4" : ".RW2")
        var subjects = [day.subjects[index % day.subjects.count]]
        let second = random.pick(day.subjects)
        if second != subjects[0] { subjects.append(second) }
        var collections = day.collection.map { [$0] } ?? []
        if number % 9 == 4 { collections.append("Best of 2026") }

        let asset = Asset(
            contentHash: hash,
            originalName: name,
            kind: isVideo ? .video : .photo,
            captureDate: captureDate,
            timeZoneOffsetSeconds: offsetSeconds,
            byteSize: isVideo ? Int64(random.int(120...900)) * 1_048_576 : Int64(random.int(37_000...48_000)) * 1024,
            pixelWidth: width,
            pixelHeight: height,
            durationSeconds: isVideo ? Double(random.int(6...140)) : nil,
            cameraModel: "DC-S5M2X",
            cameraSerial: "XS2P0012345",
            lensModel: lens.name,
            focalLength: random.pick(lens.focal),
            aperture: random.pick(lens.apertures),
            shutterSeconds: isVideo ? 1.0 / 100 : random.pick([1.0 / 2000, 1.0 / 500, 1.0 / 250, 1.0 / 125, 1.0 / 60, 1.0 / 15]),
            iso: random.pick([100, 200, 400, 800, 1600, 3200]),
            place: day.place,
            remoteID: remoteID(hash),
            localPath: onMac ? NSString(string: "~/Pictures/Roll Library/\(monthPath)/\(name)").expandingTildeInPath : nil,
            localVerified: onMac,
            importedAt: captureDate.addingTimeInterval(86_400))
        let stored = try catalog.insertAsset(
            asset,
            subjects: subjects.enumerated().map { ($0.element, 0.9 - Double($0.offset) * 0.2) },
            collections: collections)
        inserted.append((stored, day))

        // Thumbnails at every tier, from a crop of a fixture.
        let base = isVideo ? videoBases[number % 2] : (number % 5 == 3 ? videoBases[number % 2] : rawBase)
        let aspect = Double(width) / Double(height)
        let zoom = 0.45 + random.next() * 0.55
        let (x, y, flip) = (random.next(), random.next(), random.next() < 0.5)
        let folder = thumbs.appending(path: String(hash.prefix(2)), directoryHint: .isDirectory)
        for tier in ThumbTier.allCases {
            let image = try variant(of: base, aspect: aspect, zoom: zoom, x: x, y: y, flip: flip, longEdge: tier.rawValue)
            try writeJPEG(image, to: folder.appending(path: "\(hash)-\(tier.rawValue).jpg"))
        }
        number += 1
    }
}

// Upload jobs: everything is verified on both destinations except the newest day, whose
// cold copies are still pending and whose last two files are still uploading.
let newestDay = days[0].date
for (asset, day) in inserted {
    guard let id = asset.id else { continue }
    let month = String(day.date.prefix(7)).replacingOccurrences(of: "-", with: "/")
    for destination in ["hot", "cold"] {
        for role in [ObjectRole.original, .sidecar] {
            let suffix = role == .original ? ".age" : ".json.age"
            var job = try catalog.enqueue(UploadJob(
                assetID: id, role: role, destinationID: destination,
                remoteKey: "\(month)/\(asset.remoteID)\(suffix)",
                localFile: "staging/\(asset.remoteID)\(suffix)",
                byteCount: role == .original ? asset.byteSize : 2048,
                sha256Hex: asset.contentHash, crc64: 0))
            let isNewest = day.date == newestDay
            let lastTwo = inserted.filter { $0.day.date == newestDay }.suffix(2).contains { $0.asset.id == id }
            if !isNewest || (destination == "hot" && !lastTwo) {
                job.status = .verified
            } else {
                job.status = destination == "hot" ? .uploading : .pending
            }
            job.updatedAt = asset.importedAt.addingTimeInterval(3600)
            try catalog.update(job)
        }
    }
}

// People: two named and one unnamed. `Catalog` has no public insert for people yet (face
// recognition is a later milestone), so the rows go in with SQL, and `renamePerson`
// rebuilds the search index for their assets.
@MainActor
func assets(on day: String, _ indexes: [Int]) -> [Int64] {
    let ids = inserted.filter { $0.day.date == day }.compactMap(\.asset.id)
    return indexes.compactMap { ids.indices.contains($0) ? ids[$0] : nil }
}
let people: [(String?, [Int64])] = [
    ("Ines", assets(on: "2026-12-19", [0, 2, 5, 6]) + assets(on: "2026-10-18", [0, 1]) + assets(on: "2026-11-07", [1])),
    ("Theo", assets(on: "2026-12-19", [2, 3]) + assets(on: "2026-10-18", [1, 2, 3])),
    (nil, assets(on: "2026-12-18", [1]) + assets(on: "2026-11-07", [1, 3])),
]
for (name, assetIDs) in people {
    let personID = try catalog.database.write { db -> Int64 in
        try db.execute(sql: "INSERT INTO person (name, createdAt) VALUES (?, ?)", arguments: [name, Date()])
        let personID = db.lastInsertedRowID
        for assetID in assetIDs {
            try db.execute(
                sql: "INSERT OR IGNORE INTO assetPerson (assetID, personID) VALUES (?, ?)",
                arguments: [assetID, personID])
        }
        return personID
    }
    try catalog.renamePerson(id: personID, name: name ?? "")
}

try catalog.database.writeWithoutTransaction { db in
    _ = try db.checkpoint(.truncate)
}

let videos = inserted.filter { $0.asset.kind == .video }.count
print("Catalog: \(catalogURL.path)")
print("Thumbnails: \(thumbs.path)")
print("\(inserted.count) assets (\(inserted.count - videos) photos, \(videos) videos), "
    + "\(try catalog.collections().count) collections, \(try catalog.people().count) people")
