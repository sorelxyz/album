import CoreGraphics

extension EditRecipe.Crop {
    /// The place in the upright, uncropped photo that is shown at `point`, both 0…1 from the top left. `wholeFrame`: the
    /// turned photo without the crop is shown (crop mode). It can be outside of 0…1 where the photo does not reach.
    public func photoPlace(ofShown point: CGPoint, sourceSize: CGSize, wholeFrame: Bool = false) -> CGPoint {
        guard sourceSize.width > 0, sourceSize.height > 0 else { return point }
        let frame = turnedSize(sourceSize: sourceSize)
        let shown = wholeFrame ? CGRect(origin: .zero, size: frame) : pixelRect(sourceSize: sourceSize)
        let onFrame = CGPoint(x: shown.minX + point.x * shown.width, y: shown.minY + point.y * shown.height)
        let turned = angle == 0 && vertical == 0 && horizontal == 0
            ? onFrame : geometry(sourceSize: sourceSize).photoPoint(ofFrame: onFrame)
        let width = sourceSize.width, height = sourceSize.height
        var upright: CGPoint
        switch quarterTurns {
        case 1: upright = CGPoint(x: turned.y, y: height - turned.x)
        case 2: upright = CGPoint(x: width - turned.x, y: height - turned.y)
        case 3: upright = CGPoint(x: width - turned.y, y: turned.x)
        default: upright = turned
        }
        if flipped { upright.x = width - upright.x }
        return CGPoint(x: upright.x / width, y: upright.y / height)
    }

    /// The other way round.
    public func shownPlace(ofPhoto place: CGPoint, sourceSize: CGSize, wholeFrame: Bool = false) -> CGPoint {
        guard sourceSize.width > 0, sourceSize.height > 0 else { return place }
        let width = sourceSize.width, height = sourceSize.height
        var upright = CGPoint(x: place.x * width, y: place.y * height)
        if flipped { upright.x = width - upright.x }
        let turned: CGPoint
        switch quarterTurns {
        case 1: turned = CGPoint(x: height - upright.y, y: upright.x)
        case 2: turned = CGPoint(x: width - upright.x, y: height - upright.y)
        case 3: turned = CGPoint(x: upright.y, y: width - upright.x)
        default: turned = upright
        }
        let onFrame = angle == 0 && vertical == 0 && horizontal == 0
            ? turned : geometry(sourceSize: sourceSize).framePoint(ofPhoto: turned)
        let frame = turnedSize(sourceSize: sourceSize)
        let shown = wholeFrame ? CGRect(origin: .zero, size: frame) : pixelRect(sourceSize: sourceSize)
        guard shown.width > 0, shown.height > 0 else { return place }
        return CGPoint(x: (onFrame.x - shown.minX) / shown.width, y: (onFrame.y - shown.minY) / shown.height)
    }
}
