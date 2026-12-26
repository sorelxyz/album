import SwiftUI

extension View {
    /// Large bold text with lines as close as its size. The system cuts the lower part of a "g" at the edge of such a line,
    /// so the text draws a little outside its frame.
    func tightLines(fontSize: CGFloat) -> some View {
        lineHeight(.multiple(factor: 1.02)).textRenderer(RoomyTextRenderer(room: fontSize * 0.3))
    }
}

private struct RoomyTextRenderer: TextRenderer {
    var room: CGFloat

    var displayPadding: EdgeInsets { EdgeInsets(top: room, leading: 0, bottom: room, trailing: room) }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout { context.draw(line) }
    }
}
