import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import RollCore
import UniformTypeIdentifiers

public enum EditRendererError: Error, Sendable, Equatable {
    /// The file is missing or is not an image Core Image can read.
    case unreadableImage(path: String)
}

/// Renders a photo with an `EditRecipe`. The original file is only read.
///
/// - RAW files (RW2 and every other RAW the system decodes): `CIRAWFilter` with exposure, white
///   balance, luminance noise reduction, sharpness, lens correction and `scaleFactor`.
/// - JPEG, HEIC and the rest: `CIImage(contentsOf:)` with `CITemperatureAndTint`,
///   `CIExposureAdjust`, `CINoiseReduction` and `CISharpenLuminance`.
/// - The tone sliders (contrast, highlights, shadows, whites, blacks): `LightTone`, for a RAW file on the sensor's light
///   inside the decoder. An edit from before (`EditRecipe.usesOlderTone`) keeps `CIHighlightShadowAdjust` and a
///   `CIToneCurve` on the finished picture.
/// - Both then: `CIVibrance` and `CIColorControls` (saturation), the colour mixer (`MixerStep`), the colour and the detail of
///   the masks (`MaskColour`; their light works with the tone sliders, `MaskLight`), and what only a preset has (`LookStep`).
/// - Then the crop section: quarter turns, perspective, straighten (around the centre) and the crop, which is
///   always constrained to the straightened photo (no empty corners). The output size follows the
///   crop; `maxPixel` limits the long edge of the cropped result.
/// - Last, a preset's vignette and grain, on the cropped picture.
///
/// A filter whose slider is at its default is left out, so an identity recipe gives exactly the
/// unedited render.
public enum EditRenderer {
    /// One render of `url`. `maxPixel` limits the long edge (nil: full size).
    public static func render(url: URL, recipe: EditRecipe, maxPixel: Int?) throws -> CIImage {
        try EditRenderSource(url: url).image(recipe: recipe, maxPixel: maxPixel)
    }

    /// A 64 × 64 image through every filter the renderer uses after decoding (white balance,
    /// exposure, noise reduction, sharpening, highlights and shadows, tone curve, vibrance,
    /// saturation, mixer, masks and the look of a preset). Rendering it once compiles their Metal
    /// kernels before the first photo opens.
    public static func warmUpImage() -> CIImage {
        let side = 64.0
        let gradient = CIFilter.linearGradient()
        gradient.point0 = CGPoint(x: 0, y: 0)
        gradient.point1 = CGPoint(x: side, y: side)
        gradient.color0 = CIColor(red: 0.1, green: 0.15, blue: 0.2)
        gradient.color1 = CIColor(red: 0.9, green: 0.8, blue: 0.7)
        let base = (gradient.outputImage ?? CIImage(color: .gray))
            .cropped(to: CGRect(x: 0, y: 0, width: side, height: side))
        var recipe = EditRecipe()
        recipe.light.exposure = 0.3
        recipe.light.contrast = 10
        recipe.light.highlights = -10
        recipe.light.shadows = 10
        recipe.color.temperature = 5000
        recipe.color.vibrance = 10
        recipe.color.saturation = 10
        recipe.detail.sharpness = 10
        recipe.detail.noiseReduction = 10
        recipe.mixer[.blue].saturation = 10
        var values = PresetValues()
        values.look.curve = [.init(x: 0, y: 0.1), .init(x: 1, y: 0.9)]
        values.look.toning.shadows = .init(hue: 200, saturation: 10)
        values.look.blackAndWhite = .init(strength: 0.5)
        values.look.dehaze = 10
        values.look.clarity = 10
        values.look.vignette = -10
        values.look.grain = 10
        recipe.preset = AppliedPreset(Preset(name: "", values: values))
        let middle = CGPoint(x: 0.5, y: 0.5)
        var mask = EditMask(parts: [
            .init(.radial(RadialEdge(centre: middle, radiusX: 0.4, radiusY: 0.4))),
            .init(.brush(BrushStroke(points: [middle], size: 0.2))),
            .init(.linear(LinearEdge(from: .zero, to: middle)), adds: false),
        ])
        mask.isInverted = true
        (mask.light, mask.detail) = (recipe.light, recipe.detail)
        mask.color.temperature = 10
        recipe.masks = [mask]
        return EditRenderSource(image: base).image(recipe: recipe, maxPixel: nil)
    }
}

/// A decoded photo that renders many recipes: the edit panel keeps one per open photo, so a slider
/// drag only runs the filters again. Not thread-safe: use it from one task or actor at a time.
///
/// It opens an original, or the small copy that stays when the original left the Mac (`EditingCopy`). A copy has the
/// properties of its original and renders the same recipes, up to `pixelLimit`.
public final class EditRenderSource {
    public let url: URL
    /// True when `CIRAWFilter` decodes the file.
    public let isRAW: Bool
    /// The size of the full render, after orientation. Of an editing copy: the size of its original.
    public let size: CGSize
    /// The white balance the camera recorded (RAW), or 6500 K and 0 for other images, which have
    /// no "as shot" value. The temperature and tint sliders start here.
    public let asShotTemperature: Double?
    public let asShotTint: Double?
    /// False when the decoder has no lens profile for this camera and lens. Also false for an editing copy: its
    /// picture has the lens profile in it, and the switch does nothing there (see `needsOriginal(for:)`).
    public let supportsLensCorrection: Bool
    /// True when an editing copy is open, not the original.
    public let isEditingCopy: Bool
    /// The long edge of the whole photo above which only the original has more detail; nil when this file has every
    /// pixel. An image is never made larger than this allows.
    public let pixelLimit: CGFloat?

    /// The decoder of a RAW photo. Never the enhanced one, on any system: a new macOS changes no photo.
    private let standard: Decoder?
    /// The enhanced decoder, made when the first recipe asks for it.
    private lazy var enhanced: Decoder? = makeEnhanced?()
    private let makeEnhanced: (() -> Decoder?)?
    private let base: CIImage?
    /// The size of `base` as a part of `size`; 1 for an original.
    private let baseScale: Double
    /// What turns the scene light in `base` into a picture (the editing copy of a RAW photo).
    private let look: PreparedSceneLook?
    /// The lens profile is part of `base`.
    private let hasFixedLensCorrection: Bool
    private lazy var areas = MaskAreas(size: size)

    /// A RAW filter and its own values for this file; a recipe at its defaults keeps them.
    private struct Decoder {
        let raw: CIRAWFilter
        let exposure: Float
        let temperature: Float
        let tint: Float
        let noiseReduction: Float
        let sharpness: Float
        let lensCorrection: Bool
        let supportsLensCorrection: Bool

        /// `version` nil keeps the one the filter has.
        init(_ raw: CIRAWFilter, version: CIRAWDecoderVersion?) {
            // First: another version can have other values.
            if let version, raw.decoderVersion != version { raw.decoderVersion = version }
            self.raw = raw
            exposure = raw.exposure
            temperature = raw.neutralTemperature
            tint = raw.neutralTint
            noiseReduction = raw.luminanceNoiseReductionAmount
            sharpness = raw.sharpnessAmount
            lensCorrection = raw.isLensCorrectionEnabled
            supportsLensCorrection = raw.isLensCorrectionSupported
        }
    }

    /// Opens the file. Throws `EditRendererError.unreadableImage` for a missing or unreadable file.
    public convenience init(url: URL) throws {
        try self.init(url: url, enhancedVersion: RAWVersion.enhanced)
    }

    /// `enhancedVersion`: the tests let an older decoder stand in for the enhanced one, which this system may not have.
    convenience init(url: URL, enhancedVersion: Int) throws {
        let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
        try self.init(
            url: url, source: source, enhancedVersion: enhancedVersion, raw: { _ in CIRAWFilter(imageURL: url) },
            plain: { CIImage(contentsOf: url, options: [.applyOrientationProperty: true]) })
    }

    /// Opens a file's bytes that are already in memory: nothing keeps the file open or mapped (a card can be taken
    /// out at any time). `url` only names it.
    public convenience init(data: Data, url: URL) throws {
        let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
        try self.init(
            url: url, source: source, enhancedVersion: RAWVersion.enhanced,
            raw: { CIRAWFilter(imageData: data, identifierHint: $0) },
            plain: { CIImage(data: data, options: [.applyOrientationProperty: true]) })
    }

    /// Opens an editing copy. Throws `EditingCopyError` for a cut or changed file, or one from a newer app.
    public init(editingCopy url: URL) throws {
        let file = try EditingCopyFile(url: url)
        let info = file.info
        guard let image = file.picture() else { throw EditingCopyError.damaged(path: url.path) }
        self.url = url
        (standard, makeEnhanced) = (nil, nil)
        isRAW = info.look != nil
        size = CGSize(width: info.originalWidth, height: info.originalHeight)
        asShotTemperature = info.asShotTemperature
        asShotTint = info.asShotTint
        supportsLensCorrection = false
        hasFixedLensCorrection = info.lensCorrection
        isEditingCopy = true
        let longEdge = max(image.extent.width, image.extent.height)
        baseScale = min(1, longEdge / max(size.width, size.height))
        pixelLimit = baseScale < 1 ? longEdge : nil
        look = info.look.map { PreparedSceneLook($0, recorded: (info.asShotTemperature, info.asShotTint)) }
        base = info.look?.coding.decode(image) ?? image
    }

    private init(
        url: URL, source: CGImageSource?, enhancedVersion: Int, raw makeRAW: @escaping (String) -> CIRAWFilter?,
        plain: () -> CIImage?
    ) throws {
        self.url = url
        (isEditingCopy, pixelLimit, baseScale, look, hasFixedLensCorrection) = (false, nil, 1, nil, false)
        guard let source, let type = CGImageSourceGetType(source) as String?
        else { throw EditRendererError.unreadableImage(path: url.path) }
        let isRawType = UTType(type)?.conforms(to: .rawImage) ?? false
        let raw = isRawType ? makeRAW(type) : nil
        let versions = RAWVersion.choose(
            from: raw?.supportedDecoderVersions ?? [], preferred: raw?.decoderVersion, enhanced: enhancedVersion)
        if let decoder = raw.map({ Decoder($0, version: versions.standard) }), let preview = decoder.raw.outputImage {
            standard = decoder
            makeEnhanced = versions.enhanced.map { version in
                { makeRAW(type).map { Decoder($0, version: version) } }
            }
            base = nil
            isRAW = true
            size = preview.extent.size
            asShotTemperature = Double(decoder.temperature)
            asShotTint = Double(decoder.tint)
            supportsLensCorrection = decoder.supportsLensCorrection
        } else {
            guard let image = plain(),
                  !image.extent.isInfinite, !image.extent.isEmpty
            else { throw EditRendererError.unreadableImage(path: url.path) }
            (standard, makeEnhanced) = (nil, nil)
            base = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
            isRAW = false
            size = image.extent.size
            asShotTemperature = Self.neutralTemperature
            asShotTint = 0
            supportsLensCorrection = false
        }
    }

    /// An image already in memory (the warm-up), rendered like a JPEG.
    init(image: CIImage) {
        url = URL(fileURLWithPath: "/dev/null")
        (standard, makeEnhanced) = (nil, nil)
        base = image
        isRAW = false
        size = image.extent.size
        asShotTemperature = Self.neutralTemperature
        asShotTint = 0
        supportsLensCorrection = false
        (isEditingCopy, pixelLimit, baseScale, look, hasFixedLensCorrection) = (false, nil, 1, nil, false)
    }

    /// True when only the original shows this recipe as it is. An editing copy has the picture of the standard decoder in
    /// it, with the lens profile: a recipe without the profile, or with the enhanced decoder, needs the original. Until it
    /// is there, the copy renders with what it has.
    public func needsOriginal(for recipe: EditRecipe) -> Bool {
        (hasFixedLensCorrection && recipe.optics.enabled && !recipe.optics.lensCorrection)
            || (isEditingCopy && isRAW && Self.wantsEnhanced(recipe) && RAWVersion.systemHasEnhanced)
    }

    /// True when the system has the enhanced decoder for this file. False for an editing copy, which cannot say.
    public var supportsEnhanced: Bool { makeEnhanced != nil }

    private static func wantsEnhanced(_ recipe: EditRecipe) -> Bool {
        recipe.detail.enabled && recipe.detail.enhanced
    }

    /// The neutral white balance of images without RAW data.
    static let neutralTemperature = 6500.0

    /// The scale that fits the long edge into `maxPixel` (never above 1, or above what an editing copy has).
    public func scale(forMaxPixel maxPixel: Int?) -> Double {
        min(baseScale, Self.scale(fitting: size, maxPixel: maxPixel))
    }

    static func scale(fitting size: CGSize, maxPixel: Int?) -> Double {
        guard let maxPixel, maxPixel > 0, size.width > 0, size.height > 0 else { return 1 }
        return min(1, Double(maxPixel) / Double(max(size.width, size.height)))
    }

    /// The size `image(recipe:maxPixel:)` returns: the crop's size, scaled so its long edge fits
    /// `maxPixel`. `wholeFrame`: the turned photo's size instead (see `image`).
    public func outputSize(recipe: EditRecipe, maxPixel: Int? = nil, wholeFrame: Bool = false) -> CGSize {
        Self.outputSize(sourceSize: size, recipe: recipe, maxPixel: maxPixel, wholeFrame: wholeFrame, limit: baseScale)
    }

    /// The same for a photo that is not open; `sourceSize` is upright. `limit`: the largest scale there is.
    static func outputSize(
        sourceSize size: CGSize, recipe: EditRecipe, maxPixel: Int?, wholeFrame: Bool = false, limit: Double = 1
    ) -> CGSize {
        let crop = recipe.crop.enabled ? recipe.crop : EditRecipe.Crop()
        let full = wholeFrame ? crop.turnedSize(sourceSize: size) : crop.outputSize(sourceSize: size)
        let scale = min(limit, Self.scale(fitting: full, maxPixel: maxPixel))
        guard scale < 1 else { return full }
        if wholeFrame || crop.isDefault {
            return CGSize(width: (full.width * scale).rounded(), height: (full.height * scale).rounded())
        }
        return Self.cropTarget(crop: crop, sourceSize: size, frame: crop.turnedSize(sourceSize: size), scale: scale).size
    }

    /// The photo with `recipe`, at most `maxPixel` on the long edge. `draft` uses the RAW decoder's
    /// faster draft mode (for frames while a slider moves).
    ///
    /// `wholeFrame` (crop mode in the photo view): the quarter turns and the straighten angle, but
    /// no crop; the whole turned frame, transparent where the tilted photo does not cover it.
    public func image(recipe: EditRecipe, maxPixel: Int?, draft: Bool = false, wholeFrame: Bool = false) -> CIImage {
        // The sliders with those of the preset, and what only a preset does.
        let (recipe, look) = { ($0.recipe, LookStep($0.look)) }(
            recipe.resolved(asShotTemperature: asShotTemperature, asShotTint: asShotTint))
        let crop = recipe.crop.enabled ? recipe.crop : EditRecipe.Crop()
        let scale = decodeScale(crop: crop, maxPixel: maxPixel, wholeFrame: wholeFrame)
        // A mask without an area yet (a brush before its first stroke) leaves the chain as it is.
        let masks = recipe.masks.filter { $0.isInverted || $0.parts.contains(where: \.adds) }
        let maskLight = masks.compactMap { MaskLight($0, areas: areas) }
        let light = recipe.light.enabled ? recipe.light : EditRecipe.Light()
        let olderTone = light.hasTone && (recipe.usesOlderTone || !LightTone.isAvailable)
        let tone = olderTone ? nil : LightTone(light)
        let decoder = (Self.wantsEnhanced(recipe) ? enhanced : nil) ?? standard
        var image = decoder.map { rawImage($0, recipe: recipe, tone: tone, masks: maskLight, scale: scale, draft: draft) }
            ?? plainImage(recipe: recipe, tone: tone, masks: maskLight, scale: scale)
        if olderTone { image = Self.applyOlderTone(image, light: light, scale: scale) }
        let color = recipe.color.enabled ? recipe.color : EditRecipe.Color()
        image = Self.applyColour(image, vibrance: color.vibrance, saturation: color.saturation)
        if let mixer = MixerStep(recipe.mixer) { image = mixer.apply(to: image) }
        image = MaskColour.apply(masks, to: image, areas: areas, scale: scale)
        image = look.apply(to: image)
        image = applyCrop(image, crop: crop, scale: scale, wholeFrame: wholeFrame)
        return look.finish(image, longEdge: max(size.width, size.height) * scale, isCropped: !wholeFrame)
    }

    /// The scale of the source decode: the cropped (or whole) result fits `maxPixel`.
    private func decodeScale(crop: EditRecipe.Crop, maxPixel: Int?, wholeFrame: Bool) -> Double {
        let full = wholeFrame ? crop.turnedSize(sourceSize: size) : crop.outputSize(sourceSize: size)
        return min(baseScale, Self.scale(fitting: full, maxPixel: maxPixel))
    }

    /// The area of a mask in the shape of `image(recipe:maxPixel:wholeFrame:)`, with the same crop and size: grey, opaque,
    /// white is in the mask.
    public func area(of mask: EditMask, recipe: EditRecipe, maxPixel: Int?, wholeFrame: Bool = false) -> CIImage {
        let crop = recipe.crop.enabled ? recipe.crop : EditRecipe.Crop()
        let scale = decodeScale(crop: crop, maxPixel: maxPixel, wholeFrame: wholeFrame)
        // The decoder rounds the size of a small picture in its own way: ask it.
        let photo = standard.map { rawImage($0, recipe: EditRecipe(), tone: nil, masks: [], scale: scale, draft: false) }
            ?? plainImage(recipe: EditRecipe(), tone: nil, masks: [], scale: scale)
        let area = areas.image(of: mask, over: photo.extent).composited(over: CIImage(color: .black).cropped(to: photo.extent))
        let shown = applyCrop(area, crop: crop, scale: scale, wholeFrame: wholeFrame)
        // Crop mode shows places beside a tilted photo.
        return shown.composited(over: CIImage(color: .black).cropped(to: shown.extent))
    }

    // MARK: - RAW

    /// The RAW decoder with its own values for this file, for `SceneReader`; `image` leaves the last recipe's in it.
    func cleanDecoder() -> CIRAWFilter? {
        guard let standard else { return nil }
        _ = rawImage(standard, recipe: EditRecipe(), tone: nil, masks: [], scale: 1, draft: false)
        return standard.raw
    }

    private func rawImage(
        _ decoder: Decoder, recipe: EditRecipe, tone: LightTone?, masks: [MaskLight], scale: Double, draft: Bool
    ) -> CIImage {
        let raw = decoder.raw
        let light = recipe.light.enabled ? recipe.light : EditRecipe.Light()
        let color = recipe.color.enabled ? recipe.color : EditRecipe.Color()
        let detail = recipe.detail.enabled ? recipe.detail : EditRecipe.Detail()
        let optics = recipe.optics.enabled ? recipe.optics : EditRecipe.Optics()

        // Every property is set on every call: the filter is reused between recipes.
        raw.scaleFactor = Float(scale)
        raw.isDraftModeEnabled = draft
        raw.exposure = decoder.exposure + Float(light.exposure)
        raw.neutralTemperature = color.temperature.map(Float.init) ?? decoder.temperature
        raw.neutralTint = color.tint.map(Float.init) ?? decoder.tint
        raw.luminanceNoiseReductionAmount = detail.noiseReduction == 0
            ? decoder.noiseReduction
            : decoder.noiseReduction + (1 - decoder.noiseReduction) * Float(detail.noiseReduction / 100)
        raw.sharpnessAmount = decoder.sharpness + Float(detail.sharpness / 100) * Self.rawSharpnessSpan
        raw.isLensCorrectionEnabled = decoder.supportsLensCorrection
            ? (optics.lensCorrection ? decoder.lensCorrection : false)
            : decoder.lensCorrection
        raw.linearSpaceFilter = LightToneStep(tone, masks: masks, orientation: raw.orientation)
        var image = raw.outputImage ?? CIImage.empty()
        // The RAW decoder skips its noise reduction and sharpening below full size, so a preview or a
        // thumbnail gets the same Core Image filters as a JPEG.
        if scale < 1 {
            image = Self.applyDetail(image, detail: detail, scale: scale)
        }
        return image
    }

    /// Sharpness 100 adds this to the decoder's own sharpness amount.
    static let rawSharpnessSpan: Float = 2

    // MARK: - JPEG, HEIC, other images and editing copies

    private func plainImage(recipe: EditRecipe, tone: LightTone?, masks: [MaskLight], scale: Double) -> CIImage {
        guard var image = base else { return CIImage.empty() }
        // An editing copy is smaller than its photo already.
        let step = scale / baseScale
        if step < 1, look != nil {
            image = reducedLight(image, step: step, scale: scale)
        } else if step < 1 {
            let lanczos = CIFilter.lanczosScaleTransform()
            // Extended edges: a finite input gives the border pixels some transparency.
            lanczos.inputImage = image.clampedToExtent()
            lanczos.scale = Float(step)
            lanczos.aspectRatio = 1
            image = lanczos.outputImage ?? image
            // Lanczos can round the extent to fractions; keep whole pixels from the origin.
            let target = CGRect(
                x: 0, y: 0, width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
            image = image.clampedToExtent().cropped(to: target)
        }
        let color = recipe.color.enabled ? recipe.color : EditRecipe.Color()
        let light = recipe.light.enabled ? recipe.light : EditRecipe.Light()
        let detail = recipe.detail.enabled ? recipe.detail : EditRecipe.Detail()
        if let look {
            // White balance, exposure and tone work on the scene light, before the tone curve, as in the RAW decoder.
            image = look.develop(
                image, temperature: color.temperature, tint: color.tint, exposure: light.exposure, lightTone: tone,
                masks: masks)
            return Self.applyDetail(image, detail: detail, scale: scale)
        }
        if color.temperature != nil || color.tint != nil {
            let filter = CIFilter.temperatureAndTint()
            filter.inputImage = image
            filter.neutral = CIVector(x: color.temperature ?? Self.neutralTemperature, y: color.tint ?? 0)
            filter.targetNeutral = CIVector(x: Self.neutralTemperature, y: 0)
            image = filter.outputImage ?? image
        }
        if light.exposure != 0 {
            let filter = CIFilter.exposureAdjust()
            filter.inputImage = image
            filter.ev = Float(light.exposure)
            image = filter.outputImage ?? image
        }
        image = MaskLight.apply(tone, masks, to: image, light: .finished)
        return Self.applyDetail(image, detail: detail, scale: scale)
    }

    /// The stored scene light, smaller. A softer filter than Lanczos: of those measured, it comes closest to what the RAW
    /// decoder does for a small picture. The size is the decoder's too, which rounds up.
    private func reducedLight(_ light: CIImage, step: Double, scale: Double) -> CIImage {
        let filter = CIFilter.bicubicScaleTransform()
        filter.inputImage = light.clampedToExtent()
        filter.scale = Float(step)
        filter.aspectRatio = 1
        filter.parameterB = 0.2
        filter.parameterC = 0.4
        func pixels(_ length: CGFloat) -> CGFloat { max(1, (length * scale - 0.001).rounded(.up)) }
        return (filter.outputImage ?? light).clampedToExtent()
            .cropped(to: CGRect(x: 0, y: 0, width: pixels(size.width), height: pixels(size.height)))
    }

    // MARK: - Crop and rotate

    /// Flip, quarter turns, perspective, straighten and crop; nothing for a default crop (an identity recipe gives
    /// exactly the unedited render).
    private func applyCrop(_ input: CIImage, crop: EditRecipe.Crop, scale: Double, wholeFrame: Bool) -> CIImage {
        guard crop.flipped || crop.quarterTurns != 0 || crop.tilt != .zero || (!wholeFrame && crop.rect != .full) else { return input }
        guard !input.extent.isEmpty, !input.extent.isInfinite else { return input }
        // Whole pixels from the origin: the RAW decoder can return fractional extents.
        let extent = input.extent
        var image = input.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        let width = extent.width, height = extent.height
        if crop.flipped {
            image = image.transformed(by: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: width, ty: 0))
        }

        // Quarter turns clockwise (Core Image's y is up).
        let turn: CGAffineTransform
        switch crop.quarterTurns {
        case 1: turn = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: width)
        case 2: turn = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: width, ty: height)
        case 3: turn = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: height, ty: 0)
        default: turn = .identity
        }
        image = image.transformed(by: turn)
        let frame = crop.quarterTurns % 2 == 0 ? CGSize(width: width, height: height) : CGSize(width: height, height: width)
        let frameRect = CGRect(origin: .zero, size: frame)

        // Straighten: clockwise around the frame's centre. Outside the whole-frame view the edges
        // are extended first, so the sub-pixel border of the constrained crop is never transparent.
        if crop.vertical != 0 || crop.horizontal != 0 {
            image = Self.applyPerspective(image, crop: crop, frame: frameRect, extendsEdges: !(wholeFrame && crop.angle != 0))
        } else if crop.angle != 0 {
            let centre = CGPoint(x: frame.width / 2, y: frame.height / 2)
            let rotation = CGAffineTransform(translationX: -centre.x, y: -centre.y)
                .concatenating(CGAffineTransform(rotationAngle: -crop.angle * .pi / 180))
                .concatenating(CGAffineTransform(translationX: centre.x, y: centre.y))
            image = (wholeFrame ? image : image.clampedToExtent()).transformed(by: rotation)
        }
        if wholeFrame {
            return image.cropped(to: frameRect)
        }

        let target = Self.cropTarget(crop: crop, sourceSize: size, frame: frame, scale: 1)
        // `target` is top-left based; Core Image's y is up.
        let ciRect = CGRect(x: target.minX, y: frame.height - target.maxY, width: target.width, height: target.height)
        return image.clampedToExtent()
            .cropped(to: ciRect)
            .transformed(by: CGAffineTransform(translationX: -ciRect.minX, y: -ciRect.minY))
            .cropped(to: CGRect(origin: .zero, size: ciRect.size))
    }

    /// Perspective and straighten in one step, with the geometry of the crop frame on the screen. `extendsEdges`
    /// repeats the border pixels a little outside the photo (see `applyCrop`).
    private static func applyPerspective(
        _ image: CIImage, crop: EditRecipe.Crop, frame: CGRect, extendsEdges: Bool
    ) -> CIImage {
        let geometry = CropGeometry(
            frame: frame.size, angle: crop.angle, vertical: crop.vertical, horizontal: crop.horizontal)
        let from = extendsEdges ? frame.insetBy(dx: -4, dy: -4) : frame
        /// The corner of `from` in the frame; both have Core Image's y.
        func corner(_ x: Double, _ y: Double) -> CGPoint {
            let point = geometry.framePoint(ofPhoto: CGPoint(x: x, y: frame.height - y))
            return CGPoint(x: point.x, y: frame.height - point.y)
        }
        let filter = CIFilter.perspectiveTransform()
        filter.inputImage = extendsEdges ? image.clampedToExtent().cropped(to: from) : image
        filter.topLeft = corner(from.minX, from.maxY)
        filter.topRight = corner(from.maxX, from.maxY)
        filter.bottomLeft = corner(from.minX, from.minY)
        filter.bottomRight = corner(from.maxX, from.minY)
        return filter.outputImage ?? image
    }

    /// The crop in whole pixels of `frame` (the turned photo at the decode scale; top-left origin).
    /// `scale` scales `frame` first (for sizes computed before a decode).
    static func cropTarget(crop: EditRecipe.Crop, sourceSize: CGSize, frame: CGSize, scale: Double) -> CGRect {
        let frame = CGSize(width: frame.width * scale, height: frame.height * scale)
        let turned = crop.turnedSize(sourceSize: sourceSize)
        let pixels = crop.pixelRect(sourceSize: sourceSize)
        guard turned.width > 0, turned.height > 0 else { return CGRect(origin: .zero, size: frame) }
        let sx = frame.width / turned.width, sy = frame.height / turned.height
        let x = (pixels.minX * sx).rounded(), y = (pixels.minY * sy).rounded()
        let width = max(1, (pixels.width * sx).rounded()), height = max(1, (pixels.height * sy).rounded())
        return CGRect(x: x, y: y, width: min(width, max(1, frame.width.rounded() - x)), height: min(height, max(1, frame.height.rounded() - y)))
    }

    // MARK: - Shared filters

    /// Noise reduction, then sharpening; nothing at the defaults.
    static func applyDetail(_ input: CIImage, detail: EditRecipe.Detail, scale: Double) -> CIImage {
        var image = input
        let extent = image.extent
        if detail.noiseReduction > 0 {
            let filter = CIFilter.noiseReduction()
            filter.inputImage = image.clampedToExtent()
            filter.noiseLevel = Float(detail.noiseReduction / 100 * 0.06)
            filter.sharpness = 0
            image = (filter.outputImage ?? image).cropped(to: extent)
        }
        if detail.sharpness > 0 {
            let filter = CIFilter.sharpenLuminance()
            filter.inputImage = image.clampedToExtent()
            filter.sharpness = Float(detail.sharpness / 100 * 1.5)
            filter.radius = Float(max(0.6, 1.7 * scale))
            image = (filter.outputImage ?? image).cropped(to: extent)
        }
        return image
    }

    /// The tone sliders of an edit from before `LightTone`, on the finished picture. Its look never changes, so neither
    /// does this.
    static func applyOlderTone(_ input: CIImage, light: EditRecipe.Light, scale: Double) -> CIImage {
        var image = input
        let extent = image.extent

        if light.highlights < 0 || light.shadows != 0 {
            let filter = CIFilter.highlightShadowAdjust()
            filter.inputImage = image.clampedToExtent()
            // 1 keeps the highlights; 0 pulls them down the most.
            filter.highlightAmount = Float(1 + min(0, light.highlights) / 100)
            filter.shadowAmount = Float(light.shadows / 100)
            filter.radius = Float(max(1, 10 * scale))
            image = (filter.outputImage ?? image).cropped(to: extent)
        }

        if light.contrast != 0 || light.whites != 0 || light.blacks != 0 || light.highlights > 0 {
            let curve = toneCurve(light)
            let filter = CIFilter.toneCurve()
            filter.inputImage = image
            filter.point0 = curve[0]
            filter.point1 = curve[1]
            filter.point2 = curve[2]
            filter.point3 = curve[3]
            filter.point4 = curve[4]
            image = filter.outputImage ?? image
        }
        return image
    }

    /// Vibrance and saturation; nothing at the defaults.
    static func applyColour(_ input: CIImage, vibrance: Double, saturation: Double) -> CIImage {
        var image = input
        if vibrance != 0 {
            let filter = CIFilter.vibrance()
            filter.inputImage = image
            filter.amount = Float(vibrance / 100)
            image = filter.outputImage ?? image
        }

        if saturation != 0 {
            let filter = CIFilter.colorControls()
            filter.inputImage = image
            filter.saturation = Float(1 + saturation / 100)
            filter.brightness = 0
            filter.contrast = 1
            image = filter.outputImage ?? image
        }
        return image
    }

    /// Five tone-curve points: contrast is an S around the middle, blacks move the bottom, whites
    /// the top, and positive highlights lift the upper quarter.
    static func toneCurve(_ light: EditRecipe.Light) -> [CGPoint] {
        let contrast = light.contrast / 100
        let whites = light.whites / 100
        let blacks = light.blacks / 100
        let highlights = max(0, light.highlights) / 100
        return [
            CGPoint(x: 0, y: 0.12 * blacks),
            CGPoint(x: 0.25, y: 0.25 - 0.08 * contrast + 0.04 * blacks),
            CGPoint(x: 0.5, y: 0.5),
            CGPoint(x: 0.75, y: 0.75 + 0.08 * contrast + 0.04 * whites + 0.08 * highlights),
            CGPoint(x: 1, y: 1 + 0.12 * whites),
        ]
    }
}

/// The versions of Apple's RAW decoder.
enum RAWVersion {
    /// Demosaic and noise reduction in one model on the Neural Engine. New in macOS 27, for the cameras the system lists.
    static let enhanced = 9

    static var systemHasEnhanced: Bool {
        if #available(macOS 27, *) { true } else { false }
    }

    /// The decoders for a file. `standard` is the one the system prefers for it, or, when that is an enhanced or a later one,
    /// the newest before those: an update of macOS changes no photo. Nil when there is none, and the filter keeps its own.
    static func choose(
        from supported: [CIRAWDecoderVersion], preferred: CIRAWDecoderVersion?, enhanced wanted: Int
    ) -> (standard: CIRAWDecoderVersion?, enhanced: CIRAWDecoderVersion?) {
        func isStandard(_ version: CIRAWDecoderVersion) -> Bool { number(version) < enhanced && number(version) != wanted }
        // Rising, by the documentation. A DNG has names of its own, such as "8.dng".
        let standard = preferred.flatMap { isStandard($0) ? $0 : nil } ?? supported.last(where: isStandard)
        return (standard, supported.last { number($0) == wanted })
    }

    private static func number(_ version: CIRAWDecoderVersion) -> Int {
        Int(version.rawValue.prefix(while: \.isNumber)) ?? 0
    }
}
