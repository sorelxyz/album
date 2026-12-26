import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

@testable import RollShare

/// Writes the shares that the browser tests open, with the real encryption. Runs only when `ROLL_SHARE_WEB` names a
/// folder that does not exist yet; `web-tests/support/shares.mjs` does that.
///
/// The folder is the bucket, `s/<share id>/…`, without the files of the page: the test store serves those from the
/// sources, with the content types in `types.json`. `shares.json` has the links and, for the comparison of the
/// downloads, the SHA-256 of the files before the encryption.
final class ShareWebFixtureTests: ShareTestCase {
    private struct Share: Encodable {
        var path, fragment: String
        var password: String?
        var title: String
        var items: [ShareManifest.Item]
        /// file id → SHA-256
        var plain: [String: String]
    }

    private var bucket: URL!
    private let start = Date(timeIntervalSince1970: 1_797_661_802)
    private static let fixtures = testDirectory.deletingLastPathComponent().appendingPathComponent("Fixtures")

    func testWriteTheSharesForTheBrowserTests() throws {
        guard let path = ProcessInfo.processInfo.environment["ROLL_SHARE_WEB"] else {
            throw XCTSkip("Only for the browser tests")
        }
        bucket = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: bucket, withIntermediateDirectories: false)

        let pictures = try (0..<24).map { try Picture(seed: UInt64($0 + 1)) }
        var shares: [String: Share] = [:]
        shares["album"] = try share("Winter in Bucharest", password: nil, allowsRAW: true) { writer in
            for picture in pictures.prefix(4) { try writer.add(picture) }
            try writer.addRAW(Self.fixtures.appendingPathComponent("P1055415.RW2"))
            try writer.addVideo(Self.fixtures.appendingPathComponent("clip_h264.mp4"), poster: pictures[5])
            for picture in pictures.dropFirst(6) { try writer.add(picture) }
        }
        shares["password"] = try share("Only for the family", password: "Cafe\u{301}-tobi-lise", allowsRAW: true) { writer in
            for picture in pictures.prefix(5) { try writer.add(picture) }
        }
        shares["noRAW"] = try share("<img src=x onerror=alert(1)> \u{201C}Zăpadă\u{201D}", password: nil, allowsRAW: false) { writer in
            try writer.addRAW(Self.fixtures.appendingPathComponent("P1055415.RW2"))
            for picture in pictures.prefix(3) { try writer.add(picture) }
        }
        shares["many"] = try share("A year outside", password: nil, allowsRAW: false) { writer in
            for index in 0..<300 { try writer.add(pictures[index * 7 % pictures.count], onlyPreview: true) }
        }
        shares["empty"] = try share("Nothing", password: nil, allowsRAW: true) { _ in }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        try encoder.encode(shares).write(to: bucket.appendingPathComponent("shares.json"))
        let page = Dictionary(uniqueKeysWithValues: SharePage.files.map { ($0.name, $0.contentType) })
        try encoder.encode(page).write(to: bucket.appendingPathComponent("types.json"))
    }

    private func share(_ title: String, password: String?, allowsRAW: Bool, _ fill: (Writer) throws -> Void) throws -> Share {
        let secret = try ShareSecret.make(password: password)
        let folder = ShareLink.folder(ShareLink.newShareID())
        let url = bucket.appendingPathComponent(folder)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("files"), withIntermediateDirectories: true)
        let writer = Writer(folder: url, temporary: directory, secret: secret, start: start)
        try fill(writer)

        try ShareOpenFile(secret: secret).data().write(to: url.appendingPathComponent(ShareFiles.openFile))
        let list = ShareManifest(
            title: title, createdAt: start, updatedAt: start, allowsRAW: allowsRAW, items: writer.items)
        try list.stored(secret: secret).write(to: url.appendingPathComponent(ShareFiles.list))
        return Share(
            path: folder + "index.html", fragment: secret.fragment, password: password, title: title, items: list.items,
            plain: writer.plain)
    }

    private final class Writer {
        let folder: URL
        let temporary: URL
        let secret: ShareSecret
        let start: Date
        var items: [ShareManifest.Item] = []
        var plain: [String: String] = [:]

        init(folder: URL, temporary: URL, secret: ShareSecret, start: Date) {
            self.folder = folder
            self.temporary = temporary
            self.secret = secret
            self.start = start
        }

        private var date: ShareDate {
            ShareDate(start.addingTimeInterval(Double(items.count) * 27_400), offsetSeconds: 7200)
        }

        private func store(_ data: Data) throws -> String {
            let id = ShareFiles.newFileID()
            let file = temporary.appendingPathComponent(id)
            try data.write(to: file)
            try ShareCipher.encrypt(file: file, to: folder.appendingPathComponent(ShareFiles.path(id)), fileID: id, secret: secret)
            try FileManager.default.removeItem(at: file)
            plain[id] = sha256Hex(data)
            return id
        }

        func add(_ picture: Picture, onlyPreview: Bool = false) throws {
            let jpg = onlyPreview ? nil : picture.jpeg
            items.append(
                ShareManifest.Item(
                    kind: .photo, name: "P10\(55_400 + items.count).jpg", width: picture.width, height: picture.height,
                    date: date, preview: try store(picture.preview), jpg: try jpg.map(store),
                    posterSize: picture.previewSize,
                    bytes: .init(preview: Int64(picture.preview.count), jpg: jpg.map { Int64($0.count) })))
        }

        func addRAW(_ url: URL) throws {
            let raw = try Data(contentsOf: url)
            let picture = try Picture(raw: url)
            items.append(
                ShareManifest.Item(
                    kind: .photo, name: "P1055415.JPG", width: picture.width, height: picture.height, date: date,
                    preview: try store(picture.preview), jpg: try store(picture.jpeg), raw: try store(raw),
                    rawName: "P1055415.RW2", posterSize: picture.previewSize,
                    bytes: .init(preview: Int64(picture.preview.count), jpg: Int64(picture.jpeg.count), raw: Int64(raw.count))))
        }

        func addVideo(_ url: URL, poster: Picture) throws {
            let video = try Data(contentsOf: url)
            items.append(
                ShareManifest.Item(
                    kind: .video, name: "P1055420.mp4", width: 1920, height: 1080, date: date,
                    preview: try store(poster.preview), video: try store(video), posterSize: poster.previewSize,
                    bytes: .init(preview: Int64(poster.preview.count), video: Int64(video.count))))
        }
    }
}

/// A picture for the browser tests: a painted landscape, or a RAW file of the fixtures.
private struct Picture {
    let width: Int
    let height: Int
    let jpeg: Data
    let preview: Data
    let previewSize: ShareManifest.Size

    init(raw url: URL) throws {
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 6000,
        ]
        try self.init(XCTUnwrap(CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)))
    }

    /// Painted hills under a sky, always the same for one seed. Seed 6 is 16:9, for the video.
    init(seed: UInt64) throws {
        let shapes: [(Int, Int)] = [(3000, 2000), (2000, 3000), (3000, 2000), (3000, 2250), (2000, 2500), (3000, 1688), (3000, 2000)]
        let (width, height) = shapes[Int((seed - 1) % UInt64(shapes.count))]
        try self.init(XCTUnwrap(paintLandscape(width: width, height: height, seed: seed)))
    }

    private init(_ image: CGImage) throws {
        width = image.width
        height = image.height
        jpeg = try Self.encode(image, longest: nil, quality: 0.9)
        preview = try Self.encode(image, longest: 2048, quality: 0.8)
        let scale = min(1, 2048 / Double(max(width, height)))
        previewSize = .init(width: Int((Double(width) * scale).rounded()), height: Int((Double(height) * scale).rounded()))
    }

    private static func encode(_ image: CGImage, longest: Int?, quality: Double) throws -> Data {
        let data = NSMutableData()
        let target = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        var options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        if let longest { options[kCGImageDestinationImageMaxPixelSize] = longest }
        CGImageDestinationAddImage(target, image, options as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(target))
        return data as Data
    }
}

private func paintLandscape(width: Int, height: Int, seed: UInt64) -> CGImage? {
    var state = seed &* 0x9E37_79B9_7F4A_7C15
    func random() -> Double {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Double(state >> 11) / Double(1 << 53)
    }
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    guard
        let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { return nil }
    typealias RGB = (Double, Double, Double)
    // The top of the sky, the sky at the horizon, and the nearest hill.
    let palettes: [(RGB, RGB, RGB)] = [
        ((0.20, 0.38, 0.62), (0.86, 0.88, 0.86), (0.10, 0.17, 0.16)), ((0.16, 0.17, 0.33), (0.95, 0.62, 0.42), (0.09, 0.07, 0.12)),
        ((0.62, 0.70, 0.76), (0.93, 0.94, 0.94), (0.25, 0.31, 0.34)), ((0.03, 0.05, 0.12), (0.22, 0.27, 0.40), (0.01, 0.02, 0.04)),
        ((0.44, 0.58, 0.60), (0.96, 0.88, 0.70), (0.17, 0.20, 0.10)), ((0.36, 0.32, 0.45), (0.92, 0.76, 0.76), (0.13, 0.12, 0.20)),
    ]
    let (top, horizon, near) = palettes[Int(random() * Double(palettes.count))]
    func color(_ from: RGB, _ to: RGB, _ part: Double) -> CGColor {
        CGColor(
            srgbRed: from.0 + (to.0 - from.0) * part, green: from.1 + (to.1 - from.1) * part,
            blue: from.2 + (to.2 - from.2) * part, alpha: 1)
    }
    let (w, h) = (Double(width), Double(height))
    let sky = CGGradient(colorsSpace: space, colors: [color(top, top, 0), color(horizon, horizon, 0)] as CFArray, locations: [0, 1])!
    context.drawLinearGradient(
        sky, start: CGPoint(x: 0, y: h), end: CGPoint(x: 0, y: h * 0.42), options: [.drawsAfterEndLocation])
    let sun = CGPoint(x: w * (0.2 + 0.6 * random()), y: h * (0.55 + 0.3 * random()))
    let size = min(w, h) * (0.02 + 0.04 * random())
    context.setFillColor(CGColor(srgbRed: 1, green: 0.97, blue: 0.9, alpha: 0.9))
    context.fillEllipse(in: CGRect(x: sun.x - size, y: sun.y - size, width: 2 * size, height: 2 * size))

    let hills = 6
    for hill in 0..<hills {
        let part = Double(hill + 1) / Double(hills)
        let base = h * (0.52 - 0.46 * part * part)
        let waves = (0..<7).map { (pow(1.9, Double($0)) * (0.8 + random()), random() * 6.3, pow(0.55, Double($0))) }
        let rise = h * (0.05 + 0.07 * random())
        context.move(to: .zero)
        for x in stride(from: 0, through: w, by: 4) {
            let y = waves.reduce(0) { $0 + sin(x / w * 6.3 * $1.0 + $1.1) * $1.2 }
            context.addLine(to: CGPoint(x: x, y: base + rise * y + random() * h * 0.004 * part))
        }
        context.addLine(to: CGPoint(x: w, y: 0))
        context.closePath()
        context.setFillColor(color(horizon, near, 0.18 + 0.82 * part))
        context.fillPath()
    }
    // Grain, so that the JPEG has the size of a photo.
    guard let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
    for index in stride(from: 0, to: context.bytesPerRow * height, by: 4) {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        let grain = Int(state >> 61) - 3
        for channel in 0..<3 { bytes[index + channel] = UInt8(clamping: Int(bytes[index + channel]) + grain) }
    }
    return context.makeImage()
}
