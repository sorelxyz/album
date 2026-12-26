import RollEngine
import SwiftUI

/// Where a photo is in a tile, so that the face is in the middle of the width, near the upper third of the height, with
/// room around it. The photo always covers the tile. Pure, for tests.
struct FaceFrame: Equatable {
    /// The size of the whole photo.
    var size: CGSize
    /// The photo's top left corner in the tile (zero or negative).
    var origin: CGPoint

    /// The long side of a photo is never drawn larger than this: more would blur its largest thumbnail.
    static let longestSide: CGFloat = 2048
    /// The middle of the face, from the top of the tile.
    static let eyeLine: CGFloat = 0.38

    /// - Parameters:
    ///   - face: normalized to the photo, origin bottom left (as the catalog has it); nil shows the middle of the photo.
    ///   - aspect: the photo's width / height.
    init(face: CGRect?, aspect: CGFloat, tile: CGSize) {
        let aspect = aspect > 0 && aspect.isFinite ? aspect : 1.5
        let unit = CGSize(width: aspect, height: 1)
        let cover = max(tile.width / unit.width, tile.height / unit.height)
        guard let face, face.width > 0, face.height > 0 else {
            size = CGSize(width: unit.width * cover, height: unit.height * cover)
            origin = CGPoint(x: (tile.width - size.width) / 2, y: (tile.height - size.height) / 2)
            return
        }
        let side = max(face.width * unit.width, face.height * unit.height)
        let narrow = tile.width < tile.height * 0.7
        let wanted = min(tile.width * (narrow ? 0.5 : 0.38), tile.height * 0.5)
        let scale = max(cover, min(wanted / side, Self.longestSide / max(unit.width, unit.height)))
        size = CGSize(width: unit.width * scale, height: unit.height * scale)
        origin = CGPoint(
            x: min(0, max(tile.width - size.width, tile.width / 2 - face.midX * size.width)),
            y: min(0, max(tile.height - size.height, tile.height * Self.eyeLine - (1 - face.midY) * size.height)))
    }
}

/// A person's picture that fills `size`: their photo around the face. Small ones use the ready face picture. So does a
/// person whose photo has no face box to go by.
struct PersonPicture: View {
    var person: Person
    var size: CGSize
    var environment: AppEnvironment

    @Environment(\.displayScale) private var displayScale
    @State private var image: CGImage?

    var body: some View {
        if let hash = person.photoHash, usesPhoto {
            Color.rollFill
                .overlay(alignment: .topLeading) {
                    if let image {
                        let frame = FaceFrame(
                            face: person.faceRect, aspect: CGFloat(image.width) / CGFloat(max(1, image.height)), tile: size)
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .interpolation(.high)
                            .frame(width: frame.size.width, height: frame.size.height)
                            .offset(x: frame.origin.x, y: frame.origin.y)
                    }
                }
                .frame(width: size.width, height: size.height)
                .clipped()
                .task(id: Request(hash: hash, tier: tier, revision: environment.libraryRevision)) {
                    // The last picture stays until the new one is here.
                    if let loaded = await environment.thumbnails.image(hash: hash, tier: tier) { image = loaded }
                }
        } else {
            FaceImage(
                faceID: person.faceID, fallbackHash: person.photoHash ?? person.coverHash, engine: environment.engine,
                loader: environment.thumbnails)
                .frame(width: size.width, height: size.height)
        }
    }

    private struct Request: Hashable {
        var hash: String
        var tier: Int
        var revision: Int
    }

    /// The face picture is a 256 px square: enough for a small tile, and much less to read than the photo.
    private var usesPhoto: Bool {
        person.faceID == nil || (person.faceRect != nil && max(size.width, size.height) * displayScale > 272)
    }

    private var tier: Int {
        let frame = FaceFrame(face: person.faceRect, aspect: person.photoAspect, tile: size)
        return ThumbnailLoader.tier(forPixels: max(frame.size.width, frame.size.height) * displayScale)
    }
}
