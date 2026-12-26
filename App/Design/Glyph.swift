import SwiftUI

/// The line icons of the app (`Assets.xcassets/Glyphs`): 24 pt view box, 1.7 pt round strokes, drawn in the current
/// foreground colour. They stand alone: no box, no ring and no circle around them.
enum Glyph: String, CaseIterable {
    // Places
    case library, people, albums, card, cardDot, settings, sidebar, cloud
    // Actions
    case search, back, trash, edit, info, plus, tick, play, up, more, chev, grid, eye, out
    // Marks of a photo (`star`: an AI edit), and to ignore a person
    case heart, heartFilled, star, eyeoff
    // Details
    case calendar, pin, camera, file
    // The edit list
    case light, colour, crop, detail, effects, lens
    case exposure, contrast, highlights, shadows, whites, blacks
    case temperature, tint, vibrance, saturation
    case noise, clarity, grain, vignette, fade
    case tilt, rotl, rotr, flip, flipv
    case persv, persh, thirds, rules
    // Masks
    case click, brush, linear, radial
    // AI
    case send, stop, again, close
    // Sharing
    case link
    // The colour mixer, and to pick a place in the photo
    case mixer, dropper
    // Backup places, keys, and something that needs the person
    case drive, server, key, mac, warn, copy
    // Messages
    case undo

    // What is in a photo (`SubjectGlyphs`)
    case dog, cat, bird, child, flower, tree, mountain, water, beach, sunset, night, snow, food, car, city, boat, bicycle

    var image: Image { Image("Glyphs/\(rawValue)") }
    var nsImage: NSImage? { NSImage(named: "Glyphs/\(rawValue)") }
}

/// A glyph at a fixed size.
struct GlyphIcon: View {
    var glyph: Glyph
    var size: CGFloat = 20

    init(_ glyph: Glyph, size: CGFloat = 20) {
        self.glyph = glyph
        self.size = size
    }

    var body: some View {
        glyph.image
            .renderingMode(.template)
            .resizable()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// The right chevron: the back glyph, turned.
struct ForwardIcon: View {
    var size: CGFloat = 20

    var body: some View {
        GlyphIcon(.back, size: size).rotationEffect(.degrees(180))
    }
}
