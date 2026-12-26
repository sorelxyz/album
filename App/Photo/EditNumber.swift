import Foundation
import RollCore

/// The number of a slider: how it reads, what typed text means, and what a drag and the keys do to it.
struct EditNumber: Sendable {
    private enum Style: Sendable {
        case exposure, signed, amount, kelvin, angle
    }

    var scale: EditSliderScale
    /// The steps of a drag.
    private var grain = 1.0
    /// The finest value that the text can show. A typed value is one of these.
    private var shown = 1.0
    /// One press of ↑ or ↓; with Shift it is ten of them.
    private var keyStep = 1.0
    private var style: Style

    static let exposure = EditNumber(
        scale: .linear(EditRecipe.exposureRange), grain: 0.01, shown: 0.01, keyStep: 0.05, style: .exposure)
    static let signed = EditNumber(scale: .linear(EditRecipe.signedRange), style: .signed)
    static let amount = EditNumber(scale: .linear(EditRecipe.amountRange), style: .amount)
    static let kelvin = EditNumber(scale: .temperature, grain: 10, shown: 10, keyStep: 50, style: .kelvin)
    static let tint = EditNumber(scale: .linear(EditRecipe.tintRange), style: .signed)
    static let angle = EditNumber(scale: .linear(EditRecipe.angleRange), grain: 0.1, shown: 0.1, keyStep: 0.1, style: .angle)
    /// In hundredths of the photo. On a log scale: the small sizes get most of the track.
    static let brush = EditNumber(
        scale: EditSliderScale(range: MaskState.brushRange.lowerBound * 100...MaskState.brushRange.upperBound * 100, logarithmic: true),
        grain: 0.1, style: .amount)

    var range: ClosedRange<Double> { scale.range }

    // MARK: Text

    func text(_ value: Double) -> String {
        switch style {
        case .exposure: EditSliderFormat.exposure(value)
        case .signed: EditSliderFormat.signed(value)
        case .amount: EditSliderFormat.amount(value)
        case .kelvin: EditSliderFormat.kelvin(value)
        case .angle: CropFormat.angle(value)
        }
    }

    /// What the end of the text says beside the digits.
    var unit: String {
        switch style {
        case .kelvin: " K"
        case .angle: "°"
        case .exposure, .signed, .amount: ""
        }
    }

    func digits(_ value: Double) -> String { String(text(value).dropLast(unit.count)) }

    // MARK: Values

    /// The value that the typed text means, in the range; nil when it is no number. A comma works like a point, and the
    /// text may have the units that are used for a slider.
    func value(of text: String) -> Double? {
        var text = text.lowercased().filter { !$0.isWhitespace }
        if let unit = ["ev", "k", "%", "°"].first(where: text.hasSuffix) { text.removeLast(unit.count) }
        var isNegative = false
        if let sign = text.first, "+-−–—".contains(sign) {
            isNegative = sign != "+"
            text.removeFirst()
        }
        guard text.allSatisfy({ $0.isASCII && $0.isNumber || $0 == "." || $0 == "," }), text.contains(where: \.isNumber),
              let number = Double(plain(text))
        else { return nil }
        return clamped(number * (isNegative ? -1 : 1), to: shown)
    }

    /// Digits with at most one point: the separators of the thousands go.
    private func plain(_ text: String) -> String {
        let marks = text.filter { !$0.isNumber }
        guard let last = marks.last, let index = text.lastIndex(of: last) else { return text }
        let end = text[text.index(after: index)...]
        let isThousands = style == .kelvin && marks.count == 1 && end.count == 3
        // "1,000,000" has no point; in "12,000.5" the last mark is it.
        guard !isThousands else { return text.filter(\.isNumber) }
        guard marks.count == 1 || marks.dropLast().allSatisfy({ $0 != last }) else { return "" }
        return text[..<index].filter(\.isNumber) + "." + end
    }

    func stepped(_ value: Double, by steps: Int) -> Double { clamped(value + Double(steps) * keyStep, to: shown) }

    /// The value for a place on the track.
    func snapped(_ value: Double) -> Double { clamped(value, to: grain) }

    private func clamped(_ value: Double, to grain: Double) -> Double {
        // Divided, not multiplied by 0.01: 0.57 is then the same number as the 0.57 of the code. `+ 0` takes a minus zero away.
        let steps = (1 / grain).rounded()
        let rounded = grain < 1 ? (value * steps).rounded() / steps : (value / grain).rounded() * grain
        return min(max(rounded, range.lowerBound), range.upperBound) + 0
    }
}

/// One entry into a number: from the click on it until Return, Tab, Escape or a click elsewhere.
struct EditNumberEntry {
    let number: EditNumber
    /// What the field shows now.
    var text: String
    /// The text that stands for the value of the photo: with it there is nothing to write.
    private var known: String
    private var value: Double

    init(number: EditNumber, value: Double) {
        (self.number, self.value) = (number, value)
        known = number.digits(value)
        text = known
    }

    /// ↑ and ↓ go on from what is typed. The new value is for the photo at once.
    mutating func step(by steps: Int) -> Double {
        value = number.stepped(text == known ? value : number.value(of: text) ?? value, by: steps)
        known = number.digits(value)
        text = known
        return value
    }

    /// The value to write at the end; nil: the photo has it already, or the text is no number.
    func end() -> Double? { text == known ? nil : number.value(of: text) }
}
