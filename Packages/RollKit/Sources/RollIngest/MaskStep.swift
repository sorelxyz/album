import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import RollCore

/// The light of one mask: exposure and the tone sliders, where its area is. It works at the same step as `LightTone` for the
/// whole photo, so a dark sky gets its clouds back and not grey.
struct MaskLight {
    private let mask: EditMask
    private let areas: MaskAreas
    private let exposure: Double
    private let tone: LightTone?

    /// Nil when its light sliders are at zero.
    init?(_ mask: EditMask, areas: MaskAreas) {
        guard mask.light.enabled, EditKernels.shared != nil else { return nil }
        tone = LightTone(mask.light)
        exposure = mask.light.exposure
        guard tone != nil || exposure != 0 else { return nil }
        (self.mask, self.areas) = (mask, areas)
    }

    /// The tone sliders of the whole photo, then each mask, on the light of the masks before it.
    ///
    /// All of them run on one small picture too, and find their areas there. On the photo itself Core Image would make every
    /// mask before it again for each of them, for each tile of a full-size picture: twice the time with every mask more.
    ///
    /// `orientation`: how the photo is turned to stand upright; the picture that comes here still lies as the sensor has it.
    static func apply(
        _ tone: LightTone?, _ masks: [MaskLight], to image: CIImage, light: LightTone.Light,
        luminance: CIVector = LightTone.sRGB, orientation: CGImagePropertyOrientation = .up
    ) -> CIImage {
        guard !image.extent.isEmpty, !image.extent.isInfinite else { return image }
        let small = LightTone.Overview(of: image.extent)
        var photo = image, guide = small.reduced(image)
        /// One step on both pictures.
        func change(exposure: Double, tone: LightTone?, mask: MaskLight?, isLast: Bool) {
            func lit(_ picture: CIImage) -> CIImage { exposure == 0 ? picture : picture.scaled(by: SIMD3(repeating: exp2(exposure))) }
            let areas = tone?.areas(on: lit(guide), small, luminance: luminance)
            func changed(_ picture: CIImage, areas: CIImage?, area: (MaskLight) -> CIImage) -> CIImage {
                let result = tone?.apply(to: lit(picture), areas: areas, light: light, luminance: luminance) ?? lit(picture)
                return mask.map { result.within(area($0), of: picture) } ?? result
            }
            photo = changed(photo, areas: areas.map(small.enlarged)) {
                $0.areas.image(of: $0.mask, over: image.extent, orientation: orientation)
            }
            guard !isLast else { return }
            guide = changed(guide.cropped(to: small.frame), areas: areas) {
                $0.areas.image(of: $0.mask, over: image.extent, orientation: orientation, reducedTo: small)
            }.clampedToExtent()
        }
        // After the last tone sliders nobody needs the small picture.
        let last = masks.lastIndex { $0.tone != nil } ?? -1
        if let tone { change(exposure: 0, tone: tone, mask: nil, isLast: last < 0) }
        for (index, mask) in masks.enumerated() {
            change(exposure: mask.exposure, tone: mask.tone, mask: mask, isLast: index >= last)
        }
        return photo
    }
}

extension MaskAreas {
    /// The area over a picture of the whole photo, or over the small one of it. `orientation`: see `MaskLight.apply`.
    ///
    /// It ends where the area does: Core Image keeps a picture for many a step, and needs those only as large as this.
    func image(
        of mask: EditMask, over extent: CGRect, orientation: CGImagePropertyOrientation = .up,
        reducedTo small: LightTone.Overview? = nil
    ) -> CIImage {
        let scale = small?.scale ?? 1
        let photo = CGRect(x: extent.minX * scale, y: extent.minY * scale, width: extent.width * scale, height: extent.height * scale)
        let border = small.map { photo.minX - $0.frame.minX + 1 } ?? 0
        let size = orientation.isSideways ? CGSize(width: photo.height, height: photo.width) : photo.size
        let area = image(of: mask, size: size, border: border)
        let turn = area.orientationTransform(for: orientation.inverse), turned = area.extent.applying(turn)
        let used = small == nil ? area.cropped(to: bounds(of: mask, size: size)) : area
        return used.transformed(by: turn.concatenating(CGAffineTransform(
            translationX: photo.minX - border - turned.minX, y: photo.minY - border - turned.minY)))
    }
}

extension CGImagePropertyOrientation {
    fileprivate var isSideways: Bool { rawValue > 4 }

    /// What turns an upright picture back. The two quarter turns are each other's; the rest are their own.
    fileprivate var inverse: Self {
        switch self {
        case .right: .left
        case .left: .right
        default: self
        }
    }
}

extension CIImage {
    /// This picture where `area` is white, `before` where it is black.
    fileprivate func within(_ area: CIImage, of before: CIImage) -> CIImage {
        EditKernels.shared?.within.apply(extent: before.extent, arguments: [before, self, area]) ?? before
    }
}

/// The colour and the detail of the masks, on the finished picture and before the look: a black and white photo stays grey
/// under a warm mask.
enum MaskColour {
    static func apply(_ masks: [EditMask], to input: CIImage, areas: MaskAreas, scale: Double) -> CIImage {
        masks.reduce(input) { image, mask in
            var changed = image
            let color = mask.color, detail = mask.detail.enabled ? mask.detail : EditRecipe.Detail()
            guard EditKernels.shared != nil, !color.isDefault || detail.sharpness > 0 || detail.noiseReduction > 0
            else { return image }
            if color.temperature != 0 || color.tint != 0 {
                let filter = CIFilter.temperatureAndTint()
                let neutral = EditRenderSource.neutralTemperature
                filter.inputImage = changed
                filter.neutral = CIVector(x: EditRecipe.warmer(neutral, by: color.temperature), y: color.tint)
                filter.targetNeutral = CIVector(x: neutral, y: 0)
                changed = filter.outputImage ?? changed
            }
            changed = EditRenderSource.applyColour(changed, vibrance: color.vibrance, saturation: color.saturation)
            changed = EditRenderSource.applyDetail(changed, detail: detail, scale: scale)
            let area = areas.image(of: mask, over: image.extent)
            return changed.cropped(to: area.extent).within(area, of: image)
        }
    }
}
