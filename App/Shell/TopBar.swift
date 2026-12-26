import RollCore
import SwiftUI

/// The bar above a page: the search in the middle and the page's actions at the right.
struct TopBar: View {
    var environment: AppEnvironment
    var search: SearchModel

    var body: some View {
        TopBarLayout {
            SearchPill(model: search)
            HStack(spacing: 8) { environment.shell.pageActions }
        }
        .padding(.leading, 12)
        .padding(.trailing, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .coordinateSpace(.named(SearchPill.space))
    }
}

/// The search pill in the middle and the actions at the right. In a narrow window the pill makes room for the actions.
private struct TopBarLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let actions = subviews[1].sizeThatFits(.unspecified)
        let pill = SearchGeometry.pill(bar: bounds.width, actions: actions.width)
        subviews[0].place(
            at: CGPoint(x: bounds.minX + pill.x, y: bounds.midY), anchor: .leading,
            proposal: ProposedViewSize(width: pill.width, height: SearchGeometry.pillHeight))
        subviews[1].place(
            at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: ProposedViewSize(actions))
    }
}
