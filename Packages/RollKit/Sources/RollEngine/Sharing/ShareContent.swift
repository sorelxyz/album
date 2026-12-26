import CoreGraphics
import CryptoKit
import Foundation
import RollCore
import RollIngest
import RollShare
import UniformTypeIdentifiers

/// What a photo or video has in a link, and how the engine sees that it changed.
enum ShareContent {
    /// The largest video of a link: the browser holds a whole file in its memory to decrypt it.
    static let maximumVideoBytes: Int64 = 300_000_000
    static let previewEdge = 2048

    /// The photo with its edits: another value means that the link shows an older picture.
    static func source(_ item: AlbumItem) -> String {
        guard item.asset.kind == .photo, let recipe = item.recipe, !recipe.isEmpty, self.recipe(item)?.isIdentity != true
        else { return item.asset.contentHash }
        let hash = SHA256.hash(data: Data(recipe.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(item.asset.contentHash)+\(hash)"
    }

    /// The edit of the photo. Nil when this Album cannot read it: it is damaged, or a newer Album made it. Then nobody knows what the
    /// user cut off or covered.
    static func recipe(_ item: AlbumItem) -> EditRecipe? {
        guard let text = item.recipe, !text.isEmpty else { return EditRecipe() }
        guard let recipe = EditRecipe(whole: text), recipe.version <= EditRecipe().version else { return nil }
        return recipe
    }

    static func isRAW(_ name: String) -> Bool {
        UTType(filenameExtension: (name as NSString).pathExtension.lowercased())?.conforms(to: .rawImage) == true
    }

    static func roles(kind: MediaKind, name: String, allowsRAW: Bool) -> [ShareFileRecord.Role] {
        switch kind {
        case .video: [.video, .preview]
        case .photo: allowsRAW && isRAW(name) ? [.preview, .jpg, .raw] : [.preview, .jpg]
        }
    }

    /// The source of one file. An edit does not change the RAW file, so it does not go up again.
    static func source(of role: ShareFileRecord.Role, _ itemSource: String) -> String {
        role == .raw ? String(itemSource.prefix { $0 != "+" }) : itemSource
    }

    static func jpgName(_ name: String) -> String { (name as NSString).deletingPathExtension + ".jpg" }
    static func videoName(_ name: String) -> String { (name as NSString).deletingPathExtension + ".mp4" }

    static func date(_ asset: Asset) -> ShareDate {
        ShareDate(
            asset.captureDate,
            offsetSeconds: asset.timeZoneOffsetSeconds ?? TimeZone.current.secondsFromGMT(for: asset.captureDate))
    }

    // MARK: Before the upload

    /// The videos that are too large, by asset id. `knownGood` went up before.
    static func tooLarge(
        _ items: [AlbumItem], limit: Int64 = maximumVideoBytes, knownGood: Set<Int64> = []
    ) async -> Set<Int64> {
        var result: Set<Int64> = []
        for item in items where item.asset.kind == .video {
            guard let id = item.asset.id, !knownGood.contains(id) else { continue }
            if await expectedVideoBytes(item.asset) > limit { result.insert(id) }
        }
        return result
    }

    private static func expectedVideoBytes(_ asset: Asset) async -> Int64 {
        if let path = asset.localPath, FileManager.default.fileExists(atPath: path),
           let bytes = try? await VideoCopy.expectedBytes(of: URL(fileURLWithPath: path), codec: .h264) {
            return bytes
        }
        // The video is only in the backup: the catalog knows no frame rate. The real size decides after the encoding.
        let seconds = asset.durationSeconds ?? 0
        return VideoCopy.expectedBytes(
            size: CGSize(width: asset.pixelWidth ?? 1920, height: asset.pixelHeight ?? 1080), seconds: seconds, frameRate: 30,
            dataRate: seconds > 0 ? Double(asset.byteSize) * 8 / seconds : 0, codec: .h264)
    }

    static func plan(_ name: String, _ items: [AlbumItem], limit: Int64 = maximumVideoBytes) async -> SharePlan {
        let tooLarge = await tooLarge(items, limit: limit)
        var plan = SharePlan(collection: name, photos: 0, videos: 0, rawFiles: 0, bytes: 0, rawBytes: 0, leftOut: [])
        for item in items {
            let asset = item.asset
            switch asset.kind {
            case .video:
                if let id = asset.id, tooLarge.contains(id) {
                    plan.leftOut.append(asset.originalName)
                } else {
                    plan.videos += 1
                    plan.bytes += await expectedVideoBytes(asset) + 500_000
                }
            case .photo:
                plan.photos += 1
                let pixels = Double((asset.pixelWidth ?? 6000) * (asset.pixelHeight ?? 4000))
                let shown = min(pixels, Double(previewEdge * previewEdge) * 2 / 3)
                // What a JPEG of quality 0.9 needs for a pixel of a photo.
                plan.bytes += Int64((pixels + shown) * 0.38)
                if isRAW(asset.originalName) {
                    plan.rawFiles += 1
                    plan.rawBytes += asset.byteSize
                }
            }
        }
        return plan
    }
}

/// The list that visitors see, with the asset of each of its items. The catalog keeps it, so that a photo can leave the
/// link without its album, its files or a decision of the user.
struct PublishedShare: Codable, Sendable {
    var list: ShareManifest
    var assetIDs: [Int64]

    /// Every file that it names.
    var fileIDs: Set<String> {
        Set(list.items.flatMap { [$0.preview, $0.jpg, $0.raw, $0.video] }.compactMap(\.self))
    }

    func without(_ assets: Set<Int64>, now: Date) -> PublishedShare {
        let kept = zip(list.items, assetIDs).filter { !assets.contains($1) }
        return PublishedShare(
            list: ShareManifest(
                title: list.title, createdAt: list.createdAt, updatedAt: now, allowsRAW: list.allowsRAW, items: kept.map(\.0)),
            assetIDs: kept.map(\.1))
    }
}

extension ShareRecord {
    /// The keys of the link. Throws when the catalog has something else there.
    var secret: ShareSecret {
        get throws {
            try ShareSecret(linkKey: linkKey, salt: salt, shareKey: SymmetricKey(data: shareKey), hasPassword: hasPassword)
        }
    }

    var folder: String { ShareLink.folder(id) }

    var url: URL? {
        guard let address = URL(string: publicAddress), let secret = try? secret else { return nil }
        return ShareLink.url(publicAddress: address, shareID: id, secret: secret)
    }
}
