import SwiftUI

/// The words of the Finder folder in the settings: a read-only folder with the originals by year and month.
enum FinderFolderTexts {
    struct Texts: Equatable {
        var title: String
        var message: String?
        /// The extension is turned off: the button opens System Settings at Login Items & Extensions.
        var opensSettings = false
    }

    static func texts(available: Bool, problem: String?) -> Texts {
        guard available else {
            return Texts(
                title: "The Finder folder needs the background helper.",
                message: "It works in the signed app from the Applications folder.")
        }
        if problem == FinderDomain.disabledMessage {
            return Texts(
                title: FinderDomain.disabledMessage,
                message: "Then come back here: the folder shows your originals by year and month.", opensSettings: true)
        }
        if let problem {
            return Texts(title: problem, message: nil)
        }
        return Texts(
            title: "Your originals are in Finder.",
            message: "Find \(FinderDomain.displayName) under Locations in Finder's sidebar: years, then months. You can only read there.")
    }
}
