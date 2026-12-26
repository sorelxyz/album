import CoreGraphics
import Foundation

/// The zoom of a photo in a one-up view: the pure geometry of trackpad zoom.
///
/// - Coordinates are flipped (y down), in points for the view and in pixels of the full-resolution
///   photo (`contentSize`) for the photo.
/// - `scale` is points per photo pixel. Fit shows the whole photo; 100 % (`actualScale`) is one
///   photo pixel per screen pixel at the display's backing scale; the limit is 400 %. Never below Fit.
/// - The photo cannot be panned off the view: a side larger than the view keeps its edges outside
///   the view, a smaller side stays centred.
struct PhotoZoom: Equatable {
    /// The most zoom, as a multiple of 100 %.
    static let maxActualMultiple: CGFloat = 4

    private(set) var contentSize: CGSize
    private(set) var viewSize: CGSize
    private(set) var backingScale: CGFloat
    /// Points per photo pixel.
    private(set) var scale: CGFloat = 0
    /// The photo pixel at the centre of the view.
    private(set) var center: CGPoint = .zero
    /// True at Fit; a resize of the view keeps Fit.
    private(set) var isFit = true
    /// The view point of the last zoom.
    private var lastPoint: CGPoint = .zero

    init(contentSize: CGSize, viewSize: CGSize, backingScale: CGFloat) {
        self.contentSize = contentSize
        self.viewSize = viewSize
        self.backingScale = backingScale > 0 ? backingScale : 1
        fit()
    }

    /// True when there is a photo and a view to zoom in.
    var canZoom: Bool {
        contentSize.width > 0 && contentSize.height > 0 && viewSize.width > 0 && viewSize.height > 0
    }

    /// The scale that shows the whole photo.
    var fitScale: CGFloat {
        guard canZoom else { return 0 }
        return min(viewSize.width / contentSize.width, viewSize.height / contentSize.height)
    }

    /// 100 %: one photo pixel per screen pixel.
    var actualScale: CGFloat { 1 / backingScale }

    /// 400 %, or Fit for a photo so small that Fit is larger.
    var maxScale: CGFloat { max(fitScale, actualScale * Self.maxActualMultiple) }

    /// The zoom in percent of 100 %.
    var percent: Double { Double(scale / actualScale * 100) }

    /// Where the photo is drawn, in view coordinates.
    var imageFrame: CGRect {
        guard canZoom else { return .zero }
        return CGRect(
            x: viewSize.width / 2 - center.x * scale, y: viewSize.height / 2 - center.y * scale,
            width: contentSize.width * scale, height: contentSize.height * scale)
    }

    /// The photo pixel under a view point.
    func imagePoint(at viewPoint: CGPoint) -> CGPoint {
        guard scale > 0 else { return .zero }
        return CGPoint(
            x: center.x + (viewPoint.x - viewSize.width / 2) / scale,
            y: center.y + (viewPoint.y - viewSize.height / 2) / scale)
    }

    // MARK: Changes

    mutating func fit() {
        isFit = true
        lastPoint = .zero
        scale = fitScale
        center = CGPoint(x: contentSize.width / 2, y: contentSize.height / 2)
    }

    /// A new view size: Fit stays Fit; a zoom keeps its scale and its edges clamp.
    mutating func setViewSize(_ size: CGSize) {
        guard size != viewSize else { return }
        viewSize = size
        if isFit || !canZoom || scale <= fitScale {
            fit()
        } else {
            scale = min(scale, maxScale)
            clampCenter()
        }
    }

    mutating func setBackingScale(_ backing: CGFloat) {
        guard backing > 0, backing != backingScale else { return }
        backingScale = backing
        if !isFit { zoom(to: scale, around: CGPoint(x: viewSize.width / 2, y: viewSize.height / 2)) }
    }

    /// A new photo size. A photo of the same shape (the original's size after a preview's) keeps
    /// what the view shows, except that 100 % stays 100 %, around the last zoom point; another shape (a new crop) goes back to Fit.
    mutating func setContentSize(_ size: CGSize) {
        guard size != contentSize else { return }
        let old = contentSize
        let wasActual = !isFit && abs(percent - 100) < 0.01
        contentSize = size
        guard !isFit, old.width > 0, old.height > 0, size.width > 0, size.height > 0,
              abs(size.width / size.height - old.width / old.height) <= 0.005 * (old.width / old.height)
        else { return fit() }
        let factor = size.width / old.width
        scale /= factor
        center = CGPoint(x: center.x * factor, y: center.y * size.height / old.height)
        if wasActual {
            zoom(to: actualScale, around: lastPoint)
        } else if scale <= fitScale {
            fit()
        } else {
            scale = min(scale, maxScale)
            clampCenter()
        }
    }

    /// Zooms to `newScale` (clamped from Fit to the limit), keeping the photo pixel under `viewPoint` there.
    mutating func zoom(to newScale: CGFloat, around viewPoint: CGPoint) {
        guard canZoom else { return fit() }
        let target = min(max(newScale, fitScale), maxScale)
        guard target > fitScale * 1.0001 else { return fit() }
        let anchor = imagePoint(at: viewPoint)
        lastPoint = viewPoint
        scale = target
        isFit = false
        center = CGPoint(
            x: anchor.x - (viewPoint.x - viewSize.width / 2) / scale,
            y: anchor.y - (viewPoint.y - viewSize.height / 2) / scale)
        clampCenter()
    }

    /// Pinch: multiplies the scale by `factor` around `viewPoint`.
    mutating func zoom(by factor: CGFloat, around viewPoint: CGPoint) {
        guard factor > 0 else { return }
        zoom(to: scale * factor, around: viewPoint)
    }

    /// Two-finger scroll: moves the photo by `delta` points (clamped at its edges).
    mutating func pan(by delta: CGSize) {
        guard !isFit, scale > 0 else { return }
        center.x -= delta.width / scale
        center.y -= delta.height / scale
        clampCenter()
    }

    /// Smart zoom: Fit ↔ 100 % at `viewPoint`.
    mutating func toggle(at viewPoint: CGPoint) {
        if isFit {
            zoom(to: max(actualScale, fitScale), around: viewPoint)
        } else {
            fit()
        }
    }

    private mutating func clampCenter() {
        center.x = Self.clamp(center.x, content: contentSize.width, visible: viewSize.width / scale)
        center.y = Self.clamp(center.y, content: contentSize.height, visible: viewSize.height / scale)
    }

    private static func clamp(_ value: CGFloat, content: CGFloat, visible: CGFloat) -> CGFloat {
        guard content > visible else { return content / 2 }
        return min(max(value, visible / 2), content - visible / 2)
    }

    // MARK: Sharpness

    /// The long edge, in pixels, of a render that fills the view at Fit.
    var fitLongEdgePixels: Int {
        Int((max(contentSize.width, contentSize.height) * fitScale * backingScale).rounded())
    }

    /// The long edge, in pixels, of a render that is sharp at the current zoom: the Fit render, or
    /// the next power-of-two multiple of it (so a pinch asks for few renders), at most the full size.
    var sharpLongEdgePixels: Int {
        let full = Int(max(contentSize.width, contentSize.height).rounded())
        let fitEdge = fitLongEdgePixels
        guard canZoom, !isFit, fitEdge > 0 else { return min(fitEdge, full) }
        let needed = Double(max(contentSize.width, contentSize.height) * scale * backingScale)
        let ratio = needed / Double(fitEdge)
        guard ratio > 1.001 else { return min(fitEdge, full) }
        let step = pow(2, ceil(log2(ratio)))
        return min(full, Int(Double(fitEdge) * step))
    }
}
