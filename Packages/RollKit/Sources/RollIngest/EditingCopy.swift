import Compression
import CoreImage
import CryptoKit
import Foundation
import ImageIO
import Metal
import RollCore

public enum EditingCopyError: Error, Sendable, Equatable {
    /// This photo cannot have an editing copy; its original has to stay. The text is for the log.
    case cannotMake(String)
    /// The copy does not look like the original (difference of the finished pictures, 0 to 1), so it must not stand in for
    /// it.
    case notFaithful(difference: Double)
    /// The file is cut, changed, or no editing copy.
    case damaged(path: String)
    /// A newer app made the file.
    case newerVersion(Int)
}

/// The small file that stays on the Mac when a photo's original leaves it. The edit panel opens it at once and renders
/// every recipe from it (`EditRenderSource(editingCopy:)`), close to what the original gives.
///
/// - A RAW photo is stored as its scene light: before the decoder's tone curve, 2560 px, log-encoded, 10-bit HEIC. With
///   it goes what the decoder would do next (`SceneLook`), measured on this photo.
/// - JPEG, HEIC and other pictures are stored as they look: 2560 px, 10-bit HEIC, Rec. 2020 primaries.
///
/// HDR pictures (HLG, PQ, light above white in a float file) and RAW photos with a tone map that differs from place to
/// place (iPhone ProRAW) cannot have a copy. A photo with a gain map can: the app shows and edits its normal-range
/// picture, and the copy has the same one.
///
/// The file is a normal HEIC with one extra box at its end (`EditingCopyFile`): the measurements, whose photo it is, and
/// a checksum over everything. Nothing else of the original goes into it: no place, no camera, no serial number.
public enum EditingCopy {
    /// The format this app writes. It reads this one and every older one.
    public static let version = 1
    /// The long edge of the stored picture; a smaller photo keeps its own size.
    public static let longEdge = 2560
    /// What a copy should take at most. A photo with very much texture or grain is stored with less quality until it
    /// fits; at the lowest quality it is kept as it is, because a larger copy is still far smaller than its original.
    /// The encoder has few real steps; these are the ones that change the size.
    static let byteLimit = 2_500_000
    static let qualities = [0.9, 0.88, 0.85, 0.7, 0.6, 0.4]

    /// Makes the copy of `original` at `url`. `contentHash` is the one the catalog has (SHA-256, lowercase hex). When the
    /// file has another one, this throws `OriginalDamagedError`: no copy is ever made of a damaged original.
    ///
    /// The file gets its name only when it is complete, was read back and looks like the original. A cancelled task and
    /// every error leave nothing behind, and an older file at `url` as it was. The photo needs memory for its file and
    /// one decode; make one copy at a time.
    public static func write(from original: URL, contentHash: String, to url: URL) throws {
        try write(from: original, contentHash: contentHash, to: url, changing: { $0 })
    }

    /// `changing` stands between the picture and the file (the tests spoil a copy there).
    static func write(
        from original: URL, contentHash: String, to url: URL, changing: (CIImage) -> CIImage
    ) throws {
        try Task.checkCancellation()
        let bytes = try Original.bytes(of: original, contentHash: contentHash)
        try write(bytes, of: original, contentHash: contentHash, to: url, changing: changing)
    }

    /// Everything comes from `bytes`, which have this hash: the copy, and what it is compared with. `original` only names
    /// them; nothing opens the file again.
    static func write(
        _ bytes: Data, of original: URL, contentHash: String, to url: URL, changing: (CIImage) -> CIImage
    ) throws {
        try Task.checkCancellation()
        // The measurements render one decode many times: only they keep it in memory between renders.
        let keeping = makeContext(keepsDecode: true), plain = makeContext(keepsDecode: false)
        let (picture, info, originalTones) = try autoreleasepool {
            defer { keeping.clearCaches() }
            let source = try EditRenderSource(data: bytes, url: original)
            let originalTones = try tones(of: source, context: keeping)
            let (picture, info) = if let raw = source.cleanDecoder() {
                try scene(raw, contentHash: contentHash, context: keeping)
            } else {
                try finished(source, contentHash: contentHash, context: plain)
            }
            return (picture, info, originalTones)
        }
        for quality in qualities {
            try Task.checkCancellation()
            let file = try autoreleasepool {
                try EditingCopyFile.data(heic: encode(changing(picture), quality: quality, context: plain), info: info)
            }
            guard file.count <= byteLimit || quality == qualities.last else { continue }
            // Not even the lowest quality gives a file that a reader takes.
            guard file.count <= EditingCopyFile.byteLimit
            else { throw EditingCopyError.cannotMake("The copy is too large.") }
            try place(file, at: url) { partial in
                try compare(EditRenderSource(editingCopy: partial), with: originalTones, context: plain)
            }
            return
        }
    }

    /// True when the file is a whole, readable editing copy of the photo with this content hash.
    ///
    /// False is no proof of damage. It can also mean that the task was cancelled, or that the file cannot be read right
    /// now (its disk is away or busy). Nobody may delete a file because of it.
    public static func check(_ url: URL, contentHash: String) -> Bool {
        autoreleasepool {
            guard let file = try? EditingCopyFile(url: url), file.info.contentHash == contentHash,
                  let picture = file.picture()
            else { return false }
            // A small render needs every tile decoded. Core Image leaves what it cannot decode transparent.
            let side = 64
            var pixels = [UInt8](repeating: 0, count: side * side * 4)
            let small = picture.transformed(by: CGAffineTransform(
                scaleX: Double(side) / picture.extent.width, y: Double(side) / picture.extent.height))
            Thumbnailer.renderContext.render(
                small, toBitmap: &pixels, rowBytes: side * 4, bounds: CGRect(x: 0, y: 0, width: side, height: side),
                format: .RGBA8, colorSpace: nil)
            // The outermost pixels can be half empty after the scaling.
            return (1..<(side - 1)).allSatisfy { y in
                (1..<(side - 1)).allSatisfy { x in pixels[(y * side + x) * 4 + 3] == 255 }
            }
        }
    }

    // MARK: Pictures

    /// The scene light of a RAW photo as codes, and what the decoder does with it.
    private static func scene(
        _ raw: CIRAWFilter, contentHash: String, context: CIContext
    ) throws -> (CIImage, EditingCopyFile.Info) {
        // It works after the light that the copy stores, and one tone curve cannot stand for it.
        guard !raw.isLocalToneMapSupported || raw.localToneMapAmount == 0
        else { throw EditingCopyError.cannotMake("The tones differ from place to place.") }
        // The colour table ends at white.
        guard raw.extendedDynamicRangeAmount == 0
        else { throw EditingCopyError.cannotMake("The decoder gives light above white.") }
        let reader = try SceneReader(raw: raw, context: context)
        let tone = try reader.tone()
        let whiteBalance = try reader.whiteBalance()
        try Task.checkCancellation()
        let look = SceneLook(coding: SceneCoding(), tone: tone, whiteBalance: whiteBalance)
        let light = try reader.light(maxPixel: longEdge)
        let codes = look.coding.encode(light)
        guard let picture = codes.matchedToWorkingSpace(from: SceneSpace.stored)
        else { throw EditingCopyError.cannotMake("The scene light cannot be stored.") }
        let size = picture.extent.integral.size
        return (picture, EditingCopyFile.Info(
            version: version, contentHash: contentHash, originalWidth: Double(reader.size.width),
            originalHeight: Double(reader.size.height), width: Int(size.width), height: Int(size.height),
            asShotTemperature: reader.temperature, asShotTint: reader.tint,
            lensCorrection: raw.isLensCorrectionSupported && raw.isLensCorrectionEnabled, look: look))
    }

    /// A JPEG, HEIC or other finished picture, reduced.
    private static func finished(
        _ source: EditRenderSource, contentHash: String, context: CIContext
    ) throws -> (CIImage, EditingCopyFile.Info) {
        let picture = source.image(recipe: EditRecipe(), maxPixel: longEdge)
        guard !picture.extent.isEmpty, !picture.extent.isInfinite, picture.extent == picture.extent.integral
        else { throw EditingCopyError.cannotMake("The picture has no size.") }
        guard isOpaque(picture, context: context)
        else { throw EditingCopyError.cannotMake("The picture is partly transparent.") }
        guard !hasLightAboveWhite(source.image(recipe: EditRecipe(), maxPixel: nil), context: context)
        else { throw EditingCopyError.cannotMake("The picture has light above white.") }
        return (picture, EditingCopyFile.Info(
            version: version, contentHash: contentHash, originalWidth: Double(source.size.width),
            originalHeight: Double(source.size.height), width: Int(picture.extent.width), height: Int(picture.extent.height),
            asShotTemperature: source.asShotTemperature ?? EditRenderSource.neutralTemperature,
            asShotTint: source.asShotTint ?? 0, lensCorrection: false, look: nil))
    }

    /// The stored picture has no transparency.
    private static func isOpaque(_ image: CIImage, context: CIContext) -> Bool {
        guard let least = pixel("CIAreaMinimumAlpha", of: image, context: context) else { return false }
        return least[3] > 0.999
    }

    /// HDR: the stored picture ends at white, and an edit would show what is missing above it.
    ///
    /// Core Image knows the headroom of nearly every file: 1 for a normal one (also for the picture of a gain map photo),
    /// more for HLG and PQ, 0 for "unknown" (float files). Only for the unknown ones the values decide. They cannot decide
    /// for all: the decoder gives strong colours of a normal JPEG as up to 1.4.
    private static func hasLightAboveWhite(_ image: CIImage, context: CIContext) -> Bool {
        if image.contentHeadroom >= 1 { return image.contentHeadroom > 1 }
        guard let most = pixel("CIAreaMaximum", of: image, context: context) else { return true }
        // Not "above", so that a value that is no number counts too.
        return !most.prefix(3).allSatisfy { $0 <= 1.1 }
    }

    /// The one pixel that a filter makes of a whole picture, in Rec. 2020 light.
    private static func pixel(_ filter: String, of image: CIImage, context: CIContext) -> [Float]? {
        let filter = CIFilter(name: filter, parameters: [
            kCIInputImageKey: image, kCIInputExtentKey: CIVector(cgRect: image.extent),
        ])
        guard let result = filter?.outputImage else { return nil }
        var pixel = [Float](repeating: 0, count: 4)
        context.render(
            result, toBitmap: &pixel, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf,
            colorSpace: SceneSpace.linear)
        return pixel
    }

    private static func encode(_ picture: CIImage, quality: Double, context: CIContext) throws -> Data {
        try autoreleasepool {
            // Said to be opaque, or the file gets an alpha picture too: bigger, and thirty times slower to open. And
            // without the properties, or the place, the camera and the turn of the original go into the file.
            try context.heif10Representation(
                of: picture.settingAlphaOne(in: picture.extent).settingProperties([:]), colorSpace: SceneSpace.stored,
                options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality])
        }
    }

    private static func makeContext(keepsDecode: Bool) -> CIContext {
        guard let device = MTLCreateSystemDefaultDevice() else { return CIContext() }
        return CIContext(mtlDevice: device, options: [.cacheIntermediates: keepsDecode])
    }

    // MARK: The comparison

    /// One look at both files. Two numbers must stay under their limits, 0 to 1 in sRGB: the mean over the whole photo, and
    /// the difference that 98 of 100 places keep, so a face with other tones counts as much as a whole photo with them.
    ///
    /// Good copies of the photos measured (RW2, JPEG, HEIC, a DNG full of hard edges) reach about half of the mean limit
    /// and two thirds of the other one. A place with hard edges differs most: every way to make a picture smaller draws them
    /// in its own way.
    struct Trial {
        var exposure = 0.0
        /// Added to the recorded temperature.
        var kelvin = 0.0
        var placeLimit: Double
        static let meanLimit = 0.01
    }

    /// Light above white and light in the shadows that the copy lost show only when the exposure brings them back.
    static let trials = [
        Trial(placeLimit: 0.05),
        Trial(exposure: 0.7, kelvin: 500, placeLimit: 0.06),
        Trial(exposure: 2, placeLimit: 0.1),
        Trial(exposure: -2, placeLimit: 0.04),
    ]

    /// The finished copy has to look like the original in every trial, or the original has to stay.
    static func compare(_ copy: EditRenderSource, with original: [[SIMD3<Double>]], context: CIContext) throws {
        for (trial, (ours, theirs)) in zip(trials, zip(try tones(of: copy, context: context), original)) {
            guard ours.count == theirs.count, !ours.isEmpty else { throw EditingCopyError.notFaithful(difference: 1) }
            let differences = zip(ours, theirs).map { a, b in
                let d = a - b
                return SIMD3(abs(d.x), abs(d.y), abs(d.z))
            }
            let mean = differences.reduce(SIMD3(), +).sum() / Double(3 * differences.count)
            guard mean <= Trial.meanLimit else { throw EditingCopyError.notFaithful(difference: mean) }
            let place = differences.map { $0.max() }.sorted()[(differences.count * 98 / 100)]
            guard place <= trial.placeLimit else { throw EditingCopyError.notFaithful(difference: place) }
        }
    }

    /// The tones of every place of a photo, for each trial.
    static func tones(of source: EditRenderSource, context: CIContext) throws -> [[SIMD3<Double>]] {
        try trials.map { trial in
            try Task.checkCancellation()
            var recipe = EditRecipe()
            recipe.light.exposure = trial.exposure
            if trial.kelvin != 0 {
                recipe.color.temperature = (source.asShotTemperature ?? EditRenderSource.neutralTemperature) + trial.kelvin
            }
            return autoreleasepool { places(source.image(recipe: recipe, maxPixel: 1024), context: context) }
        }
    }

    /// The means of 32 x 32 pixels, about 700 for a photo. Single pixels of fine texture (grass) differ with every way to
    /// make a picture smaller; the tones and colours of a place do not.
    private static func places(_ image: CIImage, context: CIContext) -> [SIMD3<Double>] {
        let extent = image.extent.integral, side = 32
        guard !extent.isEmpty, !extent.isInfinite else { return [] }
        let width = Int(extent.width), height = Int(extent.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        context.render(
            image, toBitmap: &pixels, rowBytes: width * 4, bounds: extent, format: .RGBA8,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        var result: [SIMD3<Double>] = []
        pixels.withUnsafeBufferPointer { pixels in
            for top in stride(from: 0, to: height, by: side) {
                for left in stride(from: 0, to: width, by: side) {
                    let rows = min(side, height - top), columns = min(side, width - left)
                    var red = 0, green = 0, blue = 0
                    for y in top..<(top + rows) {
                        var index = (y * width + left) * 4
                        let end = index + columns * 4
                        while index < end {
                            red += Int(pixels[index])
                            green += Int(pixels[index + 1])
                            blue += Int(pixels[index + 2])
                            index += 4
                        }
                    }
                    result.append(SIMD3(Double(red), Double(green), Double(blue)) / Double(255 * rows * columns))
                }
            }
        }
        return result
    }

    // MARK: The file

    /// Writes `data` under a partial name, flushes it, asks `verify` to look at it, and only then gives it its name.
    private static func place(_ data: Data, at url: URL, verify: (URL) throws -> Void) throws {
        let partial = try PartialFile(for: url)
        do {
            try Task.checkCancellation()
            try data.write(to: partial.url, options: .withoutOverwriting)
            try partial.flush()
            try verify(partial.url)
            try partial.publish()
        } catch {
            partial.remove()
            throw error
        }
    }
}

/// The bytes of an editing copy: a HEIC, then a `FileSeal` whose payload is `Info` as JSON, deflated (RFC 1951).
struct EditingCopyFile {
    struct Info: Codable, Equatable, Sendable {
        var version: Int
        /// The original this copy belongs to.
        var contentHash: String
        /// The size of the original, upright.
        var originalWidth: Double
        var originalHeight: Double
        /// The size of the stored picture.
        var width: Int
        var height: Int
        var asShotTemperature: Double
        var asShotTint: Double
        /// The lens profile is part of the stored picture.
        var lensCorrection: Bool
        /// How the scene light becomes the finished picture; nil when the picture is stored finished.
        var look: SceneLook?
    }

    static let seal = FileSeal(identifier: Array("Album edit copy\0".utf8))
    /// No copy is larger, and none is written larger. A reader looks at the size before it takes a file into memory.
    static let byteLimit = 20_000_000
    /// The same for the unpacked `Info`; it has about 210 KB.
    static let infoLimit = 2_000_000

    /// The whole file. As an image it is the HEIC.
    let data: Data
    let info: Info

    init(url: URL) throws {
        guard let data = Self.bytes(of: url), let info = try Self.info(in: data)
        else { throw EditingCopyError.damaged(path: url.path) }
        self.data = data
        self.info = info
    }

    /// The stored picture; nil when it is not the one `info` tells of. Codes of scene light are numbers, not colours:
    /// nothing converts them.
    func picture() -> CIImage? {
        let image = CIImage(data: data, options: info.look == nil ? [:] : [.colorSpace: NSNull()])
        guard let image, image.extent == CGRect(x: 0, y: 0, width: info.width, height: info.height) else { return nil }
        return image
    }

    static func data(heic: Data, info: Info) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let json = try encoder.encode(info)
        guard json.count <= infoLimit else { throw EditingCopyError.cannotMake("The measurements are too large.") }
        var hash = SHA256()
        hash.update(data: heic)
        return heic + seal.box(try (json as NSData).compressed(using: .zlib) as Data, after: hash)
    }

    private static func bytes(of url: URL) -> Data? {
        guard let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let size = try? file.seekToEnd(), size <= byteLimit, (try? file.seek(toOffset: 0)) != nil else { return nil }
        return try? file.readToEnd()
    }

    /// Nil when the bytes are no whole editing copy.
    private static func info(in data: Data) throws -> Info? {
        guard let packed = try seal.payload(length: data.count, read: { data[$0] }), let json = unpacked(packed)
        else { return nil }
        struct Header: Decodable { var version: Int }
        let decoder = JSONDecoder()
        guard let header = try? decoder.decode(Header.self, from: json) else { return nil }
        guard header.version <= EditingCopy.version else { throw EditingCopyError.newerVersion(header.version) }
        guard let info = try? decoder.decode(Info.self, from: json), info.width > 0, info.height > 0,
              info.originalWidth > 0, info.originalHeight > 0, info.look?.isComplete != false
        else { return nil }
        return info
    }

    /// Never more than `infoLimit`: a few packed bytes can claim to be gigabytes.
    static func unpacked(_ packed: Data) -> Data? {
        guard !packed.isEmpty else { return nil }
        var json = Data(count: infoLimit + 1)
        let count = json.withUnsafeMutableBytes { json in
            packed.withUnsafeBytes { packed in
                compression_decode_buffer(
                    json.bindMemory(to: UInt8.self).baseAddress!, json.count,
                    packed.bindMemory(to: UInt8.self).baseAddress!, packed.count, nil, COMPRESSION_ZLIB)
            }
        }
        return (1...infoLimit).contains(count) ? json.prefix(count) : nil
    }
}
