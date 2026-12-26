import AppKit
import SwiftUI

/// Design tokens of Album: black and white only, flat fills. No borders, no shadows, no gradients and no glass.
/// Controls are fully round; photos have square corners. See `docs/design/look.md`.
enum Theme {
    // MARK: Corners

    /// Fields and small blocks. Buttons are capsules.
    static let radiusControl: CGFloat = 12
    static let radiusPanel: CGFloat = 18
    static let radiusPhoto: CGFloat = 0

    // MARK: Shell geometry

    /// The top bar: traffic lights, search, page actions. Pages with the sidebar start below it.
    static let topBarHeight: CGFloat = 64
    static let sidebarClosed: CGFloat = 90
    static let sidebarOpen: CGFloat = 232
    /// The padding of a page at the left (next to the sidebar) and at the right.
    static let pageLeading: CGFloat = 12
    static let pageTrailing: CGFloat = 14
    /// The edit and details panel at the right of a photo.
    static let panelWidth: CGFloat = 304

    // MARK: Library

    /// The gap between photos in a grid.
    static let gap: CGFloat = 4
    static let rowHeightDefault: Double = 190
    static let rowHeightRange: ClosedRange<Double> = 70...420
    static let zoomStep: Double = 1.25

    // MARK: Colours (light / dark)

    static let background = dynamic(light: 0xFFFFFF, dark: 0x171717)
    /// The flat fill of controls, panels, the active sidebar row and empty pictures.
    static let fill = dynamic(light: 0xEDEDED, dark: 0x2A2A2A)
    /// The hover of `fill`, and controls on a `fill` panel.
    static let fill2 = dynamic(light: 0xDFDFDF, dark: 0x383838)
    static let ink = dynamic(light: 0x161616, dark: 0xF3F3F3)
    static let muted = dynamic(light: 0x6E6E6E, dark: 0xA0A0A0)
    /// The one hairline: beside the edit and details panel, and between rows of a list.
    static let line = dynamic(light: 0xE4E4E4, dark: 0x2C2C2C)
    /// Text and icons on an `ink` fill.
    static let onInk = dynamic(light: 0xFFFFFF, dark: 0x161616)

    // MARK: The inverted panel (search): black in light, white in dark

    static let inverseBackground = dynamic(light: 0x161616, dark: 0xFFFFFF)
    static let inverseFill = dynamic(light: 0x2B2B2B, dark: 0xEDEDED)
    static let inverseInk = dynamic(light: 0xF5F5F5, dark: 0x161616)
    static let inverseMuted = dynamic(light: 0x9A9A9A, dark: 0x6E6E6E)

    // MARK: Type

    static let fontSize: CGFloat = 13.5
    static var fontBody: NSFont { .systemFont(ofSize: fontSize) }
    static var fontHeader: NSFont { .systemFont(ofSize: 15, weight: .semibold) }
    static var fontSmall: NSFont { .systemFont(ofSize: 12.5) }

    // MARK: Helpers

    static func isDark(_ appearance: NSAppearance) -> Bool {
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    private static func dynamic(light: UInt32, dark: UInt32) -> NSColor {
        dynamic(light: (light, 1), dark: (dark, 1))
    }

    private static func dynamic(light: (UInt32, CGFloat), dark: (UInt32, CGFloat)) -> NSColor {
        NSColor(name: nil) { appearance in
            let (hex, alpha) = isDark(appearance) ? dark : light
            return NSColor(
                srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: alpha)
        }
    }
}

extension Color {
    static let rollBackground = Color(nsColor: Theme.background)
    static let rollFill = Color(nsColor: Theme.fill)
    static let rollFill2 = Color(nsColor: Theme.fill2)
    static let rollInk = Color(nsColor: Theme.ink)
    static let rollMuted = Color(nsColor: Theme.muted)
    static let rollLine = Color(nsColor: Theme.line)
    static let rollOnInk = Color(nsColor: Theme.onInk)
}

extension View {
    /// A flat panel on `fill`: the add-to-album palette, sheets, banners. No shadow and no border.
    func rollPanel(cornerRadius: CGFloat = Theme.radiusPanel) -> some View {
        background(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).fill(Color.rollFill))
    }

    /// The body text of the app.
    func rollText(_ size: CGFloat = Theme.fontSize, weight: Font.Weight = .regular) -> some View {
        font(.system(size: size, weight: weight))
    }
}

/// Plain number and size formats used across the app.
enum Formats {
    static func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }

    /// "1 file", "12 files".
    static func count(_ value: Int, _ noun: String) -> String {
        "\(value.formatted()) \(noun)\(value == 1 ? "" : "s")"
    }

    /// "0:42", "12:05", "1:02:03".
    static func duration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let (hours, minutes, secs) = (total / 3600, (total % 3600) / 60, total % 60)
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }

    /// "December 2026".
    static func monthTitle(year: Int, month: Int) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = Locale(identifier: "en_GB")
        let names = calendar.standaloneMonthSymbols
        let name = (1...12).contains(month) ? names[month - 1] : "\(month)"
        return "\(name) \(year)"
    }

    /// The time zone of a capture: its camera offset, or this Mac's zone.
    static func timeZone(offsetSeconds: Int?) -> TimeZone {
        offsetSeconds.flatMap { TimeZone(secondsFromGMT: $0) } ?? .current
    }

    /// Formats a date in a capture's time zone with a fixed English pattern
    /// ("EEEE, d MMMM" gives "Saturday, 19 December").
    static func date(_ date: Date, pattern: String, offsetSeconds: Int?) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_GB")
        formatter.timeZone = timeZone(offsetSeconds: offsetSeconds)
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}
