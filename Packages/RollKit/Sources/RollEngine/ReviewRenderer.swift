import CoreImage
import Foundation
import ImageIO
import RollCore
import RollIngest
import UniformTypeIdentifiers

/// Renders card photos for the editor and the zoom of the import review.
///
/// It keeps the last opened original (its bytes, not the open file, so the card can be ejected or pulled out at any
/// time), so a slider move only runs the filters again. The original is dropped after `idleTime` without a call.
actor ReviewRenderer {
    private var key: String?
    private var source: EditRenderSource?
    private var idle: Task<Void, Never>?
    private let idleTime: Duration
    private let context = CIContext(options: [.cacheIntermediates: true])

    init(idleTime: Duration = .seconds(60)) {
        self.idleTime = idleTime
    }

    /// True while an original is in memory (tests).
    var isOpen: Bool { source != nil }

    /// Opens the original `key`; `load` reads its bytes when it is not the open one.
    func open(key: String, load: @Sendable () throws -> Data) throws -> EditSourceInfo {
        let source = try opened(key: key, load: load)
        return EditSourceInfo(
            isRAW: source.isRAW, width: source.size.width, height: source.size.height,
            asShotTemperature: source.asShotTemperature, asShotTint: source.asShotTint,
            supportsLensCorrection: source.supportsLensCorrection, supportsEnhanced: source.supportsEnhanced)
    }

    /// The original with `recipe`, encoded: JPEG, or HEIC for a tilted whole frame, whose corners are transparent.
    func render(
        key: String, recipe: EditRecipe, maxPixel: Int, wholeFrame: Bool, load: @Sendable () throws -> Data
    ) throws -> Data {
        let source = try opened(key: key, load: load)
        let image = source.image(recipe: recipe, maxPixel: maxPixel, wholeFrame: wholeFrame)
        let extent = image.extent.integral
        guard !extent.isEmpty, !extent.isInfinite,
              let rendered = context.createCGImage(
                image, from: extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        else { throw EditRendererError.unreadableImage(path: key) }
        let transparent = wholeFrame && recipe.crop.enabled && recipe.crop.angle != 0
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, (transparent ? UTType.heic : UTType.jpeg).identifier as CFString, 1, nil)
        else { throw EditRendererError.unreadableImage(path: key) }
        CGImageDestinationAddImage(
            destination, rendered, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw EditRendererError.unreadableImage(path: key) }
        return data as Data
    }

    func close() {
        idle?.cancel()
        idle = nil
        key = nil
        source = nil
        context.clearCaches()
    }

    private func opened(key: String, load: () throws -> Data) throws -> EditRenderSource {
        closeWhenIdle()
        if let source, self.key == key { return source }
        self.key = nil
        source = nil
        let opened = try EditRenderSource(data: load(), url: URL(fileURLWithPath: key))
        source = opened
        self.key = key
        return opened
    }

    private func closeWhenIdle() {
        idle?.cancel()
        let idleTime = idleTime
        idle = Task { [weak self] in
            guard (try? await Task.sleep(for: idleTime)) != nil, !Task.isCancelled else { return }
            await self?.close()
        }
    }
}
