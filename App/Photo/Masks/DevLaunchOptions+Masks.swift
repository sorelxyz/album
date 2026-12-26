import CoreGraphics
import Foundation
import ImageIO
import RollCore
import RollIngest

/// The states of the masks for pictures (`DevLaunchOptions`).
extension DevLaunchOptions {
    private enum MaskPictureState: String {
        case row, plus, click, brush, linear, radial, selected
    }

    /// `ROLL_DEV_PHOTO_MASK`: puts the open photo into the state. Its things are two ellipses, so that a picture needs no
    /// photo in which something stands out.
    ///
    /// `at:<x>,<y>` (0…1 from the top left) clicks there with the real finder of this system, and makes the thing brighter.
    static func apply(to canvas: MaskCanvasView, _ edit: EditPanelModel, update: @escaping @MainActor () -> Void) {
        #if DEBUG
        if let words = environment["ROLL_DEV_PHOTO_MASK"], words.hasPrefix("at:") {
            let place = words.dropFirst(3).split(separator: ",").compactMap { Double($0) }
            if place.count == 2 { return click(at: CGPoint(x: place[0], y: place[1]), canvas, edit, update: update) }
        }
        guard let state = environment["ROLL_DEV_PHOTO_MASK"].flatMap(MaskPictureState.init) else { return }
        let pointer = canvas.pointer
        pointer.makeFinder = { TwoThings() }
        Task {
            while !edit.isLoaded { try? await Task.sleep(for: .milliseconds(50)) }
            @MainActor func at(_ x: Double, _ y: Double) -> CGPoint { pointer.places?.point(of: CGPoint(x: x, y: y)) ?? .zero }
            @MainActor func draw(_ tool: MaskTool, _ points: [(Double, Double)], ends: Bool = true) {
                if edit.mask.tool != tool { edit.pressTool(tool) }
                update()
                guard let first = points.first, let last = points.last else { return }
                pointer.press(at: at(first.0, first.1))
                for point in points.dropFirst() { pointer.drag(to: at(point.0, point.1)) }
                if ends { pointer.release(at: at(last.0, last.1)) }
            }
            @MainActor func fill() {
                edit.change {
                    $0.masks = [
                        EditMask(parts: [EditMask.Part(.picture(TwoThings.picture(TwoThings.left)))]),
                        EditMask(parts: [EditMask.Part(.linear(LinearEdge(from: CGPoint(x: 0.5, y: 0), to: CGPoint(x: 0.5, y: 0.6))))]),
                    ]
                }
            }
            switch state {
            case .row: fill()
            case .plus:
                fill()
                edit.pressPlus()
            case .click:
                edit.pressPlus()
                update()
                pointer.move(to: at(TwoThings.left.midX, TwoThings.left.midY))
            case .brush:
                edit.pressPlus()
                draw(.brush, [(0.25, 0.4), (0.35, 0.52), (0.5, 0.5)], ends: false)
                edit.mask.isSizing = true
            case .linear:
                edit.pressPlus()
                draw(.linear, [(0.5, 0.25), (0.55, 0.65)])
            case .radial:
                edit.pressPlus()
                draw(.radial, [(0.5, 0.5), (0.7, 0.5)])
                draw(.radial, [(0.5, 0.5 + 0.3), (0.5, 0.7)])
            case .selected:
                fill()
                edit.selectMask(edit.recipe.masks[0].id)
                edit.changeMask {
                    $0.light.exposure = 0.7
                    $0.color.temperature = 25
                }
            }
            update()
        }
        #endif
    }

    #if DEBUG
    private static func click(at place: CGPoint, _ canvas: MaskCanvasView, _ edit: EditPanelModel, update: @escaping @MainActor () -> Void) {
        let pointer = canvas.pointer
        Task {
            while !edit.isLoaded || edit.sourceSize == nil { try? await Task.sleep(for: .milliseconds(50)) }
            edit.pressPlus()
            update()
            guard let point = pointer.places?.point(of: place) else { return }
            pointer.press(at: point)
            pointer.release(at: point)
            await pointer.clicks?.value
            // No picture yet: once more when it is there.
            for _ in 0..<20 where edit.selectedMask == nil && edit.mask.tool == .click {
                try? await Task.sleep(for: .milliseconds(300))
                pointer.press(at: point)
                pointer.release(at: point)
                await pointer.clicks?.value
            }
            edit.changeMask { $0.light.exposure = 1.2 }
            update()
        }
    }
    #endif
}

#if DEBUG
/// Two ellipses stand out in every photo.
private struct TwoThings: ThingFinder {
    static let left = CGRect(x: 0.12, y: 0.25, width: 0.3, height: 0.5)
    static let right = CGRect(x: 0.6, y: 0.35, width: 0.25, height: 0.45)

    let findsAnything = false

    func open(_ photo: CGImage) async throws -> Bool { true }

    func thing(at place: CGPoint) async throws -> MaskPicture? {
        [Self.left, Self.right].first { $0.contains(place) }.map(Self.picture)
    }

    static func picture(_ thing: CGRect) -> MaskPicture {
        let side = 512, data = NSMutableData()
        guard let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return MaskPicture(png: Data()) }
        context.setFillColor(gray: 1, alpha: 1)
        context.fillEllipse(in: CGRect(
            x: thing.minX * 512, y: (1 - thing.maxY) * 512, width: thing.width * 512, height: thing.height * 512))
        if let image = context.makeImage(),
           let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, nil)
            CGImageDestinationFinalize(destination)
        }
        return MaskPicture(png: data as Data)
    }
}
#endif
