import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// An image model without network, for the preview of the app: after a moment it turns the colours of the marked part
/// (or of everything) and makes it a little darker, so that a change is easy to see. The words do not matter.
public struct PreviewImageModel: AIImageModel {
    private let delay: Duration

    public init(delay: Duration = .seconds(1.5)) {
        self.delay = delay
    }

    @concurrent
    public func edit(prompt: String, images: [Data], aspectRatio: String, resolution: AIResolution) async throws -> Data {
        do { try await Task.sleep(for: delay) } catch { throw AIEditError.cancelled }
        guard let first = images.first, let picture = CIImage(data: first) else { throw AIEditError.noPictureInAnswer }

        let turned = CIFilter.hueAdjust()
        turned.inputImage = picture
        turned.angle = 2.2
        let darker = CIFilter.colorControls()
        darker.inputImage = turned.outputImage
        darker.saturation = 1.3
        darker.brightness = -0.06
        darker.contrast = 1
        guard var result = darker.outputImage else { throw AIEditError.noPictureInAnswer }

        if images.count > 1, let map = CIImage(data: images[1]) {
            let blend = CIFilter.blendWithMask()
            blend.inputImage = result
            blend.backgroundImage = picture
            blend.maskImage = map.transformed(by: CGAffineTransform(
                scaleX: picture.extent.width / map.extent.width, y: picture.extent.height / map.extent.height))
            result = blend.outputImage ?? result
        }
        guard let image = CIContext(options: [.cacheIntermediates: false]).createCGImage(
            result, from: picture.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        else { throw AIEditError.noPictureInAnswer }
        return try AIEditor.file(image, type: .jpeg, quality: 0.95)
    }
}
