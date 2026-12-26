import AppKit
import RollCore
import RollEngine
import SwiftUI

/// Development switches read from the environment, for screenshots and manual checks.
///
/// - `ROLL_APPEARANCE=light|dark` forces the appearance.
/// - `ROLL_DEV_ROUTE` opens a screen at launch: `library`, `albums`, `people`,
///   `settings` (`settings:<part>` opens a part: see `SettingsPart`), `photo` (the newest asset; `photo:<n>` the n-th newest),
///   `album:<name>`, `person:<id>`, `search:<text>`, `subject:<label>`.
/// - `ROLL_DEV_FOCUS_SEARCH=1` opens the search. `ROLL_DEV_SEARCH=an,tab,down` opens it and does each step: a key
///   (`up`, `down`, `tab`, `return`, `esc`, `back`), `wait 0.2` (seconds, longer
///   with `ROLL_DEV_SLOW`), or a text to type. `ROLL_DEV_SEARCH_MOTION=0.9,0.3` stops its
///   opening there: the width, then the height (0 is the pill, 1 is the open panel).
/// - `ROLL_DEV_ROW_HEIGHT=<points>` sets the library row height.
/// - A library page: `ROLL_DEV_SCROLL=<0…1>` scrolls, `ROLL_DEV_SELECT=<n>` chooses the first n photos,
///   `ROLL_DEV_HOVER=<n>` puts the pointer on the n-th photo, `ROLL_DEV_TIMELINE=<0…1>` on the time line,
///   `ROLL_DEV_MONTH=<n>` clicks its n-th month, `ROLL_DEV_DRAG=1` drags the first photo (only the sidebar's side of it),
///   `ROLL_DEV_GROUPS=open` opens the groups of similar photos of the sample library, `closed` leaves them (as without it),
///   `ROLL_DEV_BOX=<x>,<y>,<x>,<y>` draws a selection box between two points of the visible grid and holds it.
///   `ROLL_DEV_ROUTE=deleted` opens Recently Deleted; `ROLL_DEV_SELECT` works there too, `ROLL_DEV_REMOVAL=<n>` has
///   n files ready to remove from the place with a delete lock, `ROLL_DEV_SHEET=ovh` opens the sheet for it.
/// - `ROLL_DEV_CIRCLE=1` puts the pointer on the circle, `ROLL_DEV_TIP=people,settings` on these icons, one a second later than
///   the other (`library`, `people`, `albums`, `card`, `backup`, `settings`, `sidebar`); `ROLL_DEV_GO=people@2,library@3` opens
///   these pages after so many seconds (as `ROLL_DEV_ROUTE`, without a card), `ROLL_DEV_MESSAGE=undo|held|button|text|long` shows a
///   message, with the pointer on it when it is `held`; `ROLL_DEV_SIDEBAR=open|closed`;
///   `ROLL_DEV_WINDOW=<width>x<height>` sets the window size; `ROLL_DEV_ALBUM_LIST=1` opens the add-to-album list;
///   `ROLL_DEV_BACKGROUND=1` opens the window behind the others; `ROLL_DEV_CARD=<folder>` has the preview card's pictures;
///   `ROLL_DEV_SLOW=5` makes every motion five times slower.
///   `ROLL_DEV_PICTURE=<file.png>` draws the window into that file after `ROLL_DEV_PICTURE_AFTER` seconds (6) and quits.
/// - `ROLL_DEV_PHOTO_PANEL=edit|presets|details|export|closed`: the panel beside a photo, for this launch;
///   `ROLL_DEV_PHOTO_EDGE=next|previous` shows a chevron as under the pointer; `ROLL_DEV_PHOTO_CROP=1` starts crop mode;
///   `ROLL_DEV_PHOTO_EDITED=1` moves two sliders; `ROLL_DEV_PHOTO_EDIT=thirds|moving|lines|auto|before|reset` keeps the
///   thirds lines, holds a Crop slider (also with `ROLL_DEV_PHOTO_CROP=1`), draws two lines, presses Auto, holds the
///   photo or resets it; `mixer|picker|chosen|preset|naming|hover` change blue, turn the picker of Colour on, press Auto
///   beside Light and Colour, use a preset of Album with less of it, ask for the name of a new one, or put the pointer on
///   the histogram and the presets. `ROLL_DEV_PHOTO_SCROLL=light|color|mixer|detail` scrolls the edit list there.
/// - `ROLL_DEV_EXPORT=custom` opens that row, `ROLL_DEV_EXPORT=<n>` has the n newest files in "Save as JPG",
///   `ROLL_DEV_EXPORT=library` opens it for the photos of `ROLL_DEV_SELECT`. With any of
///   the two the choices are not remembered. `ROLL_DEV_VIDEO=play` plays the video.
///   `ROLL_DEV_PHOTO_MASK=row|plus|click|brush|linear|radial|selected`: the masks of that photo, in which two ellipses
///   stand out (`DevLaunchOptions+Masks`); `at:0.5,0.4` clicks there with the real finder of this system.
///   `ROLL_DEV_ORIGINALS=<folder>` has the preview engine's originals (`asset-<id>.<any>`).
/// - `ROLL_DEV_DOTS=over`: the pointer is on the three grey dots at the top left. `ROLL_DEV_ALONE=1` shows the photo alone on
///   black in the window as it is; `full` does what a double-click does, and goes back after some seconds. Both work in the
///   photo view and in the importer.
/// - The black AI screen of that photo: `ROLL_DEV_AI=open|painted|working|versions|original|deleted|error|nokey`
///   opens it in that state, `ROLL_DEV_AI_LEAVE=1` closes it again; `ROLL_DEV_AI_MOTION=<0…1>` stops the way to it there
///   (0 is the photo page); `ROLL_DEV_AI_SLOW=<times>` makes the movement longer.
/// - People: `ROLL_DEV_PEOPLE=all` shows every face without a name; `new` scrolls to them; `ignored` opens the
///   ignored people; `hover` is the pointer on every face; `rename` and `join` open that panel for the first person
///   (also on a person's page).
///   `ROLL_DEV_TYPED_NAME=<text>` types in the field under the first face without a name;
///   `ROLL_DEV_FACE_SCAN=<done>/<total>` shows a search for faces.
///   `ROLL_DEV_MANY_PEOPLE=100` fills the sample library with that many people and `ROLL_DEV_IGNORED=<n>` ignores the
///   last n of them (see `PreviewLibrary`).
/// - Albums: `ROLL_DEV_SKIM=<0…1>` holds the pointer over the books, at this part of their width.
///
/// Task 8 switches:
/// - `ROLL_DEV_ROUTE=import` opens the review of the first card; `backup` starts the import
///   of all new files and opens the backup screen (the clean-card sheet opens when the
///   preview engine is done); `imported` starts it too and opens the library; `firstrun` shows the first run.
///   `clean` opens the clean-card sheet of the first card without an import.
/// - `ROLL_DEV_IMPORT_MODE=all` opens the review with all photos; `ROLL_DEV_IMPORT_PANEL=edit|presets|details` opens the panel.
/// - `ROLL_DEV_IMPORT_PILES=<skip>,<keep>` fills the two piles; `all` decides on every photo; `none` has nothing new.
/// - `ROLL_DEV_IMPORT_SELECT=day` selects the first day; `ROLL_DEV_IMPORT_PICKER=1` also opens the add-to-album list.
/// - `ROLL_DEV_KEYS=ssk` types these keys, one after the other (`<` is ←, `>` is →); `ROLL_DEV_DRAG_X=<points>` drags
///   the middle of the window sideways and holds it; `ROLL_DEV_CLICK=<x>,<y>` clicks there, in points from the top left
///   of the window.
/// - `ROLL_DEV_BACKUP=1` lets the newest photos of the sample library wait for their backup, and `live` finishes them one
///   after the other; `ROLL_DEV_ROUTE=backup` then opens the page without an import. `ROLL_DEV_WAITING=1` shows
///   the app while the helper did not migrate the catalog yet (with a sample of an older version). See `PreviewLibrary`.
/// - `ROLL_DEV_PAUSE=network|battery|keys|destination|user` pauses the preview engine's backup; `attention` is a problem
///   that needs the user, `files` are files with an upload error (`list` also shows them);
///   `ROLL_DEV_BACKUP_CANCEL=1` opens the backup screen with the "Cancel import?" sheet.
///   `ROLL_DEV_HOVER=bar` puts the pointer on the bar of the backup page.
/// - `ROLL_DEV_PLACES=none|one|drive|away|other`: the preview engine's backup places are none, one server, an external drive
///   that is connected or away (with files that wait for it) next to a bucket, or two buckets of other providers.
/// - Sharing, for the album of `ROLL_DEV_ROUTE=album:<name>` or the first one:
///   `ROLL_DEV_SHARE=form|large|password|short|new|link|preparing|changes|left-out|failed|stop|stopping|public|setup` opens the
///   sheet in that state; `marks` only has shared albums, `works`, `untested` and `refused` have a storage for the settings, and
///   `ROLL_DEV_ROUTE=settings:sharing` opens the settings at that part.
/// - `ROLL_DEV_RECOVERY=<state>` shows a page that brings a library back, the backup page meanwhile, the bar of a Mac that
///   only shows the library, or a row of "Keys" in the settings: see `DevLaunchOptions.RecoveryState`.
/// - `ROLL_DEV_FIRSTRUN=library|card|search|edit|backup|destinations|keys|recovery` opens the first run at that page of a Mac without
///   keys; `DevLaunchOptions.FirstRunState` has the other states of these pages.
/// - Space: `ROLL_DEV_SPACE=limit|blocked|problems|full` fills "Space on this Mac" (without it, all originals stay);
///   `ROLL_DEV_SPACE_ASK=<GB>` chooses that limit, and `ROLL_DEV_SPACE_ASK=other` opens the field for another size.
///   `ROLL_DEV_AWAY=1|slow|offline`: every original is only in the backup. One comes back in three seconds, in ten minutes, or
///   not at all. Photos and videos open from `ROLL_DEV_ORIGINALS`, photos through an editing copy that is made of it.
///   `ROLL_DEV_PHOTO_ZOOM=<percent>` zooms the photo after a moment, and `ROLL_DEV_PHOTO_EDIT=lens` turns its lens correction off.
/// - `ROLL_DEV_CONNECT=drive|storage|ovh|aws|other|server|working|failed|trust|connected` opens "Backup places" at a new place
///   in that state, with `ROLL_DEV_PLACES=one` or `none`: see `DevLaunchOptions+Settings`.
/// - `ROLL_DEV_STEPS=open:4,wait:0.5,picture,esc` does these steps one after the other, to look at a motion (best with
///   `ROLL_DEV_SLOW`): `open:<n>`, `choose:<n>` and `heart:<n>` for a tile of the library, `delete`, `esc`, `f`, `left` and
///   `right` as on the keyboard, `undo` of the message, `wait:<seconds>`, and `picture`, which draws the window as it is in the
///   middle of the motion into `<ROLL_DEV_PICTURE>-<n>.png`.
/// - The edit list: `ROLL_DEV_EDIT_DOWN=<points>` scrolls it, `ROLL_DEV_EDIT_NUMBER=Exposure,1.2` types in the number of that slider
///   (`DevLaunchOptions+Edit`).
///
/// Every switch acts only in a Debug build, and only with `PreviewEngine` or with an in-process
/// engine on dev data (`ROLL_APP_SUPPORT`, see `EngineSelection`): some switches create keys or
/// import a whole card, which must never happen to the real library. None of them cleans a card.
@MainActor
enum DevLaunchOptions {
    /// Set by `configure(engine:)`.
    private(set) static var isEnabled = false

    /// True when the engine works on dev data (`ROLL_APP_SUPPORT`, Debug only).
    private(set) static var devData = false

    /// Turns the switches on only for `PreviewEngine`, or an engine on dev data, in a Debug build.
    /// Call it before any other member.
    static func configure(engine: any RollEngineAPI, devData: Bool = false) {
        self.devData = devData
        isEnabled = allows(engine, devData: devData)
        if isEnabled, let preview = engine as? PreviewEngine {
            applyPlaces(to: preview)
            applyRecovery(to: preview)
            applyFirstRun(to: preview)
        }
    }

    static func allows(_ engine: any RollEngineAPI, devData: Bool = false) -> Bool {
        #if DEBUG
        return engine is PreviewEngine || devData
        #else
        return false
        #endif
    }

    private static func allows(_ app: AppEnvironment) -> Bool {
        allows(app.engine, devData: app.devDataFolder != nil)
    }

    static var environment: [String: String] {
        isEnabled ? ProcessInfo.processInfo.environment : [:]
    }

    static func applyAppearance() {
        switch environment["ROLL_APPEARANCE"]?.lowercased() {
        case "dark": NSApp.appearance = NSAppearance(named: .darkAqua)
        case "light": NSApp.appearance = NSAppearance(named: .aqua)
        default: break
        }
    }

    /// `ROLL_DEV_SIDEBAR=open|closed`, for this launch.
    static var sidebarOpen: Bool? { environment["ROLL_DEV_SIDEBAR"].map { $0 == "open" } }
    /// `ROLL_DEV_WINDOW=1100x700`: the size of the window's content.
    static var windowSize: CGSize? {
        let parts = environment["ROLL_DEV_WINDOW"]?.split(separator: "x").compactMap { Double($0) } ?? []
        return parts.count == 2 ? CGSize(width: parts[0], height: parts[1]) : nil
    }

    /// The page of the settings for a picture: `settingsPart(route:showsKeys:)`.
    static var settingsPart: SettingsPart? {
        settingsPart(route: environment["ROLL_DEV_ROUTE"], showsKeys: recoveryState?.isOfTheKeys == true)
    }
    /// `ROLL_DEV_SPACE_ASK`: a limit in GB that is chosen at once, or `other`.
    static var spaceAsk: String? { environment["ROLL_DEV_SPACE_ASK"] }
    /// `ROLL_DEV_PHOTO_ZOOM=200`.
    static var photoZoom: Double? { environment["ROLL_DEV_PHOTO_ZOOM"].flatMap(Double.init) }

    static var searchSteps: [String]? {
        environment["ROLL_DEV_SEARCH"]?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }
    static var searchMotion: SearchMotion? {
        let parts = environment["ROLL_DEV_SEARCH_MOTION"]?.split(separator: ",").compactMap { Double($0) } ?? []
        return parts.count == 2 ? SearchMotion(width: parts[0], height: parts[1]) : nil
    }
    /// `ROLL_DEV_SLOW=5`: every motion of `Motion` takes five times as long. It shows nothing false, so any Debug build takes it.
    nonisolated static let motionSlowness: Double = {
        #if DEBUG
        return max(1, ProcessInfo.processInfo.environment["ROLL_DEV_SLOW"].flatMap(Double.init) ?? 1)
        #else
        return 1
        #endif
    }()

    /// Opens the search and does the steps of `ROLL_DEV_SEARCH`.
    static func run(_ steps: [String], in search: SearchModel) {
        Task {
            try? await Task.sleep(for: .milliseconds(600))
            search.open()
            for step in steps {
                await search.settle()
                switch step.lowercased() {
                case "up": search.moveHighlight(by: -1)
                case "down": search.moveHighlight(by: 1)
                case "tab": search.addHighlighted()
                case "return": search.openHighlighted()
                case "esc": search.close()
                case "back": _ = search.removeLastToken()
                case let wait where wait.hasPrefix("wait"):
                    try? await Task.sleep(for: .seconds((Double(wait.dropFirst(5)) ?? 1) * Motion.slowness))
                default: search.textDidChange(step)
                }
            }
        }
    }

    /// `ROLL_DEV_BACKGROUND=1`: the window opens behind the others and the app does not become active (for pictures).
    static var staysInBackground: Bool { environment["ROLL_DEV_BACKGROUND"] == "1" }

    /// With `ROLL_DEV_PICTURE` too, nobody has to see the window: it is transparent, takes no click, and has no Dock icon.
    /// The process asks for it before there is an engine, so it reads the variables itself.
    static let isUnseen: Bool = {
        #if DEBUG
        let variables = ProcessInfo.processInfo.environment
        return variables["ROLL_PREVIEW"] == "1" && variables["ROLL_DEV_BACKGROUND"] == "1"
            && variables["ROLL_DEV_PICTURE"] != nil
        #else
        return false
        #endif
    }()

    /// `ROLL_DEV_PICTURE=<file.png>`: the app draws its window, or the sheet on it, into this file after
    /// `ROLL_DEV_PICTURE_AFTER` seconds (6), and quits. It works with a locked screen, where `screencapture` does not.
    static func takePicture(of window: NSWindow) {
        guard let path = environment["ROLL_DEV_PICTURE"] else { return }
        Task {
            try? await Task.sleep(for: .seconds(environment["ROLL_DEV_PICTURE_AFTER"].flatMap(Double.init) ?? 6))
            let shown = window.attachedSheet ?? window
            shown.displayIfNeeded()
            if let view = shown.contentView?.superview ?? shown.contentView,
               let picture = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: picture)
                if let context = NSGraphicsContext(bitmapImageRep: picture)?.cgContext {
                    drawPhotos(of: cover(in: view) ?? view, in: view, context)
                }
                try? picture.representation(using: .png, properties: [:])?.write(to: URL(filePath: path))
            }
            // Not `terminate`: that can ask a question (a paper key that is not confirmed), on the screen of whoever works here.
            if staysInBackground { exit(0) }
            NSApp.terminate(nil)
        }
    }

    /// The first run or the recovery over the window: the photos behind it are not in the picture.
    private static func cover(in view: NSView) -> NSView? {
        view as? StartHost ?? view.subviews.reversed().lazy.compactMap { cover(in: $0) }.first
    }

    /// `cacheDisplay` leaves out the pictures that only a layer has: the photos. Each is drawn with the layers on it.
    private static func drawPhotos(of view: NSView, in root: NSView, _ context: CGContext) {
        guard !view.isHidden, view.alphaValue > 0 else { return }
        func isPicture(_ layer: CALayer) -> Bool { layer.contents.map { CFGetTypeID($0 as CFTypeRef) == CGImage.typeID } == true }
        // Not the containers: their layers have a ground of their own.
        let isContainer = view is NSScrollView || view is NSClipView || view is NSCollectionView || view is NSControl
        guard let layer = view.layer, !isContainer,
              // The label beside the icons and the message lie over photos that are drawn here.
              isPicture(layer) || view is SidebarTipHost || view is NSHostingView<ToastView>
                || (layer.sublayers ?? []).contains(where: { !($0.delegate is NSView) && isPicture($0) })
        else { return view.subviews.forEach { drawPhotos(of: $0, in: root, context) } }
        let place = view.convert(view.bounds, to: root)
        context.saveGState()
        context.clip(to: view.convert(view.visibleRect, to: root))
        context.translateBy(x: place.minX, y: place.minY)
        if layer.isGeometryFlipped || view.isFlipped { context.translateBy(x: 0, y: place.height); context.scaleBy(x: 1, y: -1) }
        layer.render(in: context)
        context.restoreGState()
    }

    static var photoPanel: PhotoPanel? {
        guard let value = environment["ROLL_DEV_PHOTO_PANEL"] else { return nil }
        var panel = PhotoPanel(defaults: nil)
        switch value.lowercased() {
        case "edit", "presets": panel.show(.edit)
        case "details": panel.show(.details)
        case "export": panel.show(.export)
        default: panel.close()
        }
        return panel
    }
    /// `ROLL_DEV_PHOTO_PANEL` and `ROLL_DEV_IMPORT_PANEL`: the part of the edit panel, not remembered then.
    static func presets(_ presets: @autoclosure () -> PresetsModel) -> PresetsModel {
        let presets = presets()
        let panels = ["ROLL_DEV_PHOTO_PANEL", "ROLL_DEV_IMPORT_PANEL"].compactMap { environment[$0]?.lowercased() }
        if !panels.isEmpty { presets.part = panels.contains("presets") ? .presets : .edit }
        return presets
    }
    static var hoversEdit: Bool { environment["ROLL_DEV_PHOTO_EDIT"] == "hover" }
    /// `ROLL_DEV_PHOTO_SCROLL=mixer`.
    static var photoScroll: EditSection? { environment["ROLL_DEV_PHOTO_SCROLL"].flatMap(EditSection.init) }
    static var photoEdge: PhotoEdge? {
        switch environment["ROLL_DEV_PHOTO_EDGE"] {
        case "next": .next
        case "previous": .previous
        default: nil
        }
    }
    static var hoversDots: Bool { environment["ROLL_DEV_DOTS"] == "over" }

    /// `ROLL_DEV_ALONE`.
    static func showAlone(_ fullScreen: FullScreen) {
        guard let value = environment["ROLL_DEV_ALONE"], !didShowAlone else { return }
        didShowAlone = true
        Task {
            try? await Task.sleep(for: .seconds(1))
            if value != "full" {
                fullScreen.change = { _ in }
                fullScreen.patience = .seconds(86_400)
            }
            fullScreen.doubleClick()
            guard value == "full" else { return }
            try? await Task.sleep(for: .seconds(5))
            fullScreen.back()
        }
    }
    private static var didShowAlone = false

    static var photoStartsCrop: Bool { environment["ROLL_DEV_PHOTO_CROP"] == "1" }
    static var photoIsEdited: Bool { environment["ROLL_DEV_PHOTO_EDITED"] == "1" }

    /// The state of the edit for a picture. Used once, when the original is open.
    static func apply(to edit: EditPanelModel) {
        guard let size = edit.sourceSize else { return }
        switch environment["ROLL_DEV_PHOTO_EDIT"] {
        case "thirds": edit.keepsThirds = true
        case "moving":
            edit.beginCropInteraction(.straightening)
            edit.straighten(to: 3)
            edit.setVertical(-25)
        case "lines":
            edit.beginDrawing()
            let crop = edit.recipe.crop.pixelRect(sourceSize: size)
            for (from, to) in [(0.24, 0.20), (0.77, 0.81)] {
                edit.pressLine(at: CGPoint(x: crop.minX + from * crop.width, y: crop.minY + 0.15 * crop.height), reach: 1)
                edit.dragLine(to: CGPoint(x: crop.minX + to * crop.width, y: crop.minY + 0.85 * crop.height))
                edit.releaseLine()
            }
        case "auto": Task { await edit.straightenByLines() }
        case "lens":
            Task {
                while !edit.isLoaded { try? await Task.sleep(for: .milliseconds(50)) }
                edit.set(\.optics.lensCorrection, to: false)
            }
        case "before":
            edit.set(\.light.exposure, to: 1)
            edit.showBefore(true)
        case "reset":
            edit.set(\.light.exposure, to: 1)
            Task { await edit.resetAll() }
        case "mixer":
            edit.mixerHue = .blue
            edit.set(\.mixer[.blue].saturation, to: 40)
            edit.set(\.mixer[.green].hue, to: -30)
        case "picker": edit.toggle(.whiteBalance)
        case "chosen":
            Task {
                await edit.pressAuto(.light, asShotTemperature: 5200, asShotTint: 0)
                await edit.pressAuto(.color, asShotTemperature: 5200, asShotTint: 0)
            }
        case "preset":
            guard let preset = edit.presets?.groups.last?.presets.dropFirst().first else { return }
            edit.press(preset)
            edit.setPresetAmount(60)
        case "naming":
            edit.set(\.light.exposure, to: 1)
            edit.presets?.isNaming = true
        default: break
        }
    }

    static var remembersEdit: Bool {
        !["ROLL_DEV_PHOTO_EDIT", "ROLL_DEV_PHOTO_PANEL", "ROLL_DEV_IMPORT_PANEL"].contains { environment[$0] != nil }
    }

    private static var exportCount: Int? { environment["ROLL_DEV_EXPORT"].flatMap(Int.init) }

    /// The newest files of the library, for a picture of the panel with several.
    static func exportIDs(catalog: Catalog) -> [Int64]? {
        exportCount.flatMap { count in (try? catalog.search(SearchQuery()))?.prefix(count).compactMap(\.id) }
    }
    static var remembersExport: Bool { environment["ROLL_DEV_EXPORT"] == nil }
    static func keepsExport(_ model: ExportModel?) -> Bool { exportCount != nil && model != nil }
    static func apply(to export: ExportModel?) {
        if environment["ROLL_DEV_EXPORT"] == "custom" { export?.size = .custom }
    }
    static var videoPlays: Bool { environment["ROLL_DEV_VIDEO"] == "play" }

    static var showsAllFaces: Bool { environment["ROLL_DEV_PEOPLE"] == "all" }
    static var hoversPeople: Bool { environment["ROLL_DEV_PEOPLE"] == "hover" }
    static var scrollsToNewFaces: Bool { environment["ROLL_DEV_PEOPLE"] == "new" }
    static var showsIgnoredPeople: Bool { environment["ROLL_DEV_PEOPLE"] == "ignored" }
    static var personPanel: PersonPrompt.Kind? {
        switch environment["ROLL_DEV_PEOPLE"] {
        case "rename": .name
        case "join": .join
        default: nil
        }
    }
    static var typedName: String? { environment["ROLL_DEV_TYPED_NAME"] }
    static var faceScan: FaceScanProgress? {
        let parts = environment["ROLL_DEV_FACE_SCAN"]?.split(separator: "/").compactMap { Int($0) } ?? []
        return parts.count == 2 ? FaceScanProgress(done: parts[0], total: parts[1], modelReady: true, message: nil) : nil
    }
    static var skim: Double? { environment["ROLL_DEV_SKIM"].flatMap(Double.init) }

    /// The state of a library page for a picture. Used once, when its first photos are there.
    static func apply(to library: LibraryViewController) {
        guard isEnabled else { return }
        func number(_ key: String) -> Double? { environment[key].flatMap(Double.init) }
        if environment["ROLL_DEV_GROUPS"] == "open" {
            library.setOpenGroups(Set(library.content.groups.byPhoto.values.map(\.id)))
        }
        if let position = number("ROLL_DEV_SCROLL") { library.scroll(toPosition: position) }
        if let month = number("ROLL_DEV_MONTH") { library.jump(toMonth: Int(month)) }
        for asset in library.content.assets.prefix(Int(number("ROLL_DEV_SELECT") ?? 0)) {
            library.gridClicked(asset, onCheck: true, modifiers: [])
        }
        if environment["ROLL_DEV_EXPORT"] == "library" { library.saveAsJPG(nil) }
        if let item = number("ROLL_DEV_HOVER") { library.gridHovered(GridHit(item: Int(item))) }
        if let position = number("ROLL_DEV_TIMELINE") { library.timeline.pointer = position * library.view.bounds.height }
        if let box = environment["ROLL_DEV_BOX"]?.split(separator: ",").compactMap({ Double($0) }), box.count == 4 {
            let top = library.scrollView.documentVisibleRect.minY
            library.gridBoxBegan(at: CGPoint(x: box[0], y: top + box[1]), modifiers: [])
            library.gridBoxMoved(to: library.gridView.convert(CGPoint(x: box[2], y: top + box[3]), to: nil))
        }
        if environment["ROLL_DEV_DRAG"] == "1" {
            library.environment.draggedAssets = library.content.assets.prefix(1).compactMap(\.id)
        }
    }

    static func apply(to deleted: RecentlyDeletedModel) {
        guard isEnabled else { return }
        if let count = environment["ROLL_DEV_SELECT"].flatMap(Int.init), deleted.selection.isEmpty {
            deleted.choose(deleted.assets.prefix(count).compactMap(\.id))
        }
        if let ready = environment["ROLL_DEV_REMOVAL"].flatMap(Int.init) {
            deleted.removal = OVHRemovalStatus(ready: ready, waiting: 0, nextReadyDate: nil)
        }
        if environment["ROLL_DEV_SHEET"] == "ovh" { deleted.showsRemoval = true }
    }

    static var importStartsWithAll: Bool { environment["ROLL_DEV_IMPORT_MODE"]?.lowercased() == "all" }
    static var importPanel: PhotoPanelTab? {
        switch environment["ROLL_DEV_IMPORT_PANEL"]?.lowercased() {
        case "edit", "presets": .edit
        case "details": .details
        default: nil
        }
    }

    /// The review of a card's files, with the piles and the selection that the switches ask for.
    static func review(_ items: [ReviewItem], state: ImportReviewState) -> ImportSelection {
        let piles = environment["ROLL_DEV_IMPORT_PILES"]
        let selection = ImportSelection(items: piles == "none" ? items.filter(\.alreadyBackedUp) : items)
        if piles == "all" {
            for index in selection.items.indices { selection.decide(index.isMultiple(of: 3) ? .skip : .keep) }
        } else if let counts = piles?.split(separator: ",").compactMap({ Int($0) }), counts.count == 2 {
            for _ in 0..<counts[0] { selection.decide(.skip) }
            for _ in 0..<counts[1] { selection.decide(.keep) }
        }
        if environment["ROLL_DEV_IMPORT_SELECT"] == "day", let day = selection.days.first {
            selection.select(day: day.key)
            state.pickerOpen = environment["ROLL_DEV_IMPORT_PICKER"] == "1"
        }
        return selection
    }

    /// Types and drags like a user, through the app's event loop.
    private static func applyInput() {
        guard ["ROLL_DEV_KEYS", "ROLL_DEV_DRAG_X", "ROLL_DEV_CLICK"].contains(where: { environment[$0] != nil }) else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(1500))
            guard let window = NSApp.windows.first(where: \.isVisible), let content = window.contentView else { return }
            for typed in environment["ROLL_DEV_KEYS"] ?? "" {
                let key: Character = typed == "<" ? "\u{F702}" : typed == ">" ? "\u{F703}" : typed
                let code: UInt16 = switch typed {
                case "<": 123
                case ">": 124
                case " ": 49
                default: 0
                }
                let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: String(key),
                    charactersIgnoringModifiers: String(key), isARepeat: false, keyCode: code)
                if let event { NSApp.sendEvent(event) }
                try? await Task.sleep(for: .milliseconds(400))
            }
            @MainActor func send(_ type: NSEvent.EventType, _ x: Double, _ y: Double, first: Bool = false) {
                let event = NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1)
                guard let event else { return }
                // A window in the background keeps the first click from most views.
                if first, !window.isKeyWindow, let root = content.superview,
                   let view = content.hitTest(root.convert(event.locationInWindow, from: nil)), !view.acceptsFirstMouse(for: event) {
                    if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
                } else {
                    window.sendEvent(event)
                }
            }
            let click = environment["ROLL_DEV_CLICK"]?.split(separator: ",").compactMap { Double($0) } ?? []
            if click.count == 2 {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    send(type, click[0], content.bounds.height - click[1], first: true)
                }
            }
            guard let distance = environment["ROLL_DEV_DRAG_X"].flatMap(Double.init) else { return }
            for (type, x) in [(NSEvent.EventType.leftMouseDown, 0), (.leftMouseDragged, distance / 2), (.leftMouseDragged, distance)] {
                send(type, content.bounds.midX + x, content.bounds.midY)
            }
        }
    }

    /// Before the first page asks for the places.
    static func applyPlaces(to preview: PreviewEngine) {
        let server = DestinationSettings(id: "hot", kind: .sftp, host: "nas.example.net", port: 22, username: "photos", path: "album")
        let bucket = DestinationSettings(
            id: "cold", kind: .s3, endpoint: "https://s3.eu-central-1.amazonaws.com", region: "eu-central-1", bucket: "album-photos",
            accessKeyID: "PREVIEW", storageClass: "STANDARD", deleteLock: false)
        let drive = DestinationSettings(
            id: "hot", kind: .local, path: DrivePlaces.folderName, volumeID: "PREVIEW", volumeName: "Photos")
        switch environment["ROLL_DEV_PLACES"]?.lowercased() {
        case "none": preview.simulatePlaces([], health: .attention("Set up a backup place."))
        case "one": preview.simulatePlaces([server], health: .onePlace)
        case "drive": preview.simulatePlaces([drive, bucket], health: .safe)
        case "away":
            preview.simulatePlaces([drive, bucket], health: .backingUp, missingDrive: "Photos")
            preview.simulatePause(.placeNotConnected(id: "hot", name: "Photos"))
        case "other":
            var minio = bucket
            (minio.id, minio.endpoint, minio.region, minio.deleteLock) = ("hot", "https://minio.example.net", "home", true)
            preview.simulatePlaces([minio, bucket], health: .safe)
        default: break
        }
    }

    static var backupAsksToCancel: Bool { environment["ROLL_DEV_BACKUP_CANCEL"] == "1" }

    private static var pause: PauseReason? {
        switch environment["ROLL_DEV_PAUSE"]?.lowercased() {
        case "network": .noNetwork
        case "battery": .lowBattery
        case "keys": .missingKeys
        case "destination": .destinationError(id: "cold", message: "The bucket “roll-cold” does not exist.")
        default: nil
        }
    }

    /// Waits for the engine's cards (loaded after `start()`), up to 5 seconds.
    private static func firstCard(_ app: AppEnvironment) async -> CardSummary? {
        for _ in 0..<50 {
            if let card = app.cards.first { return card }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }

    static var hoversBackupBar: Bool { environment["ROLL_DEV_HOVER"] == "bar" }
    static var backupShowsStuck: Bool { environment["ROLL_DEV_PAUSE"]?.lowercased() == "list" }

    /// The backup page of the sample library, with the pause or the problem that `ROLL_DEV_PAUSE` asks for.
    private static func showLibraryBackup(_ app: AppEnvironment) {
        app.route = .backup
        guard let preview = app.engine as? PreviewEngine else { return }
        Task {
            // After the first numbers.
            try? await Task.sleep(for: .milliseconds(600))
            switch environment["ROLL_DEV_PAUSE"]?.lowercased() {
            case "user": try? await preview.setUploadsPaused(true)
            case "attention":
                preview.simulateAttention("Cloud copy 2 refused the password. Check it in the settings, then try again.")
            case "files", "list":
                preview.simulateStuckFiles((1...7).map { n in
                    FileBackupState(
                        assetID: Int64(n), fileName: "P105000\(n).RW2", local: 1, hot: 1, cold: 0,
                        note: "The server closed the connection.", fullyBackedUp: false)
                })
            default: if let pause { preview.simulatePause(pause) }
            }
        }
    }

    private static func startBackup(_ app: AppEnvironment, opens route: Route = .backup) {
        // Imports every new file: never on the real library.
        guard allows(app) else { return }
        Task {
            guard let card = await firstCard(app),
                  let items = try? await app.engine.reviewItems(cardID: card.id)
            else { return }
            let selection = ImportSelection(items: items)
            let session = ImportSession.make(selection: selection, cardID: card.id, card: card)
            do {
                try await app.engine.startImport(cardID: card.id, decisions: selection.decisions())
            } catch {
                return
            }
            app.beginImport(session)
            app.route = route
            if let pause, let preview = app.engine as? PreviewEngine {
                try? await Task.sleep(for: .seconds(4))
                preview.simulatePause(pause)
            }
            if environment["ROLL_DEV_PAUSE"]?.lowercased() == "user", let preview = app.engine as? PreviewEngine {
                try? await Task.sleep(for: .seconds(4))
                try? await preview.setUploadsPaused(true)
            }
        }
    }

    static func applyRoute(to app: AppEnvironment) {
        guard isEnabled, allows(app) else { return }
        if let height = environment["ROLL_DEV_ROW_HEIGHT"].flatMap(Double.init) {
            app.libraryRowHeight = min(max(height, Theme.rowHeightRange.lowerBound), Theme.rowHeightRange.upperBound)
        }
        if environment["ROLL_DEV_FOCUS_SEARCH"] == "1" {
            Task {
                try? await Task.sleep(for: .milliseconds(600))
                // As ⌘K does, but the window stays where it is.
                NSApp.windows.lazy.compactMap { $0.windowController as? MainWindowController }.first?.focusSearch()
            }
        }
        if environment["ROLL_DEV_HITS"] == "1" {
            // Prints which view takes a click at some points of the top bar.
            Task {
                try? await Task.sleep(for: .seconds(1))
                guard let window = NSApp.windows.first(where: \.isVisible), let root = window.contentView?.superview else { return }
                for point in [CGPoint(x: 26, y: 32), CGPoint(x: 600, y: 32), CGPoint(x: 600, y: 58), CGPoint(x: 1100, y: 12)] {
                    let hit = root.hitTest(NSPoint(x: point.x, y: window.frame.height - point.y))
                    print("hit", point, hit.map { "\(type(of: $0))" } ?? "none")
                }
                fflush(stdout)
            }
        }
        if environment["ROLL_DEV_ALBUM_LIST"] == "1", let id = try? app.catalog.search(SearchQuery(), limit: 1).first?.id {
            app.albumPrompt = AlbumPrompt(assetIDs: [id])
        }
        applyInput()
        applyShell(to: app)
        applySharing(to: app)
        showRecovery(in: app)
        guard let value = environment["ROLL_DEV_ROUTE"], !value.isEmpty else { return }
        let parts = value.split(separator: ":", maxSplits: 1).map(String.init)
        let argument = parts.count > 1 ? parts[1] : nil
        switch parts[0].lowercased() {
        case "library": app.route = .library(SearchQuery())
        case "albums": app.route = .collections
        case "people": app.route = .people
        case "settings":
            app.shell.opensAISettings = argument == "ai"
            app.shell.opensSharingSettings = argument == "sharing"
            app.route = .settings
        case "deleted": app.route = .recentlyDeleted
        case "import":
            Task {
                if let card = await firstCard(app) { app.route = .importReview(cardID: card.id) }
            }
        case "backup":
            if environment["ROLL_DEV_BACKUP"] == nil { startBackup(app) } else { showLibraryBackup(app) }
        case "imported": startBackup(app, opens: .library(SearchQuery()))
        case "clean":
            Task {
                guard let card = await firstCard(app) else { return }
                app.beginImport(.cleanOnly(cardID: card.id, card: card))
                app.route = .backup
            }
        case "firstrun": app.showsFirstRun = true
        case "album": app.route = .collection(argument ?? "")
        case "person": app.route = .person(Int64(argument ?? "") ?? 0)
        case "search": app.route = .library(SearchQuery(text: argument ?? ""))
        case "subject": app.route = .library(SearchQuery(tokens: [.subject(argument ?? "")]))
        case "photo":
            let index = Int(argument ?? "") ?? 0
            if let assets = try? app.catalog.search(SearchQuery(), limit: index + 1),
               let id = assets.last?.id
            {
                app.openPhoto(id, context: SearchQuery())
            }
        default:
            break
        }
    }
    /// `ROLL_DEV_CIRCLE` and `ROLL_DEV_TIP`: puts the pointer on icons of the sidebar; nil is its own button.
    static func pointAtIcons(_ point: (Sidebar.Tab?) -> Void) async {
        let names = environment["ROLL_DEV_CIRCLE"] == "1" ? ["backup"] : environment["ROLL_DEV_TIP"]?.split(separator: ",").map(String.init)
        for name in names ?? [] {
            try? await Task.sleep(for: .seconds(1))
            switch name {
            case "library": point(.library)
            case "people": point(.people)
            case "albums": point(.albums)
            case "card": point(.card("preview-card"))
            case "backup": point(.backup)
            case "settings": point(.settings)
            default: point(nil)
            }
        }
    }

    /// `ROLL_DEV_GO` and `ROLL_DEV_MESSAGE`.
    static func applyShell(to app: AppEnvironment) {
        for step in environment["ROLL_DEV_GO"]?.split(separator: ",") ?? [] {
            let parts = step.split(separator: "@").map(String.init)
            guard parts.count == 2, let seconds = Double(parts[1]) else { continue }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                switch parts[0] {
                case "library": app.route = .library(SearchQuery())
                case "people": app.route = .people
                case "albums": app.route = .collections
                case "backup": app.route = .backup
                case "settings": app.route = .settings
                case let name where name.hasPrefix("album:"): app.route = .collection(String(name.dropFirst(6)))
                default: break
                }
            }
        }
        guard let message = environment["ROLL_DEV_MESSAGE"] else { return }
        Task {
            try? await Task.sleep(for: .seconds(1))
            switch message {
            case "undo", "held": app.toasts.show("3 photos deleted") {}
            case "button": app.toasts.show("Saved in Prints", action: ToastCenter.Action(title: "Show in Finder") {})
            case "long":
                app.toasts.show("The import could not start. The card was taken out while its photos were read. Put it in again and try once more.")
            default: app.toasts.show("The edit is copied")
            }
            guard message == "held" else { return }
            try? await Task.sleep(for: .seconds(2))
            app.toasts.hover(true)
        }
    }
}
