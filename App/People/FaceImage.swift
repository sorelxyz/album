import AppKit
import RollEngine
import SwiftUI

/// A face picture (a 256 px square JPEG), filling its frame: from `thumbs/faces/` when it is there, else the engine makes
/// it (`faceCropURL`). Without a face it shows the photo thumbnail `fallbackHash`.
struct FaceImage: View {
    var faceID: Int64?
    var fallbackHash: String?
    var engine: any RollEngineAPI
    var loader: ThumbnailLoader

    @State private var image: CGImage?

    var body: some View {
        if faceID == nil {
            ThumbnailImage(hash: fallbackHash, tier: 256, loader: loader)
        } else {
            Rectangle()
                .fill(Color.rollFill)
                .overlay {
                    if let image {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    }
                }
                .clipped()
                .task(id: faceID) {
                    guard let faceID else { return }
                    image = await FaceImageCache.shared.image(faceID: faceID, engine: engine, thumbnails: loader.directory)
                }
        }
    }
}

/// Decoded face pictures by face id. A face's picture never changes, so entries stay valid.
final class FaceImageCache: @unchecked Sendable {
    // @unchecked: NSCache is thread-safe.
    static let shared = FaceImageCache()
    private let cache = NSCache<NSNumber, CGImage>()

    init() {
        cache.countLimit = 2000
    }

    func image(faceID: Int64, engine: any RollEngineAPI, thumbnails: URL) async -> CGImage? {
        if let cached = cache.object(forKey: NSNumber(value: faceID)) { return cached }
        var decoded = await Self.decode(Self.file(faceID, in: thumbnails))
        if decoded == nil, let url = try? await engine.faceCropURL(faceID: faceID) { decoded = await Self.decode(url) }
        if let decoded { cache.setObject(decoded, forKey: NSNumber(value: faceID)) }
        return decoded
    }

    static func file(_ faceID: Int64, in thumbnails: URL) -> URL {
        thumbnails
            .appending(path: "faces", directoryHint: .isDirectory)
            .appending(path: "\(faceID).jpg", directoryHint: .notDirectory)
    }

    static func decode(_ url: URL) async -> CGImage? {
        await Task.detached(priority: .userInitiated) { ThumbnailLoader.decode(url) }.value
    }
}

/// A face picture read straight from `thumbs/faces/<faceID>.jpg` (the face scan writes the picture of
/// each person's cover face), for views that have no engine at hand. Without the file it shows the
/// photo thumbnail `fallbackHash`.
struct FaceFileImage: View {
    var faceID: Int64
    var fallbackHash: String?
    var loader: ThumbnailLoader

    @State private var image: CGImage?
    @State private var missing = false

    var body: some View {
        if missing {
            ThumbnailImage(hash: fallbackHash, tier: 256, loader: loader)
        } else {
            Rectangle()
                .fill(Color.rollFill)
                .overlay {
                    if let image {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    }
                }
                .clipped()
                .task(id: faceID) {
                    let decoded = await FaceImageCache.decode(FaceImageCache.file(faceID, in: loader.directory))
                    image = decoded
                    missing = decoded == nil
                }
        }
    }
}
