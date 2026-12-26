import AppKit
import Observation
import RollCore
import RollEngine
import RollIngest

/// A page that has photos to save. File > Save as JPG (⌘E) goes to the first one in the responder chain.
@MainActor
@objc protocol SavesAsJPG {
    func saveAsJPG(_ sender: Any?)
}

/// "Save as JPG" for one or more photos: the size, the folder, the location, and the work itself.
///
/// The choices are remembered. The originals are only read; a file that is there already is never overwritten. A save
/// goes on when its panel closes, and a message says how it ended.
@MainActor
@Observable
final class ExportModel {
    enum Size: String, CaseIterable, Sendable {
        case full, large, medium, small, custom

        /// Nil: the photo's own size, or the user's.
        var longEdge: Int? {
            switch self {
            case .large: 3840
            case .medium: 2048
            case .small: 1080
            case .full, .custom: nil
            }
        }

        var title: String {
            switch self {
            case .full: "Full size"
            case .large: "Large"
            case .medium: "Medium"
            case .small: "Small"
            case .custom: "Custom"
            }
        }
    }

    struct Photo: Sendable, Equatable, Identifiable {
        var id: Int64
        var name: String
        /// Upright, before the crop; nil when the catalog does not know it.
        var size: CGSize?
        var recipe = EditRecipe()
        /// The original is on this Mac.
        var isLocal: Bool

        /// The pixels of its JPG.
        func pixels(longEdge: Int?) -> CGSize? {
            size.map { PhotoExporter.pixelSize(sourceSize: $0, recipe: recipe, longEdge: longEdge) }
        }
    }

    /// Where the photos come from.
    struct Source: Sendable {
        /// Gets the original from the cloud when it is not on this Mac.
        var original: @Sendable (Int64) async throws -> URL
        var edit: @Sendable (Int64) async throws -> EditRecipe?
    }

    enum Work: Equatable {
        case saving, copying
    }

    let assetIDs: [Int64]
    /// What is saved; after a save where some failed, only those.
    private(set) var photos: [Photo] = []
    private(set) var videoCount = 0
    private(set) var isLoaded = false
    private(set) var work: Work?
    /// How many photos the running work has made, and of how many.
    private(set) var progress = (done: 0, total: 0)
    /// The original of the photo that is saved now comes from the backup.
    private(set) var isGettingOriginal = false
    private(set) var errorText: String?

    @ObservationIgnored private let catalog: Catalog
    @ObservationIgnored private let source: Source
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let toasts: ToastCenter
    @ObservationIgnored private let pasteboard: NSPasteboard
    /// The files of the last "Copy": the clipboard names them.
    @ObservationIgnored private let copies: URL
    @ObservationIgnored private var copyFolder: URL?
    /// The edit of an open photo, which can be newer than the saved one.
    @ObservationIgnored private let openEdit: @MainActor (Int64) -> EditRecipe?
    @ObservationIgnored private let done: @MainActor () -> Void
    @ObservationIgnored private var workTask: Task<Void, Never>?
    @ObservationIgnored private var measureTask: Task<Void, Never>?
    @ObservationIgnored private var isOnScreen = true
    /// The photos that are measured stay open.
    @ObservationIgnored private var exporters: [Int64: PhotoExporter] = [:]
    /// Bytes by photo, by long edge (0 is the full size).
    private var measured: [Int64: [Int: Int]] = [:]

    init(
        assetIDs: [Int64], catalog: Catalog, source: Source, toasts: ToastCenter, defaults: UserDefaults? = .standard,
        pasteboard: NSPasteboard = .general, copies: URL = ExportModel.copiesFolder,
        openEdit: @escaping @MainActor (Int64) -> EditRecipe? = { _ in nil }, done: @escaping @MainActor () -> Void = {}
    ) {
        self.assetIDs = assetIDs
        self.catalog = catalog
        self.source = source
        self.toasts = toasts
        self.defaults = defaults
        self.pasteboard = pasteboard
        self.copies = copies
        self.openEdit = openEdit
        self.done = done
        chosenSize = defaults?.string(forKey: Self.sizeKey).flatMap(Size.init) ?? .medium
        let edge = defaults?.integer(forKey: Self.edgeKey) ?? 0
        customEdge = edge >= Self.smallestEdge ? edge : 1600
        keepsLocation = defaults?.bool(forKey: Self.locationKey) ?? false
        folder = defaults?.string(forKey: Self.folderKey).map { URL(filePath: $0, directoryHint: .isDirectory) }
            .flatMap { Self.isFolder($0) ? $0 : nil } ?? Self.usualFolders[0]
    }

    /// For the photos of the library. `done` runs after a save or a copy where nothing failed: close the panel there.
    convenience init(
        assetIDs: [Int64], environment: AppEnvironment, openEdit: @escaping @MainActor (Int64) -> EditRecipe? = { _ in nil },
        done: @escaping @MainActor () -> Void
    ) {
        let engine = environment.engine
        self.init(
            assetIDs: assetIDs, catalog: environment.catalog,
            source: Source(
                original: { try await engine.originalURL(assetID: $0) }, edit: { try await engine.edit(assetID: $0) }),
            toasts: environment.toasts, defaults: DevLaunchOptions.remembersExport ? .standard : nil, openEdit: openEdit,
            done: done)
    }

    static let sizeKey = "exportSize"
    static let edgeKey = "exportLongEdge"
    static let locationKey = "exportKeepsLocation"
    static let folderKey = "exportFolder"
    static let smallestEdge = 16

    /// Of this app only: a development build does not take the files of the installed one.
    nonisolated static var copiesFolder: URL {
        FileManager.default.temporaryDirectory
            .appending(path: "\(Bundle.main.bundleIdentifier ?? "Album").copied", directoryHint: .isDirectory)
    }

    // MARK: Choices

    private var chosenSize: Size
    /// The long edge of "Custom", as typed.
    private(set) var customEdge: Int
    var keepsLocation: Bool {
        didSet { defaults?.set(keepsLocation, forKey: Self.locationKey) }
    }
    var folder: URL {
        didSet { defaults?.set(folder.path, forKey: Self.folderKey) }
    }

    /// The chosen size. A remembered one that is larger than the photo is the full size.
    var size: Size {
        get { sizes.contains(chosenSize) ? chosenSize : .full }
        set {
            chosenSize = newValue
            defaults?.set(newValue.rawValue, forKey: Self.sizeKey)
            measure()
        }
    }

    /// Without the ones that would make no photo smaller.
    var sizes: [Size] {
        guard let largest = largestEdge else { return Size.allCases }
        return Size.allCases.filter { $0.longEdge.map { $0 < largest } ?? true }
    }

    /// The long edge of the largest photo, with its crop.
    private var largestEdge: Int? {
        photos.compactMap { photo in photo.pixels(longEdge: nil).map { Int(max($0.width, $0.height)) } }.max()
    }

    /// Nil: the photo's own size. A photo is never made larger.
    func longEdge(_ size: Size) -> Int? {
        guard size == .custom else { return size.longEdge }
        return min(max(customEdge, Self.smallestEdge), max(largestEdge ?? .max, Self.smallestEdge))
    }

    /// The next size, for a click on the word in the headline.
    func nextSize() {
        let sizes = sizes.filter { $0 != .custom }
        let index = sizes.firstIndex(of: size).map { ($0 + 1) % sizes.count } ?? 0
        size = sizes[index]
    }

    func setCustom(longEdge: Int) {
        customEdge = max(0, min(longEdge, 100_000))
        if customEdge >= Self.smallestEdge { defaults?.set(customEdge, forKey: Self.edgeKey) }
        chosenSize = .custom
        defaults?.set(Size.custom.rawValue, forKey: Self.sizeKey)
        measure(after: .milliseconds(500))
    }

    /// One side of a single photo; the other one follows.
    func setCustom(width: Int? = nil, height: Int? = nil) {
        guard let full = photos.first?.pixels(longEdge: nil), full.width > 0, full.height > 0 else { return }
        let scale: Double = width.map { Double($0) / full.width } ?? height.map { Double($0) / full.height } ?? 1
        setCustom(longEdge: Int((max(full.width, full.height) * scale).rounded()))
    }

    /// Downloads first: it is also where a folder that is gone falls back to.
    static let usualFolders: [URL] = [.downloadsDirectory, .picturesDirectory, .desktopDirectory]
        .flatMap { FileManager.default.urls(for: $0, in: .userDomainMask).prefix(1) }

    private static func isFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
    }

    // MARK: Words

    var sentence: [HeadlineText.Part] {
        Self.sentence(count: photos.count, size: size, longEdge: longEdge(size), folder: folder.lastPathComponent, keepsLocation: keepsLocation)
    }

    /// "Save this photo as a medium JPG in Downloads, without the location." The size and the folder are links, in this
    /// order. No line ends with "a" or "in".
    static func sentence(
        count: Int, size: Size, longEdge: Int?, folder: String, keepsLocation: Bool
    ) -> [HeadlineText.Part] {
        let word = switch size {
        case .full: "full-size"
        case .custom: "\(longEdge ?? 0)\u{A0}px"
        default: size.title.lowercased()
        }
        let article = size == .custom ? Self.article(longEdge ?? 0) : "a"
        var parts: [HeadlineText.Part] = count == 1
            ? [.init(text: "Save this photo as\u{A0}\(article)\u{A0}")]
            : [.init(text: "Save \(count.formatted()) photos as\u{A0}")]
        parts.append(.init(text: word, isFilled: true, isLink: size != .custom))
        parts.append(.init(text: count == 1 ? " JPG in\u{A0}" : " JPGs in\u{A0}"))
        parts.append(.init(text: folder.count > 22 ? folder.prefix(20) + "…" : folder, isFilled: true, isLink: true))
        parts.append(.init(text: ", \(keepsLocation ? "with" : "without") the\u{A0}location."))
        return parts
    }

    /// "an 800 px JPG", "an 1100" (eleven hundred), but "a 1080" and "a 110".
    static func article(_ number: Int) -> String {
        let digits = String(number)
        if digits.hasPrefix("8") { return "an" }
        return (digits.hasPrefix("11") || digits.hasPrefix("18")) && digits.count != 3 ? "an" : "a"
    }

    /// Under the name of a size: "2048 × 1365", or "2048 on the long side" for several photos.
    func pixelText(_ size: Size) -> String {
        if size == .custom, self.size != .custom { return "Write your own size" }
        guard photos.count == 1 else { return longEdge(size).map { "\($0) on the long side" } ?? "Every pixel" }
        guard let pixels = photos[0].pixels(longEdge: longEdge(size)) else {
            return longEdge(size).map { "\($0) on the long side" } ?? "Every pixel"
        }
        return "\(Int(pixels.width)) × \(Int(pixels.height))"
    }

    /// The pixels of "Custom" for one photo.
    var customPixels: CGSize? { photos.count == 1 ? photos[0].pixels(longEdge: longEdge(.custom)) : nil }

    /// "1.5 MB" of a file that was made to see its size; "about 18 MB" from a few of several photos.
    func fileSizeText(_ size: Size) -> String? {
        if size == .custom, self.size != .custom { return nil }
        let edge = longEdge(size) ?? 0
        if photos.count == 1 {
            return measured[photos[0].id]?[edge].map { Formats.bytes(Int64($0)) }
        }
        var bytes = 0.0, pixels = 0.0, all = 0.0
        for photo in photos {
            // A photo without a known size counts as a usual one.
            let count: Double = photo.pixels(longEdge: edge == 0 ? nil : edge).map { $0.width * $0.height }
                ?? (edge == 0 ? 2.4e7 : Double(edge * edge) * 2 / 3)
            all += count
            if let made = measured[photo.id]?[edge] {
                bytes += Double(made)
                pixels += count
            }
        }
        return pixels > 0 ? "about \(Formats.bytes(Self.rounded(bytes / pixels * all)))" : nil
    }

    /// Two digits: "about 40 MB" says how sure it is.
    static func rounded(_ bytes: Double) -> Int64 {
        guard bytes >= 10 else { return Int64(max(0, bytes)) }
        let unit = pow(10, floor(log10(bytes)) - 1)
        return Int64((bytes / unit).rounded() * unit)
    }

    var videoText: String? {
        guard videoCount > 0, isLoaded else { return nil }
        if photos.isEmpty { return "A video cannot be saved as JPG" }
        return videoCount == 1 ? "The video stays out" : "The \(videoCount.formatted()) videos stay out"
    }

    var progressText: String {
        if isGettingOriginal, progress.total == 1 { return "Getting the original" }
        let word = work == .copying ? "Copying" : "Saving"
        return progress.total > 1 ? "\(word) \(min(progress.done + 1, progress.total)) of \(progress.total)" : word
    }

    // MARK: Photos

    var canStart: Bool { work == nil && !photos.isEmpty }

    func load() async {
        guard !isLoaded else { return }
        let catalog = catalog, ids = assetIDs
        let (photos, videos) = await Task.detached(priority: .userInitiated) {
            var photos: [Photo] = [], videos = 0
            for id in ids {
                guard let asset = try? catalog.asset(id: id) else { continue }
                guard asset.kind == .photo else {
                    videos += 1
                    continue
                }
                let size: CGSize? = if let width = asset.pixelWidth, let height = asset.pixelHeight, width > 0, height > 0 {
                    CGSize(width: width, height: height)
                } else {
                    nil
                }
                photos.append(Photo(
                    id: id, name: asset.originalName, size: size, recipe: (try? catalog.edit(assetID: id)) ?? EditRecipe(),
                    isLocal: asset.localPath != nil))
            }
            return (photos, videos)
        }.value
        guard !isLoaded else { return }
        self.photos = photos
        videoCount = videos
        isLoaded = true
        editChanged()
        measure()
    }

    /// The open photo has another edit now.
    func editChanged() {
        var changed = false
        for index in photos.indices {
            guard let recipe = openEdit(photos[index].id), recipe != photos[index].recipe else { continue }
            photos[index].recipe = recipe
            measured[photos[index].id] = nil
            changed = true
        }
        if changed { measure(after: .milliseconds(500)) }
    }

    /// The panel is gone. A save that runs goes on.
    func close() {
        isOnScreen = false
        measureTask?.cancel()
        measureTask = nil
        if work == nil { exporters = [:] }
    }

    // MARK: File sizes

    /// Makes the files in the background to see how large they are, the small ones first: of one photo, or of three of
    /// several. Only of originals that are on this Mac: nothing is downloaded for a number.
    private func measure(after delay: Duration = .milliseconds(150)) {
        measureTask?.cancel()
        guard isLoaded, isOnScreen, work == nil, !photos.isEmpty else { return }
        measureTask = Task(priority: .utility) { [weak self] in
            guard (try? await Task.sleep(for: delay)) != nil, let self else { return }
            for photo in Self.samples(photos) {
                guard !Task.isCancelled, let exporter = try? await exporter(photo.id) else { continue }
                // The file knows its size better than the catalog.
                if let index = photos.firstIndex(where: { $0.id == photo.id }), photos[index].size != exporter.sourceSize {
                    photos[index].size = exporter.sourceSize
                }
                let edges = Set(sizes.filter { $0 != .custom || size == .custom }.map { longEdge($0) ?? 0 })
                for edge in edges.sorted(by: { ($0 == 0 ? .max : $0) < ($1 == 0 ? .max : $1) }) {
                    guard !Task.isCancelled else { return }
                    guard measured[photo.id]?[edge] == nil else { continue }
                    let data = try? await exporter.jpeg(
                        recipe: photo.recipe, longEdge: edge == 0 ? nil : edge, keepsLocation: keepsLocation)
                    guard !Task.isCancelled else { return }
                    if let data { measured[photo.id, default: [:]][edge] = data.count }
                }
            }
        }
    }

    static func samples(_ photos: [Photo]) -> [Photo] {
        let local = photos.filter(\.isLocal)
        guard local.count > 3 else { return local }
        return [local[0], local[local.count / 2], local[local.count - 1]]
    }

    private func exporter(_ id: Int64) async throws -> PhotoExporter {
        if let open = exporters[id] { return open }
        let exporter = try await Self.open(id, source)
        if isOnScreen { exporters[id] = exporter }
        return exporter
    }

    private nonisolated static func open(_ id: Int64, _ source: Source) async throws -> PhotoExporter {
        try PhotoExporter(url: try await source.original(id))
    }

    // MARK: Save and Copy

    func save() {
        let folder = folder
        start(.saving) { data, name in try PhotoExporter.write(data, originalName: name, in: folder) }
    }

    func copy() {
        guard canStart else { return }
        // A folder for each copy: the clipboard still names the files of the last one until this one is done.
        let folder = copies.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        copyFolder = folder
        start(.copying) { data, name in
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return try PhotoExporter.write(data, originalName: name, in: folder)
        }
    }

    /// Leaves only the files that the clipboard names. The folder is the app's own.
    private func tidyCopies(keepingNew isDone: Bool) {
        guard let copyFolder else { return }
        self.copyFolder = nil
        guard isDone else {
            try? FileManager.default.removeItem(at: copyFolder)
            return
        }
        let all = (try? FileManager.default.contentsOfDirectory(at: copies, includingPropertiesForKeys: nil)) ?? []
        for old in all where old.lastPathComponent != copyFolder.lastPathComponent {
            try? FileManager.default.removeItem(at: old)
        }
    }

    /// Stops after the photo that is made now; the files that are saved already stay.
    func cancel() {
        workTask?.cancel()
    }

    /// For tests: the running work is over.
    func settle() async {
        await workTask?.value
        await measureTask?.value
    }

    private func start(_ work: Work, write: @escaping @Sendable (Data, String) throws -> URL) {
        guard canStart else { return }
        measureTask?.cancel()
        editChanged()
        self.work = work
        errorText = nil
        let photos = photos, longEdge = longEdge(size), keepsLocation = keepsLocation, source = source, folder = folder
        progress = (0, photos.count)
        // The task keeps the model: a save goes on without its panel.
        workTask = Task {
            var files: [URL] = [], failed: [(photo: Photo, error: any Error)] = []
            for photo in photos {
                if Task.isCancelled { break }
                do {
                    // The edit as it is now, never one from before.
                    let recipe = if let open = openEdit(photo.id) { open } else { try await source.edit(photo.id) ?? EditRecipe() }
                    isGettingOriginal = !photo.isLocal && exporters[photo.id] == nil
                    defer { isGettingOriginal = false }
                    let exporter = if let open = exporters[photo.id] { open } else { try await Self.open(photo.id, source) }
                    isGettingOriginal = false
                    let data = try await exporter.jpeg(recipe: recipe, longEdge: longEdge, keepsLocation: keepsLocation)
                    files.append(try await Self.write(data, photo.name, write))
                } catch {
                    if Task.isCancelled { break }
                    failed.append((photo, error))
                }
                progress.done += 1
            }
            finish(work, files: files, failed: failed, isCancelled: Task.isCancelled, folder: folder)
        }
    }

    /// Off the main thread: a disk can be slow.
    private nonisolated static func write(
        _ data: Data, _ name: String, _ write: @Sendable (Data, String) throws -> URL
    ) async throws -> URL {
        try write(data, name)
    }

    private func finish(
        _ work: Work, files: [URL], failed: [(photo: Photo, error: any Error)], isCancelled: Bool, folder: URL
    ) {
        self.work = nil
        workTask = nil
        if !isOnScreen { exporters = [:] }
        let place = folder.lastPathComponent
        // A copy is all or nothing: nobody sees what is missing on the clipboard.
        if work == .copying, !failed.isEmpty || isCancelled {
            tidyCopies(keepingNew: false)
            if !isCancelled { fail(failed, of: files.count + failed.count, work, place) }
            measure()
            return
        }
        switch work {
        case .saving where !files.isEmpty:
            let all = files.count + failed.count
            let text = if isCancelled {
                "Stopped. \(Formats.count(files.count, "photo")) saved in \(place)"
            } else if all == 1 {
                "Saved in \(place)"
            } else if failed.isEmpty {
                "\(files.count.formatted()) photos saved in \(place)"
            } else {
                "\(files.count.formatted()) of \(all.formatted()) photos saved in \(place)"
            }
            toasts.show(text, action: ToastCenter.Action(title: "Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting(files)
            })
        case .copying:
            putOnPasteboard(files)
            tidyCopies(keepingNew: true)
            toasts.show(
                files.count == 1 ? "Copied. Paste it in Messages or Mail"
                    : "\(files.count.formatted()) photos copied. Paste them in Messages or Mail")
        case .saving:
            break
        }
        guard failed.isEmpty else { return fail(failed, of: files.count + failed.count, work, place) }
        guard !isCancelled else { return measure() }
        if isOnScreen { done() }
    }

    /// The panel stays, with the photos that are left, so that a second try does not save the others again.
    private func fail(_ failed: [(photo: Photo, error: any Error)], of all: Int, _ work: Work, _ place: String) {
        guard let first = failed.first else { return }
        let reason = Self.reason(first.error, folder: place)
        let verb = work == .copying ? "copied" : "saved"
        errorText = all == 1
            ? "The photo could not be \(verb). \(reason)"
            : "\(Formats.count(failed.count, "photo")) could not be \(verb), the first is \(PhotoTitle.name(first.photo.name)). \(reason)"
        if work == .saving { photos = failed.map(\.photo) }
        // Nobody sees the panel: the message says it. After a part was saved the message is there already.
        if !isOnScreen, failed.count == all || work == .copying {
            toasts.show(all == 1 ? "\(PhotoTitle.name(first.photo.name)) could not be \(verb)" : "The photos could not be \(verb)")
        }
        measure()
    }

    static func reason(_ error: any Error, folder: String) -> String {
        if let error = error as? CocoaError, error.userInfo[NSFilePathErrorKey] != nil {
            switch error.code {
            case .fileWriteOutOfSpace: return "The disk is full."
            case .fileWriteNoPermission, .fileWriteVolumeReadOnly: return "Album cannot write in \(folder)."
            case .fileNoSuchFile: return "The folder \(folder) is not there any more."
            default: break
            }
        }
        if error is EditRendererError { return "Its original cannot be opened." }
        return error.localizedDescription
    }

    /// A file for each photo, with its name; one photo is there as a picture too, for programs that take no files.
    private func putOnPasteboard(_ files: [URL]) {
        let items = files.map { url in
            let item = NSPasteboardItem()
            if files.count == 1, let data = try? Data(contentsOf: url) {
                item.setData(data, forType: NSPasteboard.PasteboardType("public.jpeg"))
            }
            item.setString(url.absoluteString, forType: .fileURL)
            return item
        }
        pasteboard.clearContents()
        pasteboard.writeObjects(items)
    }
}
