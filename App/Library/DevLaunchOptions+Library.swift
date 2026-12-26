import AppKit
import RollEngine

// MARK: - Motions of the library and the photo page

extension DevLaunchOptions {
    /// `ROLL_DEV_STEPS`: does the steps one after the other, two seconds after the launch.
    static func runSteps(in window: NSWindow, _ app: AppEnvironment) {
        guard let steps = environment["ROLL_DEV_STEPS"]?.split(separator: ",").map(String.init) else { return }
        Task {
            try? await Task.sleep(for: .seconds(2))
            var pictures = 0
            for step in steps {
                let parts = step.split(separator: ":"), number = parts.count > 1 ? Double(parts[1]) ?? 0 : 0
                let library: LibraryViewController? = find(window.contentView), photo: PhotoViewController? = find(window.contentView)
                let tile = library.flatMap { $0.content.assets.indices.contains(Int(number)) ? $0.content.assets[Int(number)] : nil }
                switch parts.first {
                case "wait": try? await Task.sleep(for: .seconds(number))
                case "open": if let tile { library?.gridClicked(tile, onCheck: false, modifiers: []) }
                case "choose": if let tile { library?.gridClicked(tile, onCheck: true, modifiers: []) }
                case "heart": if let tile { library?.setFavourite([tile], !tile.isFavourite) }
                case "delete": if let photo { _ = photo.handle(.delete) } else { _ = library?.gridKey(.delete) }
                case "esc": if let photo { _ = photo.handle(.escape) } else { _ = library?.gridKey(.escape) }
                case "f": _ = photo?.handle(.favourite)
                case "right": _ = photo?.handle(.right)
                case "left": _ = photo?.handle(.left)
                case "undo": app.toasts.undo()
                case "picture":
                    pictures += 1
                    if let path = environment["ROLL_DEV_PICTURE"] { draw(window, to: "\(path.dropLast(4))-\(pictures).png") }
                default: break
                }
            }
        }
    }

    /// The page of this kind in the window.
    private static func find<Page: NSViewController>(_ view: NSView?) -> Page? {
        guard let view else { return nil }
        if let page = view.nextResponder as? Page { return page }
        for child in view.subviews { if let page: Page = find(child) { return page } }
        return nil
    }

    /// The window as it is on the screen now, in the middle of its motions. `takePicture` draws where the layers will be.
    private static func draw(_ window: NSWindow, to path: String) {
        CATransaction.flush()
        guard let view = window.contentView?.superview, let layer = view.layer?.presentation(),
              let picture = view.bitmapImageRepForCachingDisplay(in: view.bounds),
              let context = NSGraphicsContext(bitmapImageRep: picture)?.cgContext
        else { return }
        layer.render(in: context)
        try? picture.representation(using: .png, properties: [:])?.write(to: URL(filePath: path))
    }
}
