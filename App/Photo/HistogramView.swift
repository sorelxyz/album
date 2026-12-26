import RollCore
import RollIngest
import SwiftUI

/// A part of the histogram, and the slider that a drag there moves.
enum HistogramZone: CaseIterable {
    case blacks, shadows, exposure, highlights, whites

    /// From where to where of the width.
    var part: Range<Double> {
        switch self {
        case .blacks: 0..<0.1
        case .shadows: 0.1..<0.3
        case .exposure: 0.3..<0.7
        case .highlights: 0.7..<0.9
        case .whites: 0.9..<1
        }
    }

    static func at(_ x: Double) -> HistogramZone {
        allCases.first { x < $0.part.upperBound } ?? .whites
    }

    var title: String {
        switch self {
        case .blacks: "Blacks"
        case .shadows: "Shadows"
        case .exposure: "Exposure"
        case .highlights: "Highlights"
        case .whites: "Whites"
        }
    }

    var keyPath: WritableKeyPath<EditRecipe, Double> {
        switch self {
        case .blacks: \.light.blacks
        case .shadows: \.light.shadows
        case .exposure: \.light.exposure
        case .highlights: \.light.highlights
        case .whites: \.light.whites
        }
    }

    /// The slider after a drag of so many points: 100 of them are 50, or one stop of exposure.
    fileprivate func value(from start: Double, movedBy points: Double) -> Double {
        let isExposure = self == .exposure
        let range = isExposure ? EditRecipe.exposureRange : EditRecipe.signedRange
        let moved = isExposure ? (start * 100 + points).rounded() / 100 : (start + points / 2).rounded()
        return min(max(moved, range.lowerBound), range.upperBound)
    }

    @MainActor func reset(_ model: EditPanelModel) { model.set(keyPath, to: 0) }
}

/// One drag in the histogram: it keeps the slider of the zone where it started.
@MainActor
struct HistogramDrag {
    let zone: HistogramZone
    private let start: Double

    /// `x`: 0…1 of the width.
    init(at x: Double, model: EditPanelModel) {
        zone = .at(x)
        start = model.recipe[keyPath: zone.keyPath]
        model.beginAdjusting()
    }

    func move(by points: Double, model: EditPanelModel) {
        model.set(zone.keyPath, to: zone.value(from: start, movedBy: points))
    }

    func end(model: EditPanelModel) { model.endAdjusting() }
}

/// How bright the places of the photo are, at the top of Light. It is also a tool: a drag in one of its five zones moves
/// that slider, and a double-click sets it back.
struct HistogramView: View {
    static let height: CGFloat = 88

    var model: EditPanelModel

    @State private var reader = HistogramReader()
    @State private var pointer: HistogramZone? = DevLaunchOptions.hoversEdit ? .shadows : nil
    @State private var drag: HistogramDrag?
    @Environment(\.isEnabled) private var isEnabled

    /// So much of the photo is plain black or white that it is to be seen.
    static func isLost(_ part: Double) -> Bool { part > 0.004 }

    private var zone: HistogramZone? { isEnabled ? drag?.zone ?? pointer : nil }
    private var losesBlack: Bool { reader.histogram.map { Self.isLost($0.lostInBlack) } ?? false }
    private var losesWhite: Bool { reader.histogram.map { Self.isLost($0.lostInWhite) } ?? false }

    var body: some View {
        GeometryReader { area in
            let width = max(area.size.width, 1)
            ZStack(alignment: .topLeading) {
                if let zone {
                    Rectangle()
                        .fill(Color.rollFill)
                        .frame(width: width * (zone.part.upperBound - zone.part.lowerBound))
                        .offset(x: width * zone.part.lowerBound)
                }
                HistogramShape(bins: reader.histogram?.bins ?? []).fill(Color.rollInk.opacity(0.26))
                mark(losesBlack, "Some places are plain black").frame(maxWidth: .infinity, alignment: .leading)
                mark(losesWhite, "Some places are plain white").frame(maxWidth: .infinity, alignment: .trailing)
            }
            .contentShape(Rectangle())
            .pointerStyle(isEnabled ? .columnResize : nil)
            .onContinuousHover { phase in
                if case .active(let point) = phase { pointer = .at(point.x / width) } else { pointer = nil }
            }
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { gesture in
                        let drag = drag ?? HistogramDrag(at: gesture.startLocation.x / width, model: model)
                        self.drag = drag
                        drag.move(by: gesture.translation.width, model: model)
                    }
                    .onEnded { _ in endDrag() })
            .simultaneousGesture(
                SpatialTapGesture(count: 2).onEnded { HistogramZone.at($0.location.x / width).reset(model) })
            .overlay(alignment: .topLeading) { name(width: width) }
        }
        .frame(height: Self.height)
        // Room for the name of the zone.
        .padding(.bottom, 20)
        .onChange(of: model.frame.map(ObjectIdentifier.init), initial: true) { reader.read(model.frame) }
        // The gesture does not end when the view goes away.
        .onDisappear(perform: endDrag)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Histogram")
        .accessibilityValue(
            [losesBlack ? "Some places are plain black" : nil, losesWhite ? "Some places are plain white" : nil]
                .compactMap(\.self).joined(separator: ". "))
    }

    private func endDrag() {
        drag?.end(model: model)
        drag = nil
    }

    /// Centred under the zone; at both ends it starts and ends with the panel.
    @ViewBuilder private func name(width: CGFloat) -> some View {
        if let zone {
            Text(zone.title)
                .font(.system(size: 12))
                .foregroundStyle(Color.rollMuted)
                .fixedSize()
                .frame(
                    width: width * (zone.part.upperBound - zone.part.lowerBound),
                    alignment: zone == .blacks ? .leading : zone == .whites ? .trailing : .center)
                .offset(x: width * zone.part.lowerBound, y: Self.height + 4)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder private func mark(_ isShown: Bool, _ words: String) -> some View {
        if isShown { Circle().fill(Color.rollInk).frame(width: 8, height: 8).help(words) }
    }
}

/// Reads the newest picture, one at a time: the frames of a drag come faster than they can be counted.
@MainActor
@Observable
final class HistogramReader {
    private(set) var histogram: Histogram?
    @ObservationIgnored private var next: CGImage?
    @ObservationIgnored private var hasPicture = false
    @ObservationIgnored private var task: Task<Void, Never>?

    func read(_ picture: CGImage?) {
        next = picture
        hasPicture = picture != nil
        if !hasPicture { histogram = nil }
        guard task == nil, hasPicture else { return }
        task = Task { [weak self] in
            while let picture = self?.next {
                self?.next = nil
                let read = await Task.detached(priority: .userInitiated) { Histogram(picture) }.value
                // The photo was left meanwhile.
                if self?.hasPicture == true { self?.histogram = read }
            }
            self?.task = nil
        }
    }
}

/// The bins as one soft hill, `bins` from 0 to 1.
struct HistogramShape: Shape {
    var bins: [Double]

    func path(in rect: CGRect) -> Path {
        guard bins.count > 1 else { return Path() }
        let points = bins.enumerated().map { index, bin in
            CGPoint(
                x: rect.minX + rect.width * Double(index) / Double(bins.count - 1),
                y: rect.maxY - rect.height * min(max(bin, 0), 1))
        }
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: points[0])
        for (one, two) in zip(points, points.dropFirst()) {
            path.addQuadCurve(to: CGPoint(x: (one.x + two.x) / 2, y: (one.y + two.y) / 2), control: one)
        }
        path.addLine(to: points[points.count - 1])
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}
