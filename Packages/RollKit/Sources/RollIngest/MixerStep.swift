import CoreImage
import RollCore

/// Hue, saturation and light of one colour of the photo alone. The bands overlap softly, so no border shows in a sky.
struct MixerStep {
    private let arguments: [CIVector]

    /// Nil when every slider is at zero: the picture stays exactly as it is.
    init?(_ mixer: ColourMixer) {
        guard mixer.enabled, !mixer.isDefault else { return nil }
        arguments = [\ColourMixer.Band.hue, \.saturation, \.luminance].flatMap { value in
            CIVector.halves(mixer.bands.map { $0[keyPath: value] / 100 })
        }
    }

    func apply(to image: CIImage) -> CIImage {
        EditKernels.shared?.mixer.apply(extent: image.extent, arguments: [image] + arguments) ?? image
    }
}

extension CIVector {
    /// Eight numbers, one for each `MixerHue`, as the kernels take them.
    static func halves(_ values: [Double]) -> [CIVector] {
        [CIVector(x: values[0], y: values[1], z: values[2], w: values[3]),
         CIVector(x: values[4], y: values[5], z: values[6], w: values[7])]
    }
}
