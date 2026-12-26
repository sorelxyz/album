import AppKit

/// The row height of the library, kept between launches.
enum LibraryZoom {
    static let key = "libraryRowHeight"

    static func clamp(_ height: Double) -> Double {
        min(max(height, Theme.rowHeightRange.lowerBound), Theme.rowHeightRange.upperBound)
    }

    static func load(from defaults: UserDefaults = .standard) -> Double {
        let kept = defaults.double(forKey: key)
        return kept > 0 ? clamp(kept) : Theme.rowHeightDefault
    }

    static func save(_ height: Double, to defaults: UserDefaults) {
        defaults.set(clamp(height), forKey: key)
    }
}

extension LibraryViewController {
    struct PinchState {
        /// The photo under the pointer. It stays there.
        var anchor: Anchor?
        var startHeight: Double
        /// When the last layout ended, and how long it took.
        var last = ContinuousClock.now
        var cost = Duration.zero
    }

    /// One step in (+1) or out (−1), around the middle of the visible area.
    func zoom(by step: Int) {
        let height = LibraryZoom.clamp(layout.rowHeight * (step > 0 ? Theme.zoomStep : 1 / Theme.zoomStep))
        guard height != layout.rowHeight else { return }
        applyRowHeight(height, anchor: anchorAtViewportCentre())
        keepRowHeight()
    }

    func applyRowHeight(_ height: Double, anchor: Anchor?) {
        layout.rowHeight = height
        place(keeping: anchor)
        guard pinch == nil else { return }
        // Bigger tiles need sharper pictures.
        for case let cell as PhotoCell in gridView.visibleItems() {
            guard let item = gridView.indexPath(for: cell)?.item else { continue }
            cell.load(environment.thumbnails, pixelSize: pixelSize(of: item))
        }
    }

    private func keepRowHeight() {
        environment.libraryRowHeight = layout.rowHeight
        LibraryZoom.save(layout.rowHeight, to: zoomStore)
    }

    /// The rows grow and shrink with the fingers.
    @objc func handlePinch(_ recognizer: NSMagnificationGestureRecognizer) {
        switch recognizer.state {
        case .began:
            pinch = PinchState(
                anchor: anchor(at: recognizer.location(in: gridView)), startHeight: layout.rowHeight)
        case .changed:
            guard let pinch else { return }
            // A very large library takes longer than a frame: skip the steps in between.
            guard pinch.last.duration(to: .now) >= pinch.cost else { return }
            let start = ContinuousClock.now
            applyRowHeight(LibraryZoom.clamp(pinch.startHeight * (1 + recognizer.magnification)), anchor: pinch.anchor)
            self.pinch?.last = .now
            self.pinch?.cost = start.duration(to: .now)
        case .ended, .cancelled, .failed:
            guard let pinch else { return }
            self.pinch = nil
            applyRowHeight(LibraryZoom.clamp(pinch.startHeight * (1 + recognizer.magnification)), anchor: pinch.anchor)
            keepRowHeight()
        default:
            break
        }
    }
}
