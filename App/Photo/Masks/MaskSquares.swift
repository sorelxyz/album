import CoreGraphics
import Foundation
import Observation
import RollCore

/// The small pictures of the row: the photo as it is now, and for each mask the photo faded outside of it.
@MainActor
@Observable
final class MaskSquares {
    /// All that a square depends on. The photo comes again after each change of the edit.
    struct Key: Equatable {
        fileprivate var photo: ObjectIdentifier?
        fileprivate var areas: [Area]
        fileprivate var isQuiet: Bool

        @MainActor init(_ model: EditPanelModel, isReady: Bool = true) {
            photo = model.frame.map { ObjectIdentifier($0) }
            areas = model.recipe.masks.map { Area($0, model.recipe) }
            isQuiet = isReady && !model.isAdjusting && !model.showsBefore && !model.holdsPhoto
        }
    }

    fileprivate struct Area: Equatable {
        var id: EditMask.ID
        var parts: [EditMask.Part]
        var isInverted: Bool
        var crop: EditRecipe.Crop

        init(_ mask: EditMask, _ recipe: EditRecipe) {
            (id, parts, isInverted, crop) = (mask.id, mask.parts, mask.isInverted, recipe.crop)
        }
    }

    /// The long edge of the areas, in pixels.
    private static let areaEdge = 192

    private(set) var all: CGImage?
    private(set) var pictures: [EditMask.ID: CGImage] = [:]
    @ObservationIgnored private var areas: [EditMask.ID: (key: Area, picture: CGImage?)] = [:]

    /// Draws the squares again. Not while a slider moves, and not from the original or the whole frame of crop mode.
    func update(_ model: EditPanelModel) async {
        guard Key(model).isQuiet, let photo = model.frame, let maskArea = model.maskArea else { return }
        let recipe = model.recipe
        let all = await Self.draw(photo, nil)
        guard !Task.isCancelled else { return }
        self.all = all
        for mask in recipe.masks {
            let key = Area(mask, recipe)
            if areas[mask.id]?.key != key || areas[mask.id]?.picture == nil {
                areas[mask.id] = (key, await maskArea(mask, recipe, Self.areaEdge))
            }
            let picture = await Self.draw(photo, areas[mask.id]?.picture)
            guard !Task.isCancelled else { return }
            pictures[mask.id] = picture
        }
        let ids = Set(recipe.masks.map(\.id))
        areas = areas.filter { ids.contains($0.key) }
        pictures = pictures.filter { ids.contains($0.key) }
    }

    private nonisolated static func draw(_ photo: CGImage, _ area: CGImage?) async -> CGImage? {
        await Task.detached(priority: .utility) { MaskSquare.picture(of: photo, area: area) }.value
    }
}

/// One square, cut from the photo.
enum MaskSquare {
    /// Pixels.
    static let side = 96
    /// How much of the photo is left outside of the mask.
    private static let outside = 0.22

    /// - Parameter area: grey, white is in the mask, in the shape of the photo; nil: the whole photo.
    static func picture(of photo: CGImage, area: CGImage?) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.interpolationQuality = .medium
        let middle = area.flatMap(middle(of:)) ?? CGPoint(x: 0.5, y: 0.5)
        let scale = Double(side) / Double(min(photo.width, photo.height))
        let size = CGSize(width: Double(photo.width) * scale, height: Double(photo.height) * scale)
        // The mask is in the middle, as far as the photo reaches. The context counts y up.
        func start(_ middle: Double, _ length: Double) -> Double {
            min(max(Double(side) / 2 - middle * length, Double(side) - length), 0)
        }
        let frame = CGRect(
            x: start(middle.x, size.width), y: start(1 - middle.y, size.height), width: size.width, height: size.height)
        guard let grey = area?.copy(colorSpace: CGColorSpaceCreateDeviceGray()) else {
            context.draw(photo, in: frame)
            return context.makeImage()
        }
        context.saveGState()
        context.setAlpha(outside)
        context.draw(photo, in: frame)
        context.restoreGState()
        context.clip(to: frame, mask: grey)
        context.draw(photo, in: frame)
        return context.makeImage()
    }

    /// The middle of the area, 0…1 from the top left; nil for an empty one.
    private static func middle(of area: CGImage) -> CGPoint? {
        let side = 32
        var pixels = [UInt8](repeating: 0, count: side * side)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.draw(area, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        let sum = pixels.reduce(0) { $0 + Double($1) }
        guard drawn, sum > 0 else { return nil }
        var x = 0.0, y = 0.0
        for (index, value) in pixels.enumerated() {
            x += Double(value) * (Double(index % side) + 0.5)
            y += Double(value) * (Double(index / side) + 0.5)
        }
        return CGPoint(x: x / sum / Double(side), y: y / sum / Double(side))
    }
}
