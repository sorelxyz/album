import AppKit
import RollCore
import RollEngine

/// One tile of the library grid: the photo fills the tile (square corners). A favourite has a heart at the bottom right,
/// an AI edit a star at the bottom left, a video its length at the bottom right, and a file that is not on this Mac a
/// cloud. A photo whose backup is not complete has a small white dot at the bottom left. A group of similar photos has its
/// number at the top right. Without a picture the tile says its date, and why the file is not here. The pointer brings the
/// round check at the top left and the outline of a heart; a chosen photo is a little smaller on `fill`, with an ink check.
final class PhotoCell: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("PhotoCell")

    /// The check is this far from the corner and this big; a click in the corner around it counts.
    static let checkFrame = CGRect(x: 8, y: 8, width: 22, height: 22)
    static let checkTarget = CGRect(x: 0, y: 0, width: 38, height: 38)
    /// The round target of the heart; its icon is 18 pt.
    static let heartSide: CGFloat = 26
    /// The number of a group: a circle, or a capsule for two digits.
    static let numberHeight: CGFloat = 26
    private static let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
    private static let durationFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)

    /// Where the heart is in a tile: in the corner, or beside the length of a video (above it in a very narrow tile).
    static func heartFrame(in size: CGSize, duration: String) -> CGRect {
        var frame = CGRect(
            x: size.width - heartSide - 4, y: size.height - heartSide - 3, width: heartSide, height: heartSide)
        guard !duration.isEmpty else { return frame }
        let words = (duration as NSString).size(withAttributes: [.font: durationFont]).width.rounded(.up)
        if frame.minX - words - 8 >= 2 { frame.origin.x -= words + 8 } else { frame.origin.y -= 19 }
        return frame
    }

    /// Where the number of a group is in a tile: at the height of the check.
    static func numberFrame(in size: CGSize, count: Int) -> CGRect {
        let words = (count.formatted() as NSString).size(withAttributes: [.font: numberFont]).width.rounded(.up)
        let width = max(numberHeight, words + 14)
        return CGRect(x: size.width - width - 6, y: 6, width: width, height: numberHeight)
    }

    /// The white dot of a photo that is not safe yet, with a dark edge of 1 pt around it.
    static let dotSide: CGFloat = 8

    /// Where the dot is in a tile: at the bottom left, or beside the star of an AI edit.
    static func dotFrame(in size: CGSize, besideStar: Bool) -> CGRect {
        CGRect(x: besideStar ? 31 : 11, y: size.height - dotSide - (besideStar ? 12 : 11), width: dotSide, height: dotSide)
    }

    static func duration(_ asset: Asset) -> String {
        asset.kind == .video ? asset.durationSeconds.map(Formats.duration) ?? "" : ""
    }

    private let imageLayer = CALayer()
    private let dot = CALayer()
    private let duration = NSTextField(labelWithString: "")
    /// In the place of a picture that did not come back yet.
    private let words = NSTextField(wrappingLabelWithString: "")
    private let cloud = NSImageView()
    private let star = NSImageView()
    private var heart: HeartView?
    private var check: CheckView?
    private var numberView: NumberView?
    /// The cloud stands beside the number.
    private var cloudEdge: NSLayoutConstraint?
    /// The marks stay on the photo when it gets smaller.
    private var marks: [NSLayoutConstraint] = []
    private var loadTask: Task<Void, Never>?
    private var tier = 0
    private(set) var contentHash: String?

    /// What a press by VoiceOver does (open), and its other actions (choose, the heart).
    var onPress: (() -> Void)?
    var onChoose: (() -> Void)?
    var onHeart: (() -> Void)?
    var onNumber: (() -> Void)?

    private(set) var look = Look()
    /// The number of the group that this photo stands for, or whose first photo it is.
    private(set) var number: LibraryGroups.Number?
    private(set) var isFavourite = false

    /// How the tile stands in the grid.
    struct Look: Equatable {
        var isChosen = false
        /// The part under the pointer.
        var pointer: GridHit.Part?
        /// The pointer brings a heart. Not while photos are chosen: a click there chooses.
        var offersHeart = true
        /// Held down long enough: a drag takes this photo.
        var isHeld = false
    }

    override func loadView() {
        let root = TileView()
        root.wantsLayer = true
        root.layer?.masksToBounds = true
        imageLayer.contentsGravity = .resizeAspectFill
        imageLayer.masksToBounds = true
        root.layer?.addSublayer(imageLayer)
        // The edge is a dark disc behind the white one.
        let white = CALayer()
        dot.bounds = CGRect(x: 0, y: 0, width: Self.dotSide + 2, height: Self.dotSide + 2)
        white.frame = dot.bounds.insetBy(dx: 1, dy: 1)
        dot.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        white.backgroundColor = .white
        for disc in [dot, white] { disc.cornerRadius = disc.bounds.width / 2 }
        dot.addSublayer(white)
        dot.opacity = 0
        root.layer?.addSublayer(dot)

        duration.font = Self.durationFont
        duration.textColor = .white
        for (view, glyph) in [(cloud, Glyph.cloud), (star, .star)] {
            view.image = glyph.nsImage
            view.imageScaling = .scaleProportionallyUpOrDown
            view.contentTintColor = .white
        }
        words.font = .systemFont(ofSize: 12)
        words.textColor = Theme.muted
        words.alignment = .center
        words.isSelectable = false
        words.isHidden = true
        words.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        words.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(words)
        NSLayoutConstraint.activate([
            words.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            words.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            words.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -12),
        ])
        for view in [duration, cloud, star] {
            view.shadow = .onPhoto
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        marks = [
            duration.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8),
            duration.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -7),
            root.leadingAnchor.constraint(equalTo: star.leadingAnchor, constant: -7),
            star.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -7),
        ]
        let cloudEdge = cloud.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -8)
        self.cloudEdge = cloudEdge
        NSLayoutConstraint.activate(marks + [
            star.widthAnchor.constraint(equalToConstant: 18),
            star.heightAnchor.constraint(equalToConstant: 18),
            cloud.topAnchor.constraint(equalTo: root.topAnchor, constant: 7),
            cloudEdge,
            cloud.widthAnchor.constraint(equalToConstant: 17),
            cloud.heightAnchor.constraint(equalToConstant: 17),
        ])
        root.onLayout = { [weak self] in self?.placeImage(animated: false) }
        root.onPress = { [weak self] in self?.onPress?() }
        root.onChoose = { [weak self] in self?.onChoose?() }
        root.onHeart = { [weak self] in self?.onHeart?() }
        root.onNumber = { [weak self] in self?.onNumber?() }
        view = root
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        loadTask?.cancel()
        loadTask = nil
        contentHash = nil
        imageLayer.contents = nil
        showWords(false)
        isFavourite = false
        show(Look(), animated: false)
        show(number: nil)
        show(dot: false, animated: false)
        isAway = false
    }

    // MARK: Photo

    /// Shows a photo. `pixelSize` is the long edge of the tile in pixels; `waits` is why its file cannot come now.
    /// `isAway`: see `say`.
    func configure(
        asset: Asset, loader: ThumbnailLoader, pixelSize: CGFloat, waits: WaitingPhoto.Reason? = nil, isAway: Bool = false
    ) {
        say(asset, waits: waits, isAway: isAway)
        showWords(false)
        duration.stringValue = Self.duration(asset)
        star.isHidden = !asset.isAIEdit
        mark(asset)
        contentHash = asset.contentHash
        imageLayer.contents = nil
        load(loader, pixelSize: pixelSize)
    }

    /// What the tile says while it has no picture. It shows only then. The cloud says that a click opens the file from the
    /// backup: neither its original nor a small copy is on this Mac (`isAway`), and a backup place can have it.
    func say(_ asset: Asset, waits: WaitingPhoto.Reason?, isAway: Bool) {
        cloud.isHidden = !isAway || waits == .missing || waits == .neverUploaded
        words.stringValue = asset.localPath == nil ? Self.words(asset, waits: waits) : ""
        (view as? TileView)?.waits = asset.localPath == nil ? waits.map(RecoveryTexts.shortReason) : nil
    }

    /// The words of a tile without a picture; nil: it shows a picture, or nothing yet.
    var placeholder: String? { words.isHidden ? nil : words.stringValue }

    /// "12 May 2026", and "Missing" under it. For a tile without a picture.
    static func words(_ asset: Asset, waits: WaitingPhoto.Reason?) -> String {
        let day = Formats.date(asset.captureDate, pattern: "d MMM yyyy", offsetSeconds: asset.timeZoneOffsetSeconds)
        return [day, waits.map(RecoveryTexts.shortReason)].compactMap(\.self).joined(separator: "\n")
    }

    var showsCloud: Bool { !cloud.isHidden }

    /// The heart changed. It `pops` when the user makes a favourite.
    func mark(_ asset: Asset, pops: Bool = false) {
        let isNew = asset.isFavourite && !isFavourite
        isFavourite = asset.isFavourite
        (view as? TileView)?.asset = asset
        showHeart()
        placeHeart()
        if pops, isNew { heart?.pop() }
    }

    /// The photo as it is shown now, and where in the tile.
    var shownPicture: (image: CGImage, frame: CGRect)? {
        guard let contents = imageLayer.contents, CFGetTypeID(contents as CFTypeRef) == CGImage.typeID else { return nil }
        return (contents as! CGImage, imageLayer.frame)
    }

    /// The photo is on its way between this tile and its page (`PhotoFlight`): the tile is a hole. A mask without anything in
    /// it, because the collection view sets the opacity itself.
    var isAway = false {
        didSet { if isAway != oldValue { view.layer?.mask = isAway ? CALayer() : nil } }
    }

    /// After a zoom the tile may need a sharper picture. It keeps the one it has until that is here.
    func load(_ loader: ThumbnailLoader, pixelSize: CGFloat) {
        guard let hash = contentHash else { return }
        let wanted = ThumbnailLoader.tier(forPixels: pixelSize)
        guard imageLayer.contents == nil || wanted > tier else { return }
        tier = wanted
        loadTask?.cancel()
        if let image = loader.cachedImage(hash: hash, tier: wanted) {
            setImage(image, animated: false)
            return
        }
        let isEmpty = imageLayer.contents == nil
        loadTask = Task { [weak self] in
            let image = await loader.image(hash: hash, tier: wanted)
            guard let self, !Task.isCancelled, self.contentHash == hash else { return }
            guard let image else {
                self.showWords(isEmpty && !self.words.stringValue.isEmpty)
                return
            }
            self.setImage(image, animated: isEmpty)
        }
    }

    /// The same photo with other thumbnails (an edit): the tile keeps its picture until the new one is here.
    func refresh(_ loader: ThumbnailLoader) {
        guard let hash = contentHash, tier > 0 else { return }
        let wanted = tier
        if let image = loader.cachedImage(hash: hash, tier: wanted) {
            if (imageLayer.contents as AnyObject?) !== image { setImage(image, animated: false) }
            return
        }
        loadTask?.cancel()
        loadTask = Task { [weak self] in
            let image = await loader.image(hash: hash, tier: wanted)
            guard let self, !Task.isCancelled, contentHash == hash else { return }
            if let image {
                setImage(image, animated: false)
            } else {
                showWords(imageLayer.contents == nil && !words.stringValue.isEmpty)
            }
        }
    }

    private func setImage(_ image: CGImage?, animated: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(!animated)
        imageLayer.contents = image
        CATransaction.commit()
        if image != nil { showWords(false) }
    }

    /// The white marks are for a photo; on the fill they are as grey as the words.
    private func showWords(_ shows: Bool) {
        words.isHidden = !shows
        duration.textColor = shows ? Theme.muted : .white
        cloud.contentTintColor = shows ? Theme.muted : .white
        for mark in [duration, cloud] { mark.shadow = shows ? nil : .onPhoto }
    }

    // MARK: Chosen and pointer

    func show(_ new: Look, animated: Bool) {
        guard new != look else { return }
        let old = look
        look = new
        view.setAccessibilitySelected(new.isChosen)
        let showsCheck = new.isChosen || new.pointer != nil
        if showsCheck {
            if check == nil {
                let made = CheckView(frame: Self.checkFrame)
                view.addSubview(made)
                check = made
            }
            check?.show(chosen: new.isChosen, isOver: new.pointer == .check)
        }
        check?.isHidden = !showsCheck
        if let number { numberView?.show(number, isOver: new.pointer == .number) }
        showHeart()
        if new.isChosen != old.isChosen || new.isHeld != old.isHeld { placeImage(animated: animated) }
    }

    /// White on black for a closed group, black on white for an open one.
    func show(number new: LibraryGroups.Number?) {
        guard new != number else { return }
        number = new
        (view as? TileView)?.number = new
        if new != nil, numberView == nil {
            let made = NumberView(font: Self.numberFont)
            view.addSubview(made)
            numberView = made
        }
        numberView?.isHidden = new == nil
        if let new { numberView?.show(new, isOver: look.pointer == .number) }
        placeNumber()
    }

    /// The backup of this photo is not complete.
    private(set) var hasDot = false

    func show(dot shows: Bool, animated: Bool) {
        guard shows != hasDot else { return }
        hasDot = shows
        (view as? TileView)?.isNotSafe = shows
        placeDot()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.opacity = shows ? 1 : 0
        CATransaction.commit()
        guard animated else { return }
        let motion = shows ? Motion.appear : .vanish
        dot.add(motion.layer("opacity", from: shows ? 0 : 1, to: shows ? 1 : 0), forKey: "dot")
    }

    private func placeDot() {
        let frame = Self.dotFrame(in: view.bounds.size, besideStar: !star.isHidden).offsetBy(dx: inset, dy: -inset)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        dot.position = CGPoint(x: frame.midX, y: frame.midY)
        CATransaction.commit()
    }

    private func placeNumber() {
        let frame = number.map { Self.numberFrame(in: view.bounds.size, count: $0.count) }
        if let frame { numberView?.frame = frame.offsetBy(dx: -inset, dy: inset) }
        cloudEdge?.constant = frame.map { $0.minX - view.bounds.width - inset - 6 } ?? -8
    }

    private func showHeart() {
        let shows = isFavourite || (look.pointer != nil && look.offersHeart)
        if shows, heart == nil {
            let made = HeartView(frame: CGRect(x: 0, y: 0, width: Self.heartSide, height: Self.heartSide))
            view.addSubview(made)
            heart = made
            placeHeart()
        }
        heart?.isHidden = !shows
        heart?.show(filled: isFavourite, isOver: look.pointer == .heart)
    }

    /// The photo is this much smaller than the tile.
    private var inset: CGFloat {
        look.isChosen ? min(10, view.bounds.height * 0.07) : look.isHeld ? min(5, view.bounds.height * 0.035) : 0
    }

    private func placeHeart() {
        heart?.frame = Self.heartFrame(in: view.bounds.size, duration: duration.stringValue).offsetBy(dx: -inset, dy: -inset)
    }

    private func placeImage(animated: Bool) {
        let inset = inset
        for (mark, distance) in zip(marks, [8, 7, 7, 7] as [CGFloat]) { mark.constant = -distance - inset }
        placeHeart()
        placeNumber()
        placeDot()
        CATransaction.begin()
        CATransaction.setDisableActions(!animated || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        CATransaction.setAnimationDuration(0.15)
        imageLayer.frame = view.bounds.insetBy(dx: inset, dy: inset)
        CATransaction.commit()
    }
}

private extension NSShadow {
    /// For white marks: without the soft dark edge they are lost on a bright sky.
    static var onPhoto: NSShadow {
        let shadow = NSShadow()
        shadow.shadowColor = .black.withAlphaComponent(0.6)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = .zero
        return shadow
    }
}

/// The heart on a photo: filled for a favourite, an outline under the pointer. A dark disc when the pointer is on it.
private final class HeartView: NSView {
    private let icon = NSImageView()
    private var isOver = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = frame.width / 2
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.contentTintColor = .white
        icon.shadow = .onPhoto
        icon.frame = bounds.insetBy(dx: 4, dy: 4)
        addSubview(icon)
        setAccessibilityElement(false)
        icon.setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func show(filled: Bool, isOver: Bool) {
        icon.image = (filled ? Glyph.heartFilled : .heart).nsImage
        self.isOver = isOver
        needsDisplay = true
    }

    /// Grows from small to its size, around its middle, and a little over it.
    func pop() {
        guard let layer, !Motion.isReduced else { return }
        let middle = CGPoint(x: bounds.width * (0.5 - layer.anchorPoint.x), y: bounds.height * (0.5 - layer.anchorPoint.y))
        let small = CATransform3DTranslate(
            CATransform3DScale(CATransform3DMakeTranslation(middle.x, middle.y, 0), 0.35, 0.35, 1), -middle.x, -middle.y, 0)
        layer.add(
            Motion.toss.layer("transform", from: NSValue(caTransform3D: small), to: NSValue(caTransform3D: CATransform3DIdentity)),
            forKey: "pop")
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = isOver ? NSColor.black.withAlphaComponent(0.35).cgColor : nil
    }
}

/// How many photos the group of a tile has. A click opens or closes it.
private final class NumberView: NSView {
    private let label = NSTextField(labelWithString: "")
    private var isOpen = false
    private var isOver = false

    init(font: NSFont) {
        super.init(frame: .zero)
        wantsLayer = true
        label.font = font
        label.alignment = .center
        addSubview(label)
        setAccessibilityElement(false)
        label.setAccessibilityElement(false)
        label.cell?.setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func show(_ number: LibraryGroups.Number, isOver: Bool) {
        label.stringValue = number.count.formatted()
        label.textColor = number.isOpen ? .black : .white
        toolTip = number.action
        (isOpen, self.isOver) = (number.isOpen, isOver)
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        let height = label.intrinsicContentSize.height
        label.frame = CGRect(x: 0, y: (bounds.height - height) / 2, width: bounds.width, height: height)
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = isOpen
            ? NSColor.white.withAlphaComponent(isOver ? 0.85 : 1).cgColor : NSColor.black.withAlphaComponent(isOver ? 0.7 : 0.5).cgColor
    }
}

/// The round check: ink when the photo is chosen; else a dark disc, darker when the pointer is on it. The white tick
/// always shows: without it the disc is lost on a dark photo.
private final class CheckView: NSView {
    private let tick = NSImageView()
    private var chosen = false
    private var isOver = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = frame.width / 2
        tick.image = Glyph.tick.nsImage
        tick.imageScaling = .scaleProportionallyUpOrDown
        tick.frame = bounds.insetBy(dx: 4, dy: 4)
        addSubview(tick)
        setAccessibilityElement(false)
        tick.setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func show(chosen: Bool, isOver: Bool) {
        self.chosen = chosen
        self.isOver = isOver
        tick.contentTintColor = chosen ? Theme.onInk : .white
        needsDisplay = true
    }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = chosen ? Theme.ink.cgColor : NSColor.black.withAlphaComponent(isOver ? 0.7 : 0.35).cgColor
        }
    }
}

/// The root view of a tile: the flat fill, and what VoiceOver says and does.
private final class TileView: NSView {
    var asset: Asset?
    /// Why its file is not here, for VoiceOver.
    var waits: String?
    var number: LibraryGroups.Number?
    /// The dot, for VoiceOver.
    var isNotSafe = false
    var onLayout: (() -> Void)?
    var onPress: (() -> Void)?
    var onChoose: (() -> Void)?
    var onHeart: (() -> Void)?
    var onNumber: (() -> Void)?

    override var isFlipped: Bool { true }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.fill.cgColor
        }
    }

    override func layout() {
        super.layout()
        onLayout?()
    }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? {
        asset.map { asset in
            [LibraryWords.spoken(asset), waits?.lowercased(), isNotSafe ? "not backed up yet" : nil]
                .compactMap(\.self).joined(separator: ", ")
        }
    }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return onPress != nil
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        func action(_ name: String, _ run: (() -> Void)?) -> NSAccessibilityCustomAction {
            NSAccessibilityCustomAction(name: name) {
                run?()
                return run != nil
            }
        }
        return [
            action(isAccessibilitySelected() ? "Leave out" : "Choose", onChoose),
            action(LibraryWords.heart(isFavourite: asset?.isFavourite == true), onHeart),
        ] + (number.map { [action($0.action, onNumber)] } ?? [])
    }
}
