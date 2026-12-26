import RollCore
import XCTest
@testable import Roll

/// What typed text means for each kind of slider, and what the keys do to it.
final class EditNumberTests: XCTestCase {
    private let all: [EditNumber] = [.exposure, .signed, .amount, .kelvin, .tint, .angle, .brush]

    // MARK: Text

    func testTheTextIsAsTheSlidersShowItToday() {
        XCTAssertEqual(EditNumber.exposure.text(0.5), "+0.50")
        XCTAssertEqual(EditNumber.signed.text(-7), "−7")
        XCTAssertEqual(EditNumber.amount.text(40), "40")
        XCTAssertEqual(EditNumber.kelvin.text(5200), "5,200 K")
        XCTAssertEqual(EditNumber.tint.text(12), "+12")
        XCTAssertEqual(EditNumber.angle.text(-12), "−12.0°")
        XCTAssertEqual(EditNumber.brush.text(8), "8")
    }

    /// The unit stays beside the field.
    func testTheDigitsHaveNoUnit() {
        XCTAssertEqual(EditNumber.kelvin.digits(5200), "5,200")
        XCTAssertEqual(EditNumber.kelvin.unit, " K")
        XCTAssertEqual(EditNumber.angle.digits(1.5), "+1.5")
        XCTAssertEqual(EditNumber.angle.unit, "°")
        XCTAssertEqual(EditNumber.exposure.digits(1.25), "+1.25")
        for number in all { XCTAssertEqual(number.digits(number.range.upperBound) + number.unit, number.text(number.range.upperBound)) }
    }

    /// What is typed is what the number shows after it.
    func testATypedTemperatureShowsAsItWasTyped() {
        XCTAssertEqual(EditNumber.kelvin.value(of: "5210").map(EditNumber.kelvin.text), "5,210 K")
    }

    // MARK: Typed text

    func testPlainNumbers() {
        XCTAssertEqual(EditNumber.exposure.value(of: "1.25"), 1.25)
        XCTAssertEqual(EditNumber.exposure.value(of: "-0.4"), -0.4)
        XCTAssertEqual(EditNumber.signed.value(of: "35"), 35)
        XCTAssertEqual(EditNumber.amount.value(of: "7"), 7)
        XCTAssertEqual(EditNumber.kelvin.value(of: "6500"), 6500)
        XCTAssertEqual(EditNumber.tint.value(of: "-120"), -120)
        XCTAssertEqual(EditNumber.angle.value(of: "2.3"), 2.3)
        XCTAssertEqual(EditNumber.brush.value(of: "12"), 12)
    }

    func testACommaWorksLikeAPoint() {
        XCTAssertEqual(EditNumber.exposure.value(of: "0,5"), 0.5)
        XCTAssertEqual(EditNumber.exposure.value(of: "0,125"), 0.13)
        XCTAssertEqual(EditNumber.exposure.value(of: ",5"), 0.5)
        XCTAssertEqual(EditNumber.exposure.value(of: "1,"), 1)
        XCTAssertEqual(EditNumber.angle.value(of: "-1,5"), -1.5)
    }

    /// The temperature itself shows a comma: before three digits it is no decimal point.
    func testTheThousandsOfATemperature() {
        for text in ["5,200", "5.200", "5 200", "5\u{202F}200", "5,200 K", "5200k"] {
            XCTAssertEqual(EditNumber.kelvin.value(of: text), 5200, text)
        }
        XCTAssertEqual(EditNumber.kelvin.value(of: "12,000.0"), 12000)
        XCTAssertEqual(EditNumber.kelvin.value(of: "12.000,0"), 12000)
    }

    func testSignsAndUnits() {
        for text in ["+1.5", "1.5 EV", "+1.5ev", " 1.5 "] { XCTAssertEqual(EditNumber.exposure.value(of: text), 1.5, text) }
        for text in ["-20", "−20", "–20", "—20", "- 20", "-20 %"] { XCTAssertEqual(EditNumber.signed.value(of: text), -20, text) }
        XCTAssertEqual(EditNumber.angle.value(of: "3°"), 3)
        XCTAssertEqual(EditNumber.amount.value(of: "40%"), 40)
    }

    /// Everything that the number shows can be typed again.
    func testTheOwnTextIsRead() {
        for number in all {
            for part in [0.0, 0.3, 0.5, 0.9, 1] {
                let value = number.scale.value(at: part), text = number.text(value)
                XCTAssertEqual(number.value(of: text).map(number.text), text)
                XCTAssertEqual(number.value(of: number.digits(value)).map(number.text), text)
            }
        }
    }

    func testTheValueStaysInTheRange() {
        XCTAssertEqual(EditNumber.exposure.value(of: "9"), 5)
        XCTAssertEqual(EditNumber.exposure.value(of: "-9"), -5)
        XCTAssertEqual(EditNumber.signed.value(of: "1000"), 100)
        XCTAssertEqual(EditNumber.amount.value(of: "-5"), 0)
        XCTAssertEqual(EditNumber.kelvin.value(of: "100"), 2000)
        XCTAssertEqual(EditNumber.kelvin.value(of: "99999"), 50000)
        XCTAssertEqual(EditNumber.tint.value(of: "151"), 150)
        XCTAssertEqual(EditNumber.angle.value(of: "90"), 45)
        XCTAssertEqual(EditNumber.brush.value(of: "0"), 1)
        XCTAssertEqual(EditNumber.brush.value(of: "80"), 50)
    }

    func testTheValueIsOneThatTheNumberCanShow() {
        XCTAssertEqual(EditNumber.signed.value(of: "12.6"), 13)
        XCTAssertEqual(EditNumber.exposure.value(of: "0.337"), 0.34)
        XCTAssertEqual(EditNumber.kelvin.value(of: "5204"), 5200)
        XCTAssertEqual(EditNumber.angle.value(of: "1.24"), 1.2)
        XCTAssertEqual(EditNumber.brush.value(of: "8.4"), 8)
    }

    func testWhatIsNoNumberChangesNothing() {
        for number in all {
            for text in ["", " ", "-", "+", ".", ",", "abc", "1e3", "1-2", "--4", "nan", "inf", "0x10", "K", "1.2.3,4,5"] {
                XCTAssertNil(number.value(of: text), text)
            }
        }
    }

    // MARK: Steps

    func testTheStepsOfEachKind() {
        XCTAssertEqual(EditNumber.exposure.stepped(0, by: 1), 0.05)
        XCTAssertEqual(EditNumber.exposure.stepped(0, by: -10), -0.5)
        XCTAssertEqual(EditNumber.signed.stepped(4, by: 1), 5)
        XCTAssertEqual(EditNumber.signed.stepped(4, by: 10), 14)
        XCTAssertEqual(EditNumber.amount.stepped(4, by: -10), 0)
        XCTAssertEqual(EditNumber.kelvin.stepped(5200, by: 1), 5250)
        XCTAssertEqual(EditNumber.kelvin.stepped(5200, by: -10), 4700)
        XCTAssertEqual(EditNumber.tint.stepped(149, by: 10), 150)
        XCTAssertEqual(EditNumber.angle.stepped(0.2, by: 1), 0.3)
        XCTAssertEqual(EditNumber.angle.stepped(0, by: 10), 1)
        XCTAssertEqual(EditNumber.brush.stepped(8, by: 1), 9)
    }

    /// Many steps there and back end where they began.
    func testStepsAddNoDust() {
        for number in all {
            let start = number.stepped(number.scale.value(at: 0.5), by: 0)
            var value = start
            for _ in 0..<7 { value = number.stepped(value, by: 1) }
            for _ in 0..<7 { value = number.stepped(value, by: -1) }
            XCTAssertEqual(value, start)
        }
    }

    func testADragKeepsTheFinerSizeOfTheBrush() {
        XCTAssertEqual(EditNumber.brush.snapped(8.42), 8.4)
        XCTAssertEqual(EditNumber.exposure.snapped(0.567), 0.57)
        XCTAssertEqual(EditNumber.kelvin.snapped(60000), 50000)
        XCTAssertEqual(EditNumber.signed.snapped(-0.2).sign, .plus, "no minus zero")
    }

    // MARK: One entry

    func testAnEntryWithoutAChangeWritesNothing() {
        var entry = EditNumberEntry(number: .kelvin, value: 5203)
        XCTAssertEqual(entry.text, "5,200")
        XCTAssertNil(entry.end(), "the camera's own value is not a typed one")
        entry.text = "abc"
        XCTAssertNil(entry.end())
        entry.text = ""
        XCTAssertNil(entry.end())
    }

    func testAnEntryWritesTheTypedValue() {
        var entry = EditNumberEntry(number: .exposure, value: 0.2)
        entry.text = "9"
        XCTAssertEqual(entry.end(), 5)
    }

    func testTheKeysGoOnFromWhatIsTyped() {
        var entry = EditNumberEntry(number: .signed, value: 0)
        entry.text = "20"
        XCTAssertEqual(entry.step(by: 1), 21)
        XCTAssertEqual(entry.text, "+21")
        XCTAssertEqual(entry.step(by: -10), 11)
        XCTAssertNil(entry.end(), "the keys wrote it already")
        entry.text = "nothing"
        XCTAssertEqual(entry.step(by: 1), 12, "from the last value that was one")
        entry.text = "3"
        XCTAssertEqual(entry.end(), 3)
    }
}
