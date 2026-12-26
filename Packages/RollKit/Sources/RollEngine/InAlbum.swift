import Foundation
import RollCore
import RollIngest

/// Says whether a card file is in Album: its photo is there, and the user did not delete it.
///
/// The key of a card file can only say yes. It has the serial number of the first photo on the card, the date of a video
/// depends on the time zone, and a photo that came in by drag-in has none. So "only on the card" needs the content.
enum InAlbum {
    enum Answer: Equatable {
        /// `found`: the asset with the content of the file. Nil: its key says so, or nobody can read it, and it stays.
        case yes(found: Int64?)
        case no
        /// Something in Album has its size. The content of the file must be read first.
        case unread
    }

    /// `hasSize`: true when an asset in any state has this size. `content` is asked only when the answer depends on it.
    static func answer(
        for file: CardMediaFile, cameraSerial: String, withoutSerial: SerialCheck.Known, catalog: Catalog,
        hasSize: (Int64) throws -> Bool, content: () throws -> CardContents.Content?
    ) throws -> Answer {
        if file.hasSerial {
            let known = try catalog.cardFile(cameraSerial: cameraSerial, quickKey: file.quickKey)?.assetID
            if let known, try isThere(catalog.asset(id: known)) { return .yes(found: nil) }
        } else if let known = withoutSerial.inLibrary[file.relativePath], try isThere(catalog.asset(id: known)) {
            return .yes(found: known)
        }
        guard try hasSize(file.byteSize) else { return .no }
        switch try content() {
        case nil: return .unread
        case .unreadable: return .yes(found: nil)
        case .hash(let hash):
            guard let asset = try catalog.asset(contentHash: hash), isThere(asset) else { return .no }
            return .yes(found: asset.id)
        }
    }

    private static func isThere(_ asset: Asset?) -> Bool {
        asset.map { $0.deletedAt == nil && $0.purgedAt == nil } ?? false
    }
}

/// What was read of the files on a card. A file with the same path, size and date is not read again.
struct CardContents: Sendable {
    enum Content: Sendable, Equatable {
        case hash(String)
        /// It could not be read, or it changed since the scan.
        case unreadable
    }

    private var contents: [CardMediaFile: Content] = [:]

    subscript(file: CardMediaFile) -> Content? {
        get { contents[file] }
        set { contents[file] = newValue }
    }

    mutating func add(_ other: CardContents) { contents.merge(other.contents) { _, new in new } }

    /// The card was inserted again: what is not on it goes, and what could not be read is tried again.
    mutating func cardInserted(_ files: [CardMediaFile]) {
        let files = Set(files)
        contents = contents.filter { files.contains($0.key) && $0.value != .unreadable }
    }

    /// Reads a file from the card. Throws only when it is cancelled.
    static func read(_ file: CardMediaFile, isCancelled: () -> Bool) throws -> Content {
        do {
            let (hash, _) = try VerifiedCopier.sha256(of: file.url, isCancelled: isCancelled)
            // The answer is kept for the file of the scan, so it must still be that one.
            return file.isUnchanged ? .hash(hash) : .unreadable
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .unreadable
        }
    }
}

/// What the search in the background finds out about one file (`Engine.readContents`).
struct CardLook: Sendable {
    /// Nil: nobody needs to know it.
    var content: CardContents.Content?
    /// For a file without a serial number: its photo in the library, for the review (`SerialCheck`).
    var assetID: Int64?

    /// `kept`: its content from before. `unread`: "delete all" waits for it.
    init(
        _ file: CardMediaFile, session: Engine.CardSession, catalog: Catalog, unread: Bool, kept: CardContents.Content?,
        willRead: ((String) -> Void)?, isCancelled: () -> Bool
    ) throws {
        // Without a serial number a known key says nothing until the content is compared.
        let isForReview = try !file.hasSerial
            && catalog.cardFile(cameraSerial: session.serial, quickKey: file.quickKey)?.assetID != nil
        // Asked again: an import can have answered it meanwhile.
        let isUnread = try unread && InAlbum.answer(
            for: file, cameraSerial: session.serial, withoutSerial: session.withoutSerial, catalog: catalog,
            hasSize: catalog.hasAsset(byteSize:), content: { kept }) == .unread
        guard isForReview || isUnread else { return }
        if kept == nil { willRead?(file.relativePath) }
        let content = try kept ?? CardContents.read(file, isCancelled: isCancelled)
        self.content = content
        if isForReview, case .hash(let hash) = content {
            assetID = try SerialCheck.asset(contentHash: hash, catalog: catalog)?.id
        }
    }
}

/// All photos and videos on a card, by where they are. Files behind a link are not on the card and not counted.
struct CardCount: Sendable {
    /// `found`: see `InAlbum.Answer`.
    var inAlbum: [(file: CardMediaFile, found: Int64?)] = []
    var onlyOnCard: [CardMediaFile] = []
    /// Nobody knows yet where they belong. While there are some, the numbers mean nothing.
    var unread: [CardMediaFile] = []

    var onCard: Int { inAlbum.count + onlyOnCard.count }
    /// Says which files are only on the card: by path, size, date and key (`CardImportStatus.notInAlbumMark`).
    var mark: Int { Set(onlyOnCard).hashValue }

    init(
        _ files: [CardMediaFile], cameraSerial: String, withoutSerial: SerialCheck.Known, catalog: Catalog,
        content: (CardMediaFile) throws -> CardContents.Content?
    ) throws {
        var sizes: Set<Int64>?
        for file in files where file.isOnCard {
            let answer = try InAlbum.answer(
                for: file, cameraSerial: cameraSerial, withoutSerial: withoutSerial, catalog: catalog,
                hasSize: { size in
                    let known = try sizes ?? catalog.assetSizes()
                    sizes = known
                    return known.contains(size)
                },
                content: { try content(file) })
            switch answer {
            case .yes(let found): inAlbum.append((file, found))
            case .no: onlyOnCard.append(file)
            case .unread: unread.append(file)
            }
        }
    }
}

extension Catalog {
    /// The sizes of all assets, in any state (`hasAsset(byteSize:)` for many files: the column has no index).
    func assetSizes() throws -> Set<Int64> {
        try database.read { try Int64.fetchSet($0, sql: "SELECT DISTINCT byteSize FROM asset") }
    }
}
