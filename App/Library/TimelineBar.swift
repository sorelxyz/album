import AppKit
import SwiftUI

/// What the time line shows. The library controller sets it while the grid scrolls.
@MainActor
@Observable
final class TimelineModel {
    var timeline = LibraryTimeline()
    /// The entry of the photos at the top of the view.
    var current = 0
    /// The height of the pointer; nil when it is away.
    var pointer: Double?

    @ObservationIgnored var jump: (Int) -> Void = { _ in }
    /// Scrolls to a part of the grid, 0 to 1.
    @ObservationIgnored var scrub: (Double) -> Void = { _ in }
}

/// The time line at the right edge: years, and months while the pointer is on it. A click jumps to a month, a drag
/// scrolls through everything.
struct TimelineBar: View {
    var model: TimelineModel
    @State private var dragging = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            let height = proxy.size.height
            let labels = model.timeline.labels(height: height, current: model.current, pointer: model.pointer)
            ZStack(alignment: .topTrailing) {
                Color.clear
                ForEach(labels) { label in
                    mark(label)
                        .offset(y: label.y - LibraryTimeline.labelHeight / 2)
                        .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: model.pointer != nil)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): model.pointer = point.y
                case .ended: if !dragging { model.pointer = nil }
                }
            }
            .gesture(DragGesture(minimumDistance: 0).onChanged { drag in
                model.pointer = drag.location.y
                guard abs(drag.translation.height) > 3 || dragging else { return }
                dragging = true
                model.scrub(LibraryTimeline.position(at: drag.location.y, height: height))
            }.onEnded { drag in
                if !dragging, let entry = model.timeline.entry(at: drag.location.y, height: height, labels: labels) {
                    model.jump(entry)
                }
                dragging = false
                if !(0...proxy.size.width).contains(drag.location.x) { model.pointer = nil }
            })
        }
    }

    private func mark(_ label: LibraryTimeline.Label) -> some View {
        HStack(spacing: 6) {
            Text(label.text)
                .font(.system(size: 11.5, weight: label.isCurrent ? .bold : .regular))
                .monospacedDigit()
                .fixedSize()
                .foregroundStyle(label.isCurrent || label.isPointed ? Color.rollInk : .rollMuted)
            Rectangle()
                .fill(label.isCurrent ? Color.rollInk : .rollMuted)
                .frame(width: 8, height: 2)
        }
        .padding(.trailing, 6)
        .frame(height: LibraryTimeline.labelHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(model.timeline.entries.indices.contains(label.id) ? model.timeline.entries[label.id].month.title : "")
        .accessibilityAddTraits(label.isCurrent ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { model.jump(label.id) }
    }
}

/// The host of the time line: the scroll wheel goes on to the grid.
final class TimelineHost: NSHostingView<TimelineBar> {
    weak var scrollView: NSScrollView?

    override func scrollWheel(with event: NSEvent) {
        scrollView?.scrollWheel(with: event)
    }
}
