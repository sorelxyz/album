import RollCore
import SwiftUI

/// What the panel beside a photo shows.
enum PhotoPanelTab: String, CaseIterable, Hashable {
    case edit = "Edit"
    case details = "Details"
    case export = "Save as JPG"
}

/// The panel at the right of a photo, from the top to the bottom of the window: the edit list, the details or
/// "Save as JPG". The icons in the bar open, change and close it; the photo view and the importer place it.
struct PhotoSidePanel: View {
    @Binding var tab: PhotoPanelTab
    /// Nil for a video, which has only details.
    var edit: EditPanelModel?
    var source: EditPreviewController.SourceState
    var drawer: InfoDrawerModel?
    var drawerActions: InfoDrawerActions
    /// Loads the faces of the details; nil in the importer.
    var loader: ThumbnailLoader?
    /// Nil in the importer, and until the panel shows it.
    var export: ExportModel?

    var tabs: [PhotoPanelTab] { edit == nil ? [.details] : export == nil ? [.edit, .details] : PhotoPanelTab.allCases }

    /// What it shows now: details when there is nothing for the tab.
    private var shown: PhotoPanelTab { tabs.contains(tab) ? tab : .details }

    var body: some View {
        SidePanelFrame(label: shown.rawValue, close: { drawerActions.close?() }) {
            if shown == .edit, let edit {
                EditPanel(model: edit, source: source)
            } else if tab == .export {
                // Nothing for the moment before its model is there.
                if let export { ExportPanel(model: export) } else { Color.clear }
            } else if let drawer {
                InfoDrawer(model: drawer, actions: drawerActions, loader: loader)
            } else {
                Color.clear
            }
        }
    }
}

/// The frame of a panel at the right of the window: the plain background with one hairline at its left.
struct SidePanelFrame<Content: View>: View {
    var label: String
    /// VoiceOver's escape gesture.
    var close: () -> Void
    @ViewBuilder var content: Content

    static var topInset: CGFloat { 12 }

    var body: some View {
        VStack(spacing: 0) {
            // The panel is beside the bar, so its top edge moves the window too.
            Color.clear
                .frame(height: Self.topInset)
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
            content
        }
        .frame(width: Theme.panelWidth)
        .frame(maxHeight: .infinity)
        .background(Color.rollBackground)
        .overlay(alignment: .leading) { Rectangle().fill(Color.rollLine).frame(width: 1) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(label)
        .accessibilityAction(.escape) { close() }
    }
}
