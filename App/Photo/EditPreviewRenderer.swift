import AppKit
import CoreImage
import Foundation
import Metal
import RollCore
import RollEngine
import RollIngest
import Synchronization

/// Renders the open photo with a recipe on a Metal-backed `CIContext`, at the size the view
/// shows it. It keeps one `EditRenderSource` per photo, so a slider move only runs the filters
/// again (about 16 ms per frame for the 6000 × 4000 RW2 at 2400 px on an M-series Mac).
actor EditPreviewRenderer {
    /// What the panel needs to know about the open photo.
    struct Info: Sendable, Equatable {
        var isRAW: Bool
        var size: CGSize
        var asShotTemperature: Double?
        var asShotTint: Double?
        var supportsLensCorrection: Bool
        /// The enhanced RAW decoder can open the photo. For a small copy: this system has that decoder, and only the
        /// original can say if it takes this camera.
        var supportsEnhanced = false
        /// The small copy of a photo whose original is only in the backup. `size` is the size of the original.
        var isEditingCopy = false
        /// The pixels of that copy on its long edge.
        var pixelLimit: CGFloat?
    }

    /// Why a picture needs the original although a small copy is open.
    enum Need: Hashable, Sendable {
        /// The user zoomed past the pixels of the copy.
        case zoom
        /// The lens correction is off, and the copy has it in its picture.
        case lens
        /// The enhanced decoder is on, and the copy has the picture of the standard one.
        case enhanced
    }

    private var source: EditRenderSource?
    /// Who opened `source`: a photo that was left cannot close the one that is open now.
    private var owner: UUID?
    private let context = EditPreviewRenderer.sharedContext
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    /// One Metal-backed context for every photo view, so the kernels compile once.
    static let sharedContext: CIContext = {
        if let device = MTLCreateSystemDefaultDevice() {
            return CIContext(mtlDevice: device, options: [.cacheIntermediates: true])
        }
        return CIContext()
    }()

    private static let warmedUp = Mutex(false)

    /// Renders `EditRenderer.warmUpImage()` once on `sharedContext`, off the main thread, so the
    /// first photo does not wait for the Core Image kernels to compile. The app calls it at launch.
    nonisolated static func warmUp() {
        let first = warmedUp.withLock { done in
            defer { done = true }
            return !done
        }
        guard first else { return }
        Task.detached(priority: .utility) {
            let image = EditRenderer.warmUpImage()
            _ = sharedContext.createCGImage(
                image, from: image.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
    }

    /// Opens the original or the small copy. Throws when the file is missing or cannot be read, and when the task was
    /// cancelled: a download can end after the user went to the next photo.
    func open(_ file: EditSource, for owner: UUID) throws -> Info {
        try Task.checkCancellation()
        let source = switch file {
        case .original(let url): try EditRenderSource(url: url)
        case .editingCopy(let url): try EditRenderSource(editingCopy: url)
        }
        (self.source, self.owner) = (source, owner)
        // The switches are there with the copy too, and ask for the original: the lens when it is off, "Enhanced" when on.
        var withoutLens = EditRecipe(), enhanced = EditRecipe()
        withoutLens.optics.lensCorrection = false
        enhanced.detail.enhanced = true
        return Info(
            isRAW: source.isRAW, size: source.size, asShotTemperature: source.asShotTemperature,
            asShotTint: source.asShotTint,
            supportsLensCorrection: source.supportsLensCorrection || source.needsOriginal(for: withoutLens),
            supportsEnhanced: source.supportsEnhanced || source.needsOriginal(for: enhanced),
            isEditingCopy: source.isEditingCopy, pixelLimit: source.pixelLimit)
    }

    /// What the open small copy cannot show of this request; nil when it can, and for an original.
    func need(for request: EditPreviewController.Request, owner: UUID) -> Need? {
        guard owner == self.owner, let source, source.isEditingCopy else { return nil }
        if source.needsOriginal(for: request.recipe) {
            var standard = request.recipe
            standard.detail.enhanced = false
            return source.needsOriginal(for: standard) ? .lens : .enhanced
        }
        return request.isZoomed && Self.isPastCopy(
            maxPixel: request.maxPixel, recipe: request.recipe, size: source.size, limit: source.pixelLimit) ? .zoom : nil
    }

    /// True when `maxPixel` for the cropped photo asks for more pixels than a copy with `limit` pixels on the long edge of
    /// the whole photo has. A few percent are not to be seen.
    static func isPastCopy(maxPixel: Int, recipe: EditRecipe, size: CGSize, limit: CGFloat?) -> Bool {
        guard let limit else { return false }
        let shown = recipe.outputSize(sourceSize: size), longEdge = max(shown.width, shown.height)
        guard longEdge > 0, size.width > 0 else { return false }
        return min(1, Double(maxPixel) / longEdge) > Double(limit) / max(size.width, size.height) * 1.05
    }

    func close(for owner: UUID) {
        guard owner == self.owner else { return }
        (source, self.owner) = (nil, nil)
    }

    /// The photo with `recipe`, at most `maxPixel` on the long edge; nil before `open`.
    /// `wholeFrame`: crop mode, the turned and straightened photo without the crop.
    func render(recipe: EditRecipe, maxPixel: Int, wholeFrame: Bool = false, for owner: UUID) -> CGImage? {
        guard owner == self.owner, let source else { return nil }
        let image = source.image(recipe: recipe, maxPixel: maxPixel, wholeFrame: wholeFrame)
        let extent = image.extent.integral
        guard !extent.isEmpty, !extent.isInfinite else { return nil }
        return context.createCGImage(image, from: extent, format: .RGBA8, colorSpace: colorSpace)
    }

    /// The area of a mask, in the shape of `render`: 8 bits of grey, white is in the mask.
    func area(of mask: EditMask, recipe: EditRecipe, maxPixel: Int, wholeFrame: Bool, for owner: UUID) -> CGImage? {
        guard owner == self.owner, let source else { return nil }
        let image = source.area(of: mask, recipe: recipe, maxPixel: maxPixel, wholeFrame: wholeFrame)
        let extent = image.extent.integral
        guard !extent.isEmpty, !extent.isInfinite else { return nil }
        return context.createCGImage(
            image, from: extent, format: .L8, colorSpace: CGColorSpace(name: CGColorSpace.linearGray)!)
    }

    func whiteBalance(greyAt place: CGPoint, recipe: EditRecipe, for owner: UUID) -> EditPreviewController.WhiteBalance? {
        guard owner == self.owner, let source else { return nil }
        return source.whiteBalance(greyAt: place, recipe: recipe, context: context)
            .map { EditPreviewController.WhiteBalance(temperature: $0.temperature, tint: $0.tint) }
    }
}

/// Where `EditPreviewController` gets the frames of one photo.
protocol EditPreviewSource: Sendable {
    /// Opens the photo. Throws when it cannot be read.
    func open() async throws -> EditPreviewRenderer.Info
    func render(recipe: EditRecipe, maxPixel: Int, wholeFrame: Bool) async -> CGImage?
    func close() async
    /// What only the original shows of this request, while a small copy is open.
    func need(for request: EditPreviewController.Request) async -> EditPreviewRenderer.Need?
    /// Opens the original in the place of the small copy; it can come from the backup first.
    func openOriginal() async throws -> EditPreviewRenderer.Info
    /// The area of a mask as `EditPreviewRenderer.area` gives it; nil from a source that has no masks (the importer).
    func area(of mask: EditMask, recipe: EditRecipe, maxPixel: Int, wholeFrame: Bool) async -> CGImage?
    /// The white balance with which a place of the upright, uncropped photo is grey.
    func whiteBalance(greyAt place: CGPoint, recipe: EditRecipe) async -> EditPreviewController.WhiteBalance?
}

extension EditPreviewSource {
    func area(of mask: EditMask, recipe: EditRecipe, maxPixel: Int, wholeFrame: Bool) async -> CGImage? { nil }
    func whiteBalance(greyAt place: CGPoint, recipe: EditRecipe) async -> EditPreviewController.WhiteBalance? { nil }
    func need(for request: EditPreviewController.Request) async -> EditPreviewRenderer.Need? { nil }
    func openOriginal() async throws -> EditPreviewRenderer.Info { try await open() }
}

/// A library photo, rendered in the app: the original when it is on this Mac, else its small copy.
private struct LocalPreviewSource: EditPreviewSource {
    let id = UUID()
    let renderer: EditPreviewRenderer
    let file: @Sendable () async throws -> EditSource
    let original: @Sendable () async throws -> URL

    func open() async throws -> EditPreviewRenderer.Info {
        try await renderer.open(try await file(), for: id)
    }
    func need(for request: EditPreviewController.Request) async -> EditPreviewRenderer.Need? {
        await renderer.need(for: request, owner: id)
    }
    func openOriginal() async throws -> EditPreviewRenderer.Info {
        try await renderer.open(.original(try await original()), for: id)
    }
    func render(recipe: EditRecipe, maxPixel: Int, wholeFrame: Bool) async -> CGImage? {
        await renderer.render(recipe: recipe, maxPixel: maxPixel, wholeFrame: wholeFrame, for: id)
    }
    func area(of mask: EditMask, recipe: EditRecipe, maxPixel: Int, wholeFrame: Bool) async -> CGImage? {
        await renderer.area(of: mask, recipe: recipe, maxPixel: maxPixel, wholeFrame: wholeFrame, for: id)
    }
    func whiteBalance(greyAt place: CGPoint, recipe: EditRecipe) async -> EditPreviewController.WhiteBalance? {
        await renderer.whiteBalance(greyAt: place, recipe: recipe, for: id)
    }
    func close() async { await renderer.close(for: id) }
}

/// Drives the renders of a one-up photo view: one render at a time, and only the newest
/// request runs after it (frames that fell behind are skipped).
@MainActor
final class EditPreviewController {
    enum SourceState: Equatable {
        case loading
        case ready(EditPreviewRenderer.Info)
        case unavailable(String)
    }

    struct WhiteBalance: Equatable, Sendable {
        var temperature: Double
        var tint: Double
    }

    struct Request: Equatable {
        var recipe: EditRecipe
        var maxPixel: Int
        /// Crop mode: the whole turned photo, without the crop (`EditRenderSource.image`).
        var wholeFrame = false
        /// The user looks closer than the whole photo. Only this gets the original for its pixels: a photo that is shown
        /// whole never downloads anything.
        var isZoomed = false
    }

    /// The original that a small copy cannot stand in for.
    enum OriginalState: Equatable {
        case notNeeded
        /// On its way from the backup.
        case coming
        /// In the words of the engine. The small copy stays open.
        case failed(EditPreviewRenderer.Need, String)
    }

    private let renderer = EditPreviewRenderer()
    /// The open photo; nil when closed.
    private var key: String?
    private var source: (any EditPreviewSource)?
    /// Changes with each `open` and `close`: a task of an earlier photo then touches nothing.
    private var generation = 0
    private var openTask: Task<Void, Never>?
    private var renderTask: Task<Void, Never>?
    private var pending: Request?
    /// The request that `renderTask` works on.
    private var rendering: Request?
    private var lastRendered: Request?
    /// The last frame has fewer pixels than the original would give, because a small copy is open.
    private(set) var isShortOfPixels = false
    /// The open photo.
    private var info: EditPreviewRenderer.Info?
    private var ready: Bool { info != nil }
    private var originalTask: Task<Void, Never>?
    /// The original did not come: the next try waits in here, and no request starts one meanwhile.
    private var retryTask: Task<Void, Never>?
    private var failures = 0
    /// The first pause before the next try.
    var retry: Duration
    /// The original is on its way, or the next try for it waits.
    var isGettingOriginal: Bool { originalTask != nil || retryTask != nil }
    private static let longestRetry = 20

    /// Called with each new state of the photo.
    var onSource: ((SourceState) -> Void)?
    /// Called when a small copy is open and something needs the original.
    var onOriginal: ((OriginalState) -> Void)?
    /// Called with each rendered frame, and whether it is a whole-frame (crop mode) render.
    var onImage: ((CGImage, Bool) -> Void)?
    /// Called with the time of each render, for the log.
    var onTiming: ((Duration) -> Void)?

    init(retry: Duration = .seconds(30)) { self.retry = retry }

    /// Opens a photo of the library: its original when it is on this Mac, else its small copy, with the original as soon as
    /// something needs it.
    func open(assetID: Int64, engine: any RollEngineAPI) {
        open(
            assetID: assetID, file: { try await engine.editSourceURL(assetID: assetID) },
            original: { try await engine.originalURL(assetID: assetID) })
    }

    func open(
        assetID: Int64, file: @escaping @Sendable () async throws -> EditSource,
        original: @escaping @Sendable () async throws -> URL
    ) {
        open(key: "asset-\(assetID)", source: LocalPreviewSource(renderer: renderer, file: file, original: original))
    }

    /// Opens a photo; nothing when it is already the open one.
    func open(key: String, source: any EditPreviewSource) {
        guard key != self.key else { return }
        reset()
        self.key = key
        self.source = source
        let generation = generation
        onSource?(.loading)
        openTask = Task { [weak self] in
            let state: SourceState
            do {
                state = .ready(try await source.open())
            } catch {
                await source.close()
                state = .unavailable(error is EditRendererError ? "The file could not be read." : error.localizedDescription)
            }
            guard let self, !Task.isCancelled, self.generation == generation else { return }
            if case .ready(let info) = state { self.info = info }
            onSource?(state)
            startNext()
        }
    }

    /// Stops rendering (the view shows a video or closes).
    func close() {
        let source = source
        reset()
        if let source { Task { await source.close() } }
    }

    private func reset() {
        generation += 1
        key = nil
        source = nil
        openTask?.cancel()
        // The engine stops a download that nobody else waits for.
        originalTask?.cancel()
        originalTask = nil
        retryTask?.cancel()
        retryTask = nil
        failures = 0
        renderTask?.cancel()
        renderTask = nil
        pending = nil
        rendering = nil
        lastRendered = nil
        info = nil
        isShortOfPixels = false
    }

    /// Asks for a frame. Equal requests in a row render once, also while that frame renders: a
    /// pinch or a pan asks with each event.
    func request(_ request: Request) {
        if request == (rendering ?? lastRendered) {
            pending = nil
            return
        }
        pending = request
        startNext()
    }

    /// One picture of the open photo, beside the frames for the screen ("Auto" looks at it).
    func picture(_ recipe: EditRecipe, maxPixel: Int) async -> CGImage? {
        guard ready, let source else { return nil }
        return await source.render(recipe: recipe, maxPixel: maxPixel, wholeFrame: false)
    }

    /// The area of a mask of the open photo, in the shape of the frame that `recipe` gives.
    func area(of mask: EditMask, recipe: EditRecipe, maxPixel: Int, wholeFrame: Bool = false) async -> CGImage? {
        guard ready, let source else { return nil }
        return await source.area(of: mask, recipe: recipe, maxPixel: maxPixel, wholeFrame: wholeFrame)
    }

    func whiteBalance(greyAt place: CGPoint, recipe: EditRecipe) async -> WhiteBalance? {
        guard ready, let source else { return nil }
        return await source.whiteBalance(greyAt: place, recipe: recipe)
    }

    private func startNext() {
        guard ready, renderTask == nil, let request = pending, let source else { return }
        pending = nil
        rendering = request
        let generation = generation
        renderTask = Task { [weak self] in
            if let need = await source.need(for: request) { self?.getOriginal(for: need, source, generation) }
            let start = ContinuousClock.now
            let image = await source.render(
                recipe: request.recipe, maxPixel: request.maxPixel, wholeFrame: request.wholeFrame)
            let elapsed = ContinuousClock.now - start
            guard let self, self.generation == generation else { return }
            renderTask = nil
            rendering = nil
            if let image {
                lastRendered = request
                isShortOfPixels = info.map {
                    EditPreviewRenderer.isPastCopy(
                        maxPixel: request.maxPixel, recipe: request.recipe, size: $0.size, limit: $0.isEditingCopy ? $0.pixelLimit : nil)
                } ?? false
                onTiming?(elapsed)
                onImage?(image, request.wholeFrame)
            }
            startNext()
        }
    }

    // MARK: The original

    /// Gets the original once; the small copy shows until it is there.
    private func getOriginal(for need: EditPreviewRenderer.Need, _ source: any EditPreviewSource, _ generation: Int) {
        guard self.generation == generation, originalTask == nil, retryTask == nil else { return }
        onOriginal?(.coming)
        originalTask = Task { [weak self] in
            let result: Result<EditPreviewRenderer.Info, any Error>
            do { result = .success(try await source.openOriginal()) } catch { result = .failure(error) }
            guard let self, self.generation == generation, !Task.isCancelled else { return }
            originalTask = nil
            switch result {
            case .success(let info):
                self.info = info
                failures = 0
                onOriginal?(.notNeeded)
                onSource?(.ready(info))
                // The same picture again, now from the original.
                let last = pending ?? rendering ?? lastRendered
                (rendering, lastRendered) = (nil, nil)
                if let last { pending = last }
                startNext()
            case .failure(let error):
                tryAgainLater(source, generation)
                onOriginal?(.failed(need, error.localizedDescription))
            }
        }
    }

    /// The network can come back while the user looks at the soft picture and touches nothing. Each pause is twice as long as
    /// the one before, up to ten minutes.
    private func tryAgainLater(_ source: any EditPreviewSource, _ generation: Int) {
        let pause = retry * min(1 << min(failures, 10), Self.longestRetry)
        failures += 1
        retryTask = Task { [weak self] in
            guard (try? await Task.sleep(for: pause)) != nil, let self, self.generation == generation else { return }
            retryTask = nil
            guard let request = pending ?? rendering ?? lastRendered, let need = await source.need(for: request) else { return }
            getOriginal(for: need, source, generation)
        }
    }
}

extension EditPreviewController {
    /// The frame a one-up view needs now: the current recipe at the size the photo is shown, or
    /// large enough to be sharp at the zoom. In crop mode it is the whole turned photo; the crop
    /// itself is the overlay's, so a drag of the crop frame renders nothing new. While a slider
    /// moves, a zoomed photo renders at its Fit size, so the frames keep up.
    static func request(
        for edit: EditPanelModel, source: SourceState, zoom: PhotoZoom, viewSize: CGSize, backingScale: CGFloat
    ) -> Request {
        var recipe = edit.previewRecipe
        let wholeFrame = edit.isCropping
        if wholeFrame {
            recipe.crop.rect = .full
            recipe.crop.aspect = .original
            recipe.crop.orientation = nil
        }
        var maxPixel = fitMaxPixel(
            recipe: recipe, wholeFrame: wholeFrame, source: source, viewSize: viewSize, backingScale: backingScale)
        let isZoomed = !zoom.isFit && !edit.isAdjusting && !wholeFrame
        if isZoomed { maxPixel = max(maxPixel, zoom.sharpLongEdgePixels) }
        return Request(recipe: recipe, maxPixel: maxPixel, wholeFrame: wholeFrame, isZoomed: isZoomed)
    }

    /// The long edge, in pixels, of the rendered photo (cropped, or the whole turned photo in crop
    /// mode) fitted into the view.
    private static func fitMaxPixel(
        recipe: EditRecipe, wholeFrame: Bool, source: SourceState, viewSize: CGSize, backingScale: CGFloat
    ) -> Int {
        guard case .ready(let info) = source, info.size.width > 0, info.size.height > 0,
              viewSize.width > 0, viewSize.height > 0
        else { return max(512, Int(max(viewSize.width, viewSize.height) * backingScale)) }
        let crop = recipe.crop.enabled ? recipe.crop : EditRecipe.Crop()
        let size = wholeFrame ? crop.turnedSize(sourceSize: info.size) : recipe.outputSize(sourceSize: info.size)
        guard size.width > 0, size.height > 0 else { return 512 }
        let fit = min(viewSize.width / size.width, viewSize.height / size.height)
        let pixels = max(size.width, size.height) * fit * backingScale
        // Round up to 64 px steps, so a small window resize does not render again.
        return max(256, Int((pixels / 64).rounded(.up)) * 64)
    }

    /// The full size of the shown photo for the zoom: the recipe's output once the original is
    /// open; before that the shape of `image` with `longEdge` pixels on its long side.
    static func contentSize(
        for edit: EditPanelModel?, source: SourceState, image: CGImage?, longEdge: Int
    ) -> CGSize? {
        if let edit, case .ready(let info) = source { return edit.previewRecipe.outputSize(sourceSize: info.size) }
        guard let image else { return nil }
        let factor = Double(max(longEdge, image.width, image.height)) / Double(max(image.width, image.height, 1))
        return CGSize(width: Double(image.width) * factor, height: Double(image.height) * factor)
    }
}
