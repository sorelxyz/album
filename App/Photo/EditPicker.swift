import AppKit
import RollCore

/// What a click on the photo picks: the place that should be grey, or the colour whose sliders the mixer shows.
enum EditPicker {
    case whiteBalance, mixer

    var help: String {
        switch self {
        case .whiteBalance: "Click something grey or white in the photo"
        case .mixer: "Choose a colour in the photo"
        }
    }
}

extension EditPanelModel {
    /// The importer has no white balance for a place in the photo.
    func has(_ picker: EditPicker) -> Bool { picker == .mixer || whiteBalance != nil }

    /// The picker that has the next click. A mask and crop mode have the photo before it.
    var activePicker: EditPicker? { mask.tool == nil && mask.selected == nil && !holdsPhoto ? picker : nil }

    /// The icon in the panel.
    func toggle(_ picker: EditPicker) {
        guard has(picker) else { return }
        let isOn = activePicker == picker
        leaveModes()
        mask.tool = nil
        self.picker = isOn ? nil : picker
    }

    /// A click on the photo, 0…1 from the top left of what is shown. One that works is enough; else the picker waits for
    /// another one.
    func pick(at point: CGPoint) async {
        guard let picker = activePicker, let size = sourceSize else { return }
        let flushes = flushCount
        switch picker {
        case .whiteBalance:
            let crop = previewRecipe.crop.enabled ? recipe.crop : EditRecipe.Crop()
            let found = await whiteBalance?(crop.photoPlace(ofShown: point, sourceSize: size))
            guard flushCount == flushes, activePicker == picker else { return }
            guard let found else { return tell(.text("Click on something grey or white")) }
            change {
                $0.color.temperature = found.temperature
                $0.color.tint = found.tint
            }
        case .mixer:
            let image = await picture?(recipeBeforeMixer, 512)
            guard flushCount == flushes, activePicker == picker, let image else { return }
            guard let hue = MixerHue(in: image, at: point) else { return tell(.text("This place has no colour")) }
            mixerHue = hue
        }
        self.picker = nil
    }

    /// The colours that the mixer gets: without what the mixer, the look of a preset and the masks do to them.
    private var recipeBeforeMixer: EditRecipe {
        var recipe = previewRecipe
        recipe.reset(.mixer)
        recipe.masks = []
        recipe.preset?.values.mixer = ColourMixer()
        recipe.preset?.values.look = PhotoLook()
        return recipe
    }
}

extension MixerHue {
    /// The colour of a small place in a picture; nil for grey.
    init?(in image: CGImage, at point: CGPoint) {
        let side = 5
        let x = min(max(Int(point.x * Double(image.width)) - side / 2, 0), max(image.width - side, 0))
        let y = min(max(Int(point.y * Double(image.height)) - side / 2, 0), max(image.height - side, 0))
        guard let place = image.cropping(to: CGRect(x: x, y: y, width: side, height: side)),
              let context = CGContext(
                data: nil, width: place.width, height: place.height, bitsPerComponent: 8, bytesPerRow: 4 * place.width,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        context.draw(place, in: CGRect(x: 0, y: 0, width: place.width, height: place.height))
        guard let data = context.data else { return nil }
        let count = place.width * place.height
        let bytes = data.bindMemory(to: UInt8.self, capacity: 4 * count)
        func mean(_ channel: Int) -> Double { (0..<count).reduce(0) { $0 + Double(bytes[4 * $1 + channel]) } / Double(count * 255) }
        self.init(red: mean(0), green: mean(1), blue: mean(2))
    }

    init?(red: Double, green: Double, blue: Double) {
        let most = max(red, green, blue), range = most - min(red, green, blue)
        // Less is as good as grey.
        guard range > 0.055 else { return nil }
        let sixth = most == red ? (green - blue) / range : most == green ? 2 + (blue - red) / range : 4 + (red - green) / range
        let degrees = (sixth * 60 + 360).truncatingRemainder(dividingBy: 360)
        func distance(_ hue: MixerHue) -> Double {
            let distance = abs(hue.degrees - degrees)
            return min(distance, 360 - distance)
        }
        self = MixerHue.allCases.min { distance($0) < distance($1) } ?? .red
    }
}

/// Takes the click of a picker on the photo. Everything else goes on to the views below.
final class PickerView: NSView {
    /// The photo in this view (y down); nil while no picker is on.
    private(set) var photo: CGRect?
    /// The place, 0…1 from the top left of what the photo shows.
    var onPick: ((CGPoint) -> Void)?

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func show(_ photo: CGRect?) {
        guard photo != self.photo else { return }
        self.photo = photo
        window?.invalidateCursorRects(for: self)
    }

    private var target: CGRect? { photo?.intersection(bounds) }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let target, let superview, target.contains(convert(point, from: superview)) else { return nil }
        return self
    }

    override func resetCursorRects() {
        if let target, !target.isEmpty { addCursorRect(target, cursor: .crosshair) }
    }

    // Used here, so that no view below starts something with it.
    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let photo, let target, target.contains(point) else { return }
        onPick?(CGPoint(x: (point.x - photo.minX) / photo.width, y: (point.y - photo.minY) / photo.height))
    }
}
