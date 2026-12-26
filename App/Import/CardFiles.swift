import Foundation
import RollEngine
import RollIngest

/// Finds a card's files on its mounted volume, to play a video straight from the card.
///
/// The engine names a card by its volume (`MountedVolume.cardID`) and a file by its path from the volume root
/// (`ReviewItem.id`), so the app needs no engine call for this.
enum CardFiles {
    /// The file `itemID` of the card `cardID`. Throws `VideoProblem.cardMissing` when no mounted volume is that card.
    static func url(
        cardID: String, itemID: String, volumes: [MountedVolume] = CardWatcher.mountedVolumes()
    ) throws(VideoProblem) -> URL {
        guard let volume = volumes.first(where: { $0.cardID == cardID }) else { throw .cardMissing }
        return volume.url.appending(path: itemID, directoryHint: .notDirectory)
    }
}

extension VideoItem {
    /// A video on a card, before its import.
    static func onCard(_ item: ReviewItem, cardID: String) -> VideoItem {
        let itemID = item.id
        return VideoItem(id: "\(cardID)/\(itemID)", origin: .card) {
            // Off the main thread: it asks the system about every mounted volume.
            try await Task.detached(priority: .userInitiated) {
                try CardFiles.url(cardID: cardID, itemID: itemID)
            }.value
        }
    }
}
