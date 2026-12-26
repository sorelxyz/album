import Foundation
import RollCore
import RollIngest

/// Card files of cameras that write no serial number. Two such cameras can give two photos the same quick key, so a file
/// with a known key counts as "already in the library" only when its content is there too.
enum SerialCheck {
    /// The asset with the content of `file`, or nil. The file is read whole only when its key is known: every other file
    /// is new. `isCancelled` stops the reading (`CancellationError`).
    static func asset(
        for file: CardMediaFile, cameraSerial: String, catalog: Catalog, isCancelled: () -> Bool
    ) throws -> Asset? {
        guard try catalog.cardFile(cameraSerial: cameraSerial, quickKey: file.quickKey)?.assetID != nil else { return nil }
        let (hash, _) = try VerifiedCopier.sha256(of: file.url, isCancelled: isCancelled)
        return try asset(contentHash: hash, catalog: catalog)
    }

    static func asset(contentHash hash: String, catalog: Catalog) throws -> Asset? {
        // By content, not by the row of the key: the row belongs to the last photo with this key.
        // A photo that waits for its file (a recovery) is not here yet: the card can bring it back.
        guard let asset = try catalog.asset(contentHash: hash), let id = asset.id, try !catalog.isWaitingForFile(assetID: id)
        else { return nil }
        return asset
    }

    /// What a card session knows about its files without a serial number, by their path on the card.
    struct Known: Sendable {
        /// Files whose content the library knows, with their asset. It is asked again each time the card is inserted.
        private(set) var inLibrary: [String: Int64] = [:]
        /// Files the user kept. Until one of them is imported, it is not on this Mac and not safe.
        private(set) var kept: Set<String> = []
        /// The assets of the kept files that are imported.
        private(set) var assets: [String: Int64] = [:]

        /// The card was inserted again: its files may be others.
        mutating func cardInserted() { inLibrary = [:] }

        mutating func found(_ path: String, assetID: Int64) { inLibrary[path] = assetID }

        mutating func keep(_ file: CardMediaFile) {
            guard !file.hasSerial else { return }
            kept.insert(file.relativePath)
            if inLibrary[file.relativePath] == nil { assets[file.relativePath] = nil }
        }

        mutating func imported(_ file: CardMediaFile, assetID: Int64) {
            guard !file.hasSerial else { return }
            inLibrary[file.relativePath] = assetID
            assets[file.relativePath] = assetID
        }
    }
}
