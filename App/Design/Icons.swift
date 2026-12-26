import RollCore
import RollIngest
import SwiftUI

/// SF Symbol names used by the app, in one place.
enum Icons {
    // Rail
    static let library = "square.grid.2x2"
    static let people = "person.2"
    static let collections = "rectangle.stack"
    static let card = "sdcard"
    static let macFolder = "desktopcomputer"
    static let settings = "gearshape"

    // Controls
    static let search = "magnifyingglass"
    static let close = "xmark"
    static let back = "chevron.left"
    static let previous = "chevron.left"
    static let next = "chevron.right"
    static let info = "info.circle"
    static let more = "ellipsis"
    static let zoomIn = "plus"
    static let zoomOut = "minus"
    static let openExternal = "arrow.up.forward.square"
    static let showInFinder = "folder"
    static let download = "arrow.down.to.line"
    static let add = "plus"
    static let check = "checkmark"
    static let lock = "lock"
    /// Cloud copy 2, the cold archive copy. Not a lock: Milestone 1 does not check S3 Object Lock.
    static let coldCopy = "archivebox"
    static let cloud = "cloud"
    static let play = "play.fill"
    static let pauseVideo = "pause.fill"
    static let soundOn = "speaker.wave.2.fill"
    static let soundOff = "speaker.slash.fill"
    static let warning = "exclamationmark.triangle"
    // MARK: - Pause and delete
    static let trash = "trash"
    static let restore = "arrow.uturn.backward"
    static let pause = "pause"
    static let resume = "play"
    // MARK: - Import cancel and drag-in
    static let importFiles = "square.and.arrow.down"

    // Search facets
    static let place = "mappin.and.ellipse"
    static let month = "calendar"
    static let lens = "camera.aperture"
    static let camera = "camera"
    static let photo = "photo"
    static let video = "video"
    static let person = "person.crop.circle"

    /// The SF Symbol of a subject ("dog" → `dog`); `sparkle` for subjects without one.
    static func subject(_ label: String) -> String {
        SubjectVocabulary.symbolName(for: label)
    }

    static func kind(_ kind: MediaKind) -> String {
        switch kind {
        case .photo: photo
        case .video: video
        }
    }
}

/// A symbol at a fixed point size, drawn in the current foreground style.
struct SymbolIcon: View {
    var name: String
    var size: CGFloat = 16
    var weight: Font.Weight = .regular

    var body: some View {
        Image(systemName: name)
            .font(.system(size: size, weight: weight))
            .frame(width: size + 4, height: size + 4)
    }
}
