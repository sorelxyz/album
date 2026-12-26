import SwiftUI

/// A headline and the rows of its section, in the list of the edit panel. While the rows scroll, the headline stays at the top
/// of the list, on the colour of the panel; the next headline pushes it out.
struct EditSectionFrame<Header: View, Content: View>: View {
    @ViewBuilder var header: Header
    @ViewBuilder var content: Content

    @State private var height: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: EditSectionPlace.headline)
                .background {
                    // Not over the hairline at the left of the panel.
                    Color.rollBackground.padding(.leading, 1 - EditSectionPlace.side).padding(.trailing, -EditSectionPlace.side)
                        .padding(.vertical, -EditSectionPlace.air)
                }
                .visualEffect { [height] content, header in
                    content.offset(y: EditSectionPlace.offset(top: header.frame(in: .scrollView).minY, section: height))
                }
                .zIndex(1)
            VStack(alignment: .leading, spacing: 22) { content }.padding(.top, EditSectionPlace.under)
        }
        .padding(.bottom, EditSectionPlace.after)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
    }
}

/// The icon and the name of a section.
struct EditHeadline: View {
    var glyph: Glyph
    var title: String

    var body: some View {
        HStack(spacing: 11) {
            GlyphIcon(glyph)
            Text(title)
                .font(.system(size: 18, weight: .semibold))
                .tracking(-0.27)
                .accessibilityAddTraits(.isHeader)
        }
        .foregroundStyle(Color.rollInk)
    }
}

/// The measures of a section.
enum EditSectionPlace {
    static let headline: CGFloat = 24
    /// Between the headline and its first row.
    static let under: CGFloat = 24
    /// After the last row.
    static let after: CGFloat = 48
    /// Over and under a headline that stays at the top.
    static let air: CGFloat = 10
    /// From the edge of the panel to the rows.
    static let side: CGFloat = 22

    /// How far a headline goes down in its section, so that it stays in view. `top`: where it would be in the list without
    /// this; `section`: the height with the air after it.
    static func offset(top: CGFloat, section: CGFloat) -> CGFloat {
        min(max(0, air - top), max(0, section - headline - 2 * air))
    }
}
