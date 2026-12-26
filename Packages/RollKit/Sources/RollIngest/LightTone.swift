import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import RollCore

/// The tone sliders on the light of a photo: highlights, shadows, whites, blacks and contrast.
///
/// Each pixel's red, green and blue are multiplied by one number, so the colours stay. For highlights and shadows the
/// number depends on the light of the area around the pixel, up to the next strong edge: the texture in a bright or dark
/// area stays, and no light rim appears along its edge. For the others it depends on the pixel.
///
/// The areas are always found on a picture of 512 pixels, so a thumbnail, the preview and the export show the same tones.
struct LightTone: Equatable {
    /// What the numbers of the picture are.
    enum Light: Equatable {
        /// Light at the sensor, before a tone curve. 1 is white, and there is more above it to bring back.
        case scene
        /// A finished picture, such as a JPEG: nothing is above white. Highlights darkens the tones just below white, where
        /// the texture is, and leaves white nearly white, because grey areas would be all it could make there.
        case finished
    }

    /// The sliders, -1 to 1.
    private let highlights, shadows, whites, blacks, contrast: Double

    /// Nil when no slider is set: the picture stays exactly as it is.
    init?(_ light: EditRecipe.Light) {
        guard light.enabled, light.hasTone else { return nil }
        highlights = light.highlights / 100
        shadows = light.shadows / 100
        whites = light.whites / 100
        blacks = light.blacks / 100
        contrast = light.contrast / 100
    }

    /// The long edge of the picture that the areas are found on.
    private static let areaEdge = 512.0
    /// The reach of an area, as a part of the long edge.
    private static let reach = 0.012
    /// Differences in light smaller than about half a stop are texture; larger ones are edges. In stops, squared.
    private static let texture = 0.25

    /// `areas`: those of `areas(on:_:luminance:)`, at the size of the picture. `luminance`: how much red, green and blue
    /// count, for the primaries of the picture's numbers.
    func apply(to image: CIImage, areas: CIImage?, light: Light, luminance: CIVector) -> CIImage {
        guard let kernels = Self.kernels, let areas else { return image }
        return kernels.apply.apply(extent: image.extent, arguments: [
            image, areas, luminance, highlights, shadows, whites, blacks, contrast, light == .scene ? 1.0 : 0.0,
        ]) ?? image
    }

    /// Every pixel as an area of its own (the tests look at the curves with it).
    func applyFlat(to image: CIImage, light: Light) -> CIImage? {
        guard Self.isAvailable else { return nil }
        let own = CIImage(color: CIColor(red: 1, green: 0, blue: 0, colorSpace: SceneSpace.working)!)
        return apply(to: image, areas: own, light: light, luminance: Self.sRGB)
    }

    /// The picture that the areas are found on: how much smaller than the photo, and which part of it is needed.
    struct Overview {
        let scale: Double
        /// How far an area reaches, in its pixels.
        fileprivate let sigma: Double
        /// With a border, so nothing of the blurs ends at the edge of the photo.
        let frame: CGRect

        init(of extent: CGRect) {
            let longEdge = max(extent.width, extent.height)
            scale = min(1, LightTone.areaEdge / longEdge)
            sigma = LightTone.reach * longEdge * scale
            frame = CGRect(
                x: extent.minX * scale, y: extent.minY * scale, width: extent.width * scale, height: extent.height * scale
            ).insetBy(dx: -4 * sigma, dy: -4 * sigma).integral
        }

        /// Without an end: the border of the photo goes on.
        func reduced(_ photo: CIImage) -> CIImage {
            guard scale < 1 else { return photo.clampedToExtent() }
            return photo.clampedToExtent()
                .transformed(by: CGAffineTransform(scaleX: scale, y: scale), highQualityDownsample: true)
        }

        func enlarged(_ areas: CIImage) -> CIImage {
            scale < 1 ? areas.transformed(by: CGAffineTransform(scaleX: 1 / scale, y: 1 / scale)) : areas
        }
    }

    /// A guided filter: for each place the line `r * stops + g` that gives the light of its area from that of the pixel.
    /// `picture`: the small picture, without an end.
    func areas(on picture: CIImage, _ small: Overview, luminance: CIVector) -> CIImage? {
        guard let kernels = Self.kernels,
              let statistics = kernels.statistics.apply(extent: small.frame, arguments: [picture, luminance]),
              let lines = kernels.lines.apply(extent: small.frame, arguments: [
                  statistics.clampedToExtent().applyingGaussianBlur(sigma: small.sigma).cropped(to: small.frame), Self.texture,
              ])
        else { return nil }
        return lines.clampedToExtent().applyingGaussianBlur(sigma: small.sigma).cropped(to: small.frame).clampedToExtent()
    }

    // MARK: Primaries

    static let sRGB = CIVector(x: 0.2126, y: 0.7152, z: 0.0722)
    static let rec2020 = CIVector(x: 0.2627, y: 0.6780, z: 0.0593)

    // MARK: Kernels

    private struct Kernels {
        var statistics, lines, apply: CIColorKernel
    }

    /// Compiled once per process; `EditRenderer.warmUpImage()` does it before the first photo opens.
    private static let kernels: Kernels? = {
        let all = CIColorKernel.compiled([
            "rollToneStatistics": stops + statisticsSource, "rollToneLines": linesSource, "rollToneApply": stops + applySource,
        ])
        guard let statistics = all["rollToneStatistics"], let lines = all["rollToneLines"], let apply = all["rollToneApply"]
        else { return nil }
        return Kernels(statistics: statistics, lines: lines, apply: apply)
    }()

    /// True when this Mac can run the kernels. Else `EditRenderSource` uses the older tone.
    static var isAvailable: Bool { kernels != nil }

    /// Light in stops, 0 at one eighth of white: about the middle tone of a finished photo. White is 3. The small number
    /// keeps the noise around black from counting as large differences.
    private static let stops = """
        static float rollStops(float3 colour, float3 luminance) {
            return log2(max(dot(colour, luminance), 0.0) + 0.00048828125) + 3.0;
        }


        """

    private static let statisticsSource = """
        [[stitchable]] float4 rollToneStatistics(coreimage::sample_t s, float3 luminance) {
            float stops = rollStops(s.rgb, luminance);
            return float4(stops, stops * stops, 0.0, 1.0);
        }
        """

    private static let linesSource = """
        [[stitchable]] float4 rollToneLines(coreimage::sample_t mean, float texture) {
            float variance = max(mean.g - mean.r * mean.r, 0.0);
            float share = variance / (variance + texture);
            return float4(share, mean.r * (1.0 - share), 0.0, 1.0);
        }
        """

    /// The curves never fall, with any mix of sliders: a brighter place stays the brighter one.
    private static let applySource = """
        // 0 for low x, then rising like x, without a corner between.
        static float rollRise(float x, float width) {
            return x > 30.0 * width ? x : width * log(1.0 + exp(x / width));
        }

        [[stitchable]] float4 rollToneApply(
            coreimage::sample_t s, coreimage::sample_t line, float3 luminance, float highlights, float shadows,
            float whites, float blacks, float contrast, float scene
        ) {
            float stops = rollStops(s.rgb, luminance);
            float area = line.r * stops + line.g;
            float change = 0.0;
            if (highlights < 0.0) {
                float recovered = 0.66 * rollRise(area - 0.8, 0.55);
                float below = 0.8 * smoothstep(-0.5, 1.6, area) * (1.0 - 0.8 * smoothstep(1.6, 3.0, area));
                change += highlights * (scene > 0.5 ? recovered : below);
            } else {
                change += highlights * 0.8 * smoothstep(-0.5, 2.0, area);
            }
            change += shadows * (shadows > 0.0 ? 1.9 : 1.5)
                * (1.0 - smoothstep(-3.5, 0.6, area)) * smoothstep(-8.0, -5.0, area);
            float moved = stops + change;
            // Both reach past the middle tone a little: a hazy photo has no deep blacks, and a dark one no bright whites.
            change += whites * 0.9 * smoothstep(-1.0, 3.0, moved);
            change += blacks * 1.6 * (1.0 - smoothstep(-5.5, 0.5, moved));
            change += contrast * tanh(moved / 2.2);
            return float4(s.rgb * exp2(change), s.a);
        }
        """
}

/// `LightTone` and the light of the masks in the RAW decoder's linear step (`CIRAWFilter.linearSpaceFilter`): after exposure
/// and white balance, before the decoder's tone curve. The photo has its lens profile here, but lies as the sensor has it.
final class LightToneStep: CIFilter {
    @objc dynamic var inputImage: CIImage?
    private var tone: LightTone?
    private var masks: [MaskLight] = []
    private var orientation = CGImagePropertyOrientation.up

    /// Nil when there is nothing to do.
    convenience init?(_ tone: LightTone?, masks: [MaskLight], orientation: CGImagePropertyOrientation) {
        guard tone != nil || !masks.isEmpty else { return nil }
        self.init()
        (self.tone, self.masks, self.orientation) = (tone, masks, orientation)
    }

    override var outputImage: CIImage? {
        guard let inputImage else { return nil }
        return MaskLight.apply(tone, masks, to: inputImage, light: .scene, orientation: orientation)
    }
}
