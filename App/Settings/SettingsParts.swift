import SwiftUI

// What the pages of the settings are made of.

/// A quiet paragraph.
struct SettingsNote: View {
    var text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 13.5))
            .lineSpacing(2)
            .foregroundStyle(Color.rollMuted)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 520, alignment: .leading)
    }
}

/// Something that the person has to know: ink, with the sign.
struct SettingsWarning: View {
    var text: String

    init(_ text: String) { self.text = text }

    var body: some View { SignedText(text: text, glyph: .warn, size: 17) }
}

/// A good answer, with the tick.
struct SettingsGood: View {
    var text: String

    init(_ text: String) { self.text = text }

    var body: some View { SignedText(text: text, glyph: .tick, size: 15) }
}

private struct SignedText: View {
    var text: String
    var glyph: Glyph
    var size: CGFloat

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            GlyphIcon(glyph, size: size)
                .frame(width: 18)
                .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
            Text(text).font(.system(size: 13.5)).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Color.rollInk)
        .frame(maxWidth: 520, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// A title on a page, over the lines that belong to it.
struct SettingsGroup<Content: View>: View {
    var title: String
    @ViewBuilder var content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.rollInk)
                .accessibilityAddTraits(.isHeader)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A thing with its state at the left and its button at the right. What it opens is under it.
struct SettingsLine<Buttons: View, Content: View>: View {
    var title: String
    var detail: String
    @ViewBuilder var buttons: Buttons
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(Color.rollInk)
                    if !detail.isEmpty {
                        Text(detail)
                            .font(.system(size: 13.5))
                            .monospacedDigit()
                            .foregroundStyle(Color.rollMuted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                buttons
            }
            .frame(minHeight: 32)
            content
        }
        .padding(.vertical, 18)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }
}

/// The one line between two rows.
struct SettingsHairline: View {
    var body: some View { Rectangle().fill(Color.rollLine).frame(height: 1).accessibilityHidden(true) }
}

/// What something is, at the left, and how much of it there is, at the right.
struct SettingsFact: View {
    var label: String
    var value: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).foregroundStyle(Color.rollMuted)
            Spacer(minLength: 0)
            Text(value).monospacedDigit().foregroundStyle(Color.rollInk)
        }
        .font(.system(size: 13.5))
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }
}
